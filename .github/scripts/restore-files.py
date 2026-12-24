#!/usr/bin/env python3
"""Puts the files of a backup back into the buckets of a restored copy.

  restore-files.py [--buckets a,b,c] [--work <folder>] <storage folder of the backup> <database address of the copy> <where>...

<where> names the copy for the Supabase CLI: `--linked --project-ref <ref>` for a hosted project
(docs/ops/backup-restore.md), `--local` for a local stack (the restore check). Anything else
given there goes to the CLI too (`--jobs 4` uploads four files at a time). Without --buckets every
bucket counts that has a folder in the backup or a record in the copy. --work is the folder the
script keeps its own two things in (its note and, while it runs, its links); without it that is
the folder the storage folder is in.

The records of the files (storage.objects) came with the data file; the upload fills them and
must leave each one as it was. So every file goes up with the type and the cache setting its own
record holds. The CLI alone sends the type it reads from a file's first bytes, and a bucket
refuses a type it does not allow: one file whose bytes are not what it was stored as (any
signed-in member can store one through the API) would end the upload of its whole bucket there.
Files are grouped by bucket, type and cache setting, and each group is one
`supabase storage cp -r`; a group that stops is sent again without the files that arrived.

Before anything is uploaded:
- the copy must call itself the project that <where> names (public.project_url()), so the files
  cannot go to another project than the one whose database is asked;
- the folder must hold as many files a bucket as the backup wrote (file-counts.txt in the
  storage folder, when the backup has one): a backup that was not unpacked completely, or two
  unpacked into one folder, stop here;
- the CLI must be able to list the project's buckets (signed in, and the ref is one it may use);
- the records are noted as they are (restore-files.<project>.records in the work folder). Every
  later run compares with that note, not with records an earlier run has already written again.

A file without a record is left out (it was uploaded while the backup was made, and nothing in
the data points at it); a record without a file is counted and said. A file whose name the CLI
cannot send as it is (it puts the name into the address unchanged: ? # % or a backslash, a
control character, a space at the end) is left out and counted. Afterwards the copy's database
is asked which objects were written, and each one's type, size, cache setting and uploader are
compared with the note.

Prints counts and bucket names, never the name of a file or other text a member chose. Ends
with `FILES: ALL PLACED` and exit 0 when every file of the backup that has a record was written
and reads as recorded (and says how many records have no file). `FILES: NOT DONE: ...` (exit 1)
says what is missing or different; `FILES: NOTHING PLACED: ...` (exit 1) that nothing was
uploaded and why; exit 2 is a call that cannot work (a missing tool, a wrong address, another
project). It can be run again: an upload replaces what is there.
"""
import binascii
import glob
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile

GIVE_UP = 3  # tries of one group in a row that bring no file further
LIMIT = 200  # tries of one group in all

# What a record says about its file, as hex (an object name and a declared type are a member's
# text): bucket, name, then the four things an upload must leave as they were. The uploader is
# read through to_jsonb because Storage versions differ in which of the two columns they have.
ABOUT = ", ".join(
    "encode(convert_to(coalesce(%s, ''), 'utf8'), 'hex')" % column
    for column in (
        "o.bucket_id",
        "o.name",
        "o.metadata ->> 'mimetype'",
        "o.metadata ->> 'cacheControl'",
        "o.metadata ->> 'size'",
        "concat(to_jsonb(o) ->> 'owner', '/', to_jsonb(o) ->> 'owner_id')",
    )
)
KINDS = ("type", "cache setting", "size", "uploader")
# Files a computer puts into a folder that is looked at: no object of the backup unless a record
# names one.
LITTER = re.compile(r"(?:^|/)(?:\.DS_Store|Thumbs\.db|desktop\.ini|\._[^/]*)$")
# What the CLI says when a request fails, in words that can be shown (its own name files).
REASONS = (
    (r"access token|not logged in|supabase login", "the CLI is not signed in (supabase login, or SUPABASE_ACCESS_TOKEN)"),
    (r"mime type|invalid_mime_type|status 415", "a file's type is not one its bucket takes"),
    (r"maximum allowed size|too large|status 413", "a file is larger than its bucket takes"),
    (r"bucket not found", "the project has no such bucket"),
    (r"status 40[13]\b|invalid api key|invalid jwt|unauthorized", "the project refused the CLI's key"),
    (r"econnrefused|enotfound|etimedout|econnreset|fetch failed|socket|network", "the project could not be reached"),
)


def stop(text, code=2):
    print(text)
    sys.exit(code)


def hexed(text):
    return binascii.hexlify(text.encode("utf-8")).decode("ascii")


