#!/usr/bin/env python3
"""Puts the files of a backup back into the buckets of a restored copy.

  restore-files.py [--buckets a,b,c] <storage folder of the backup> <database address of the copy> <where>...

<where> is what the Supabase CLI takes to name the copy: `--linked --project-ref <ref>` for a
hosted project (docs/ops/backup-restore.md), `--local` for a local stack (the restore check).
Anything else given there goes to the CLI too (`--jobs 4` uploads four files at a time). Without
--buckets every bucket counts that has a folder in the backup or a record in the copy.

The records of the files (storage.objects) came with the data file; the upload fills them and
must leave each one as it was. So every file goes up with the type and the cache setting its own
record holds. The CLI alone sends the type it reads from a file's first bytes, and a bucket
refuses a type it does not allow: one file whose bytes are not what it was stored as (any
signed-in member can store one through the API) would end the upload of its whole bucket there.
Files are grouped by bucket, type and cache setting, and each group is one
`supabase storage cp -r`.

A file without a record is left out (it was uploaded while the backup was made, and nothing in
the data points at it); a record without a file is counted and said. Afterwards the copy's
database is asked which objects were written, and each one's type, size, cache setting and
uploader are compared with what its record said before.

Prints counts and bucket names, never the name of a file. Ends with `FILES: ALL PLACED` and
exit 0 when every file of the backup that has a record was written and reads as recorded (and
says how many records have no file); otherwise says what is missing or different and exits 1,
also when the folder holds no file of any record although records exist (a wrong folder). It
can be run again: an upload replaces what is there.
"""
import binascii
import os
import re
import shutil
import subprocess
import sys
import tempfile

TRIES = 3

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


def stop(text):
    print(text)
    sys.exit(2)


def ask(url, query):
    """Rows of tab-separated text from the copy's database. Never prints what psql says."""
    r = subprocess.run(
        ["psql", url, "--no-psqlrc", "-At", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-c", query],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        stop("FILES: the copy's database did not answer (is the address right?)")
    return [line.split("\t") for line in r.stdout.split("\n") if line != ""]


def objects(url, where=""):
    """{bucket: {name: (type, cache setting, size, uploader)}} of the copy's object records."""
    found = {}
    for row in ask(url, "select %s from storage.objects o %s" % (ABOUT, where)):
        bucket, name, kind, cache, size, owner = (binascii.unhexlify(v).decode("utf-8") for v in row)
        found.setdefault(bucket, {})[name] = (kind, cache, size, owner)
    return found


def plain(value):
    """A type or cache setting as it may be shown: it is text a member's upload declared."""
    return value if re.fullmatch(r"[A-Za-z0-9.+=/-]{1,60}", value) else "(other)" if value else "(none)"


def files_of(folder):
    """Every regular file under a bucket's folder, as its object name (with / between parts)."""
    found = set()
    for here, _dirs, names in os.walk(folder):
        for name in names:
            path = os.path.join(here, name)
            if os.path.isfile(path) and not os.path.islink(path):
                found.add(os.path.relpath(path, folder).replace(os.sep, "/"))
    return found


def main():
    args, only = sys.argv[1:], None
    if len(args) >= 2 and args[0] == "--buckets":
        only, args = [b for b in args[1].split(",") if b], args[2:]
    if len(args) < 3 or not os.path.isdir(args[0]):
        stop(__doc__.split("\n\n")[1].strip("\n") + "\n\nThe storage folder was not found, or an argument is missing.")
    root, url, where = os.path.abspath(args[0]), args[1], args[2:]
    for tool in ("psql", "supabase"):
        if shutil.which(tool) is None:
            stop("FILES: %s is not installed (or not on the PATH)" % tool)

    records = objects(url)
    folders = set(b for b in os.listdir(root) if os.path.isdir(os.path.join(root, b)))
    buckets = sorted(only if only is not None else folders | set(records))
    plan, groups, no_file, no_record = {}, {}, {}, {}
    for bucket in buckets:
        have = files_of(os.path.join(root, bucket)) if bucket in folders else set()
        known = records.get(bucket, {})
        plan[bucket] = sorted(have & set(known))
        no_file[bucket] = len(set(known) - have)
        no_record[bucket] = len(have - set(known))
        for name in plan[bucket]:
            groups.setdefault((bucket,) + known[name][:2], []).append(name)

    # One folder a group, the bucket's own layout inside it, made of links to the backup's files
    # (copies where the disk has no links).
    try:
        work = tempfile.mkdtemp(prefix=".restore-files-", dir=os.path.dirname(root))
    except OSError:
        work = tempfile.mkdtemp(prefix="restore-files-")
    stopped = {}
    try:
        started = ask(url, "select now()")[0][0]
        for number, key in enumerate(sorted(groups)):
            bucket, kind, cache = key
            top = os.path.join(work, str(number), bucket)
            for name in groups[key]:
                source = os.path.join(root, bucket, *name.split("/"))
                target = os.path.join(top, *name.split("/"))
                os.makedirs(os.path.dirname(target), exist_ok=True)
                try:
                    os.link(source, target)
                except OSError:
                    shutil.copyfile(source, target)
            command = ["supabase", "--experimental", "storage", "cp", "-r", top, "ss:///"]
            if kind:
                command += ["--content-type", kind]
            if cache:
                command += ["--cache-control", cache]
            for _ in range(TRIES):
                # The CLI names every file it uploads: none of that is shown.
                done = subprocess.run(command + where, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if done.returncode == 0:
                    break
            else:
                stopped.setdefault(bucket, []).append("%d files of type %s, cache %s" % (len(groups[key]), plain(kind), plain(cache)))
        written = objects(url, "where o.updated_at >= '%s'::timestamptz" % started)
    finally:
        shutil.rmtree(work, ignore_errors=True)

    whole, different = True, 0
    for bucket in buckets:
        want, got = len(plan[bucket]), written.get(bucket, {})
        line = "FILES %s: %d of %d placed" % (bucket, len(set(got) & set(plan[bucket])), want) if want else "FILES %s: none to place" % bucket
        if set(got) != set(plan[bucket]) or bucket in stopped:
            whole = False
            line += " (NOT ALL: %d objects were written" % len(got)
            line += "; the upload stopped for: %s)" % "; ".join(stopped[bucket]) if bucket in stopped else ")"
        changed = sum(1 for name, about in got.items() if about != records.get(bucket, {}).get(name, about))
        if changed:
            different += changed
            line += "; %d read differently than their record did (type, size, cache setting or uploader)" % changed
        if no_file[bucket]:
            line += "; %d records have no file in the backup" % no_file[bucket]
        if no_record[bucket]:
            line += "; %d files have no record and were left out" % no_record[bucket]
        print(line)
    total, missing = sum(len(names) for names in plan.values()), sum(no_file.values())
    if not whole:
        print("FILES: NOT ALL PLACED. Run the same command again (an upload replaces what is there).")
        return 1
    if total == 0 and missing:
        print("FILES: NOTHING PLACED: %d records have no file here (is this the backup's storage folder?)" % missing)
        return 1
    if different:
        print("FILES: PLACED, BUT %d OF %d READ DIFFERENTLY THAN THEIR RECORD DID (the lines above say where)" % (different, total))
        return 1
    print(
        "FILES: ALL PLACED (%d files in %d groups of one type and cache setting, each as its record says)%s"
        % (total, len(groups), ", and %d records have no file in the backup" % missing if missing else "")
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