def unhexed(text):
    return binascii.unhexlify(text).decode("utf-8")


def ask(url, query, sorry="FILES: the copy's database did not answer (is the address right?)"):
    """Rows of tab-separated text from the copy's database. Never prints what psql says."""
    r = subprocess.run(
        ["psql", url, "--no-psqlrc", "-At", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-c", query],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        stop(sorry)
    return [line.split("\t") for line in r.stdout.split("\n") if line != ""]


def records_of(rows):
    """{bucket: {name: (type, cache setting, size, uploader)}} from rows of ABOUT."""
    found = {}
    for row in rows:
        bucket, name, kind, cache, size, owner = (unhexed(v) for v in row)
        found.setdefault(bucket, {})[name] = (kind, cache, size, owner)
    return found


def project_of(where):
    """'local', or the ref of the hosted project <where> sends the CLI to; None when it does not
    say so in the one plain way (--local alone, or --linked with one --project-ref)."""
    refs = [where[i + 1] for i, word in enumerate(where[:-1]) if word == "--project-ref"]
    refs += [word.split("=", 1)[1] for word in where if word.startswith("--project-ref=")]
    named = sum(1 for word in where if word == "--project-ref" or word.startswith("--project-ref="))
    if named != len(refs) or len(refs) > 1 or any(word == "--" or word.startswith(("--local=", "--linked=")) for word in where):
        return None
    if "--local" in where:
        return None if refs or "--linked" in where else "local"
    return refs[0] if refs and "--linked" in where and re.fullmatch(r"[a-z0-9]{10,40}", refs[0]) else None


def files_of(folder):
    """Every regular file under a bucket's folder, as its object name (with / between parts)."""
    found = set()
    for here, _dirs, names in os.walk(folder):
        for name in names:
            path = os.path.join(here, name)
            if os.path.isfile(path) and not os.path.islink(path):
                found.add(os.path.relpath(path, folder).replace(os.sep, "/"))
    return found


def counts_of(root):
    """{bucket: files} as the backup wrote them, or None for a backup that has no such list."""
    try:
        with open(os.path.join(root, "file-counts.txt"), encoding="utf-8") as f:
            lines = [line for line in f.read().split("\n") if line]
    except FileNotFoundError:
        return None
    try:
        return {bucket: int(count) for bucket, count in (line.split("\t") for line in lines)}
    except ValueError:
        stop("FILES: NOTHING PLACED: file-counts.txt in the storage folder cannot be read (unpack the backup again)", 1)


def sendable(name):
    """Whether the CLI sends this name as it is: it puts it into the address unchanged."""
    return not (
        re.search(r"[?#%\\\x00-\x1f\x7f]", name) or name.endswith(" ") or any(part in ("", ".", "..") for part in name.split("/"))
    )


def shown(bucket):
    return bucket if re.fullmatch(r"[A-Za-z0-9._-]{1,63}", bucket) else "(a bucket)"


def reason_in(said):
    for pattern, words in REASONS:
        if re.search(pattern, said, re.IGNORECASE):
            return words
    status = re.findall(r"\bstatus (\d{3})\b", said)
    return "the project answered HTTP %s" % status[-1] if status else "the CLI gave no reason that can be shown here"


def send(tree, root, bucket, names, kind, cache, where, written):
    """Uploads one group. Returns the names that did not arrive and what the CLI said last."""
    left, idle, said = set(names), 0, ""
    for attempt in range(LIMIT):
        if not left or idle >= GIVE_UP:
            break
        top = os.path.join(tree, str(attempt), bucket)
        for name in left:
            source = os.path.join(root, bucket, *name.split("/"))
            target = os.path.join(top, *name.split("/"))
            os.makedirs(os.path.dirname(target), exist_ok=True)
            try:
                os.link(source, target)
            except OSError:
                shutil.copyfile(source, target)
        # --name=value, so that a value is never read as an option of the CLI: both are text a
        # member's upload declared.
        command = ["supabase", "--experimental", "storage", "cp", "-r", top, "ss:///"]
        if kind:
            command.append("--content-type=" + kind)
        if cache:
            command.append("--cache-control=" + cache)
        # The CLI names every file it uploads: none of that is shown.
        done = subprocess.run(command + where, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        shutil.rmtree(os.path.join(tree, str(attempt)), ignore_errors=True)
        arrived = left & written(bucket)
        left -= arrived
        idle = 0 if arrived else idle + 1
        said = "" if done.returncode == 0 else done.stdout
    if left and not said:
        return left, "the CLI reported no failure, but the records do not show the files as written"
    return left, reason_in(said) if left else ""


def main():
    args, only, work = sys.argv[1:], None, None
    while len(args) >= 2 and args[0] in ("--buckets", "--work"):
        if args[0] == "--buckets":
            only = [b for b in args[1].split(",") if b]
        else:
            work = args[1]
        args = args[2:]
    if len(args) < 3 or not os.path.isdir(args[0]):
        stop(__doc__.split("\n\n")[1].strip("\n") + "\n\nThe storage folder was not found, or an argument is missing.")
    root, url, where = os.path.abspath(args[0]), args[1], args[2:]
    work = os.path.abspath(work) if work else os.path.dirname(root)
    project = project_of(where)
    if project is None:
        stop("FILES: say which project the files go to: --linked --project-ref <ref> (or --local for a local stack)")
    for tool in ("psql", "supabase"):
        if shutil.which(tool) is None:
            stop("FILES: %s is not installed (or not on the PATH)" % tool)
    if not os.path.isdir(work):
        stop("FILES: the folder given with --work is not there")

    # The database that is asked and the project the CLI uploads to must be one and the same.
    called = ask(
        url,
        "select encode(convert_to(coalesce(public.project_url(), ''), 'utf8'), 'hex')",
        "FILES: the database at that address did not answer, or is no copy of this app (is the address right?)",
    )
    called = unhexed(called[0][0]) if called else ""
    if project == "local":
        if not re.fullmatch(r"http://(127\.0\.0\.1|localhost)(:\d+)?", called):
            stop("FILES: with --local the files go to the local stack, but the database at that address does not call itself a local one. Nothing was uploaded.")
    elif called != "https://%s.supabase.co" % project:
        stop("FILES: the database at that address does not call itself the project %s. Nothing was uploaded: the address and the ref must be the same project's." % project)

    # The folder, against what the backup wrote and against the records.
    note = os.path.join(work, "restore-files.%s.records" % project)
    head, fresh = "# " + hexed(called), None
    try:
        with open(note, encoding="ascii") as f:
            lines = f.read().split("\n")
        rows = [line.split("\t") for line in lines[1:-2]] if lines[0] == head and lines[-2:] == ["# end", ""] else None
    except (OSError, ValueError, IndexError):
        rows = None
    if rows is None:
        rows = fresh = ask(url, "select %s from storage.objects o" % ABOUT)
    records = records_of(rows)
    folders = set(b for b in os.listdir(root) if os.path.isdir(os.path.join(root, b)))
    if only is not None and [b for b in only if b not in folders and b not in records]:
        stop("FILES: --buckets names %d that the backup's folder and the copy's records do not have" % len([b for b in only if b not in folders and b not in records]))
    buckets = sorted(only if only is not None else folders | set(records))
    wrote = counts_of(root)
    plan, groups, no_file, no_record, odd, unlike = {}, {}, {}, {}, {}, []
    for bucket in buckets:
        known = records.get(bucket, {})
        have = set(n for n in (files_of(os.path.join(root, bucket)) if bucket in folders else set()) if n in known or not LITTER.search(n))
        if wrote is not None and len(have) != wrote.get(bucket, 0):
            unlike.append("%s holds %d files, the backup wrote %d" % (shown(bucket), len(have), wrote.get(bucket, 0)))
        both = have & set(known)
        plan[bucket] = sorted(n for n in both if sendable(n))
        odd[bucket] = len(both) - len(plan[bucket])
        no_file[bucket] = len(set(known) - have)
        no_record[bucket] = len(have - set(known))
        for name in plan[bucket]:
            groups.setdefault((bucket,) + known[name][:2], []).append(name)
    total, missing, loose = sum(len(names) for names in plan.values()), sum(no_file.values()), sum(no_record.values())
    if unlike:
        stop("FILES: NOTHING PLACED: the storage folder is not as the backup wrote it (%s). Unpack the backup again, into a folder of its own." % "; ".join(unlike), 1)
    if total == 0 and loose and not any(records.get(b) for b in buckets):
        stop("FILES: NOTHING PLACED: the copy's database has no record of any file, and the folder holds %d (was the data file restored into this database?)" % loose, 1)
    if total == 0 and missing and not sum(odd.values()):
        stop("FILES: NOTHING PLACED: none of the %d records has a file here (is this the backup's storage folder?)" % missing, 1)

    stuck, written = {}, {}
    if groups:
        listed = subprocess.run(["supabase", "--experimental", "storage", "ls", "ss:///"] + where, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        if listed.returncode != 0:
            stop("FILES: the Supabase CLI could not list the buckets of that project (%s). Nothing was uploaded." % reason_in(listed.stdout))
        if fresh is not None:
            # The note, before the first upload changes a record. Whole or not at all.
            with open(note + ".part", "w", encoding="ascii") as f:
                f.write("\n".join([head] + ["\t".join(row) for row in fresh] + ["# end", ""]))
            os.chmod(note + ".part", 0o600)
            os.replace(note + ".part", note)
        for old in glob.glob(os.path.join(glob.escape(work), ".restore-files-*")):
            shutil.rmtree(old, ignore_errors=True)
        started = ask(url, "select now()")[0][0]

        def since(bucket=None):
            where_sql = "where o.updated_at >= '%s'::timestamptz" % started
            if bucket is not None:
                where_sql += " and o.bucket_id = convert_from(decode('%s', 'hex'), 'utf8')" % hexed(bucket)
            return records_of(ask(url, "select %s from storage.objects o %s" % (ABOUT, where_sql)))

        # One folder a group and a try, the bucket's own layout inside it, made of links to the
        # backup's files (copies where the disk has no links).
        tree = tempfile.mkdtemp(prefix=".restore-files-", dir=work)
        try:
            for number, key in enumerate(sorted(groups)):
                bucket, kind, cache = key
                left, why = send(os.path.join(tree, str(number)), root, bucket, groups[key], kind, cache, where, lambda b: set(since(b).get(b, {})))
                if left:
                    stuck.setdefault(bucket, []).append("%d: %s" % (len(left), why))
            written = since()
        finally:
            shutil.rmtree(tree, ignore_errors=True)

    late, different, others, bare = 0, 0, 0, []
    for bucket in buckets:
        want, got, known = set(plan[bucket]), written.get(bucket, {}), records.get(bucket, {})
        if want:
            line = "FILES %s: %d of %d placed" % (shown(bucket), len(want & set(got)), len(want))
        elif known and no_file[bucket] == len(known):
            line = "FILES %s: none to place" % shown(bucket)
            bare.append("%s has no file for any of its %d records" % (shown(bucket), len(known)))
        else:
            line = "FILES %s: none to place" % shown(bucket)
        if want - set(got):
            late += len(want - set(got))
            line += " (NOT ALL: did not arrive: %s)" % "; ".join(stuck.get(bucket, ["%d" % len(want - set(got))]))
        if set(got) - want:
            others += len(set(got) - want)
            line += "; %d other objects were written meanwhile" % len(set(got) - want)
        changed = [sum(1 for name in want & set(got) if got[name][i] != known[name][i]) for i in (0, 1, 2, 3)]
        if any(changed):
            different += sum(1 for name in want & set(got) if got[name] != known[name])
            line += "; not as their record says: %s" % ", ".join("the %s of %d" % (KINDS[i], changed[i]) for i in (0, 1, 2, 3) if changed[i])
        if no_file[bucket]:
            line += "; %d records have no file in the backup" % no_file[bucket]
        if no_record[bucket]:
            line += "; %d files have no record and were left out" % no_record[bucket]
        if odd[bucket]:
            line += "; %d files have a name the upload cannot carry and were left out" % odd[bucket]
        print(line)
    problems = []
    if late:
        problems.append("%d files did not arrive (run the same command again: an upload replaces what is there)" % late)
    if different:
        problems.append("%d of %d files are not as their record says (the lines above say in what)" % (different, total))
    if sum(odd.values()):
        problems.append("%d files have a name the upload cannot carry and were left out" % sum(odd.values()))
    if others:
        problems.append("%d objects were written that this run did not send (is something else writing to the copy?)" % others)
    if bare and wrote is None:
        problems.append("%s (was the backup unpacked completely?)" % "; ".join(bare))
    if problems:
        print("FILES: NOT DONE: %s" % "; ".join(problems))
        return 1
    print(
        "FILES: ALL PLACED (%d files in %d groups of one type and cache setting, each as its record said before the first upload)%s"
        % (total, len(groups), ", and %d records have no file in the backup" % missing if missing else "")
    )
    return 0


def halt(_signal, _frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    for name in ("SIGTERM", "SIGHUP"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), halt)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("FILES: stopped before the end. Run the same command again.")
        sys.exit(130)
    except OSError as e:
        # The message of the error would name a file.
        print("FILES: a file or folder could not be read or written (%s). Run the same command again once that is solved." % os.strerror(e.errno or 0))
        sys.exit(2)
    except Exception as e:  # noqa: BLE001 - a traceback would show names
        at = e.__traceback__
        while at.tb_next is not None:
            at = at.tb_next
        print("FILES: stopped by a fault of the script itself (%s at line %d)" % (type(e).__name__, at.tb_lineno))
        sys.exit(2)
