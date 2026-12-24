#!/usr/bin/env python3
"""Puts the files of a backup back into the buckets of a restored copy.

  restore-files.py [--buckets a,b,c] [--jobs N] [--work <folder>] <folder of the backup> <database address of the copy> --linked --project-ref <ref>
  restore-files.py [the same options] <folder of the backup> <database address of the copy> --local

<folder of the backup> is the backup as unpacked: it holds data.sql and the folder storage. The
copy is named in one of the two ways above and in no other: `--linked --project-ref <ref>` for a
hosted project (docs/ops/backup-restore.md), `--local` for a local stack (the restore check). The
CLI gets those words from this script, never the ones typed: it reads `--local false`, `--no-local`
or a second `--project-ref` in ways of its own. Without --buckets every bucket counts that has a
folder in the backup or a record in its data file. --jobs is how many files the CLI sends at a
time (1 without it). --work is where the script keeps its links while it runs; without it that
is the folder of the backup.

What a backup says about a file is its row of storage.objects in data.sql: the type, the size,
the cache setting and who uploaded it. The script reads those rows from the data file itself, on
every run. The copy's database got the same rows when the data file was restored, but an upload
writes a row again, so after a first run the database is no witness of what the backup said.

Every file goes up with the type and the cache setting of its row. The CLI alone sends the type
it reads from a file's first bytes, and a bucket refuses a type it does not allow: one file whose
bytes are not what it was stored as (any signed-in member can store one through the API) would
end the upload of its whole bucket there. Files are grouped by bucket, type and cache setting,
and each group is one `supabase storage cp -r`. A group that stops is sent again without the
files that arrived. The CLI stops at the first file the project refuses and sends none after
it, so such a file is found by sending it alone, set aside and counted, and the rest goes on.
(One type the CLI does not send as given: one that holds the text text/plain it replaces by the
type it knows for the ending of the file's name. Such a file is counted and said, and its type
is not held against its row.)

Before anything is uploaded:
- the copy must call itself the project named (public.project_url()), so the files cannot go to
  another project than the one whose database is asked; and a database address that itself names
  a hosted project (the pooler's user name postgres.<ref>, or the host db.<ref>.supabase.co) must
  name that one, whatever the copy calls itself;
- the folder must hold as many files a bucket as the backup wrote (file-counts.txt in the
  storage folder, when the backup has one: how many files, and how many of them are not named
  like the litter a computer leaves in a folder that is looked at; that second number must fit
  exactly, so one such litter file cannot stand in for a file that is missing): a backup that
  was not unpacked completely, or two unpacked into one folder, stop here; so does a disk that
  keeps A.jpg and a.jpg as one file when the backup has such a pair;
- no bucket may keep older versions of its objects (the backup holds one file a name, and its
  restore puts back no versions): the script stops when the data file or the copy has a row of
  an older version, of a deletion that is kept as a row, or of a versioned object;
- the CLI must be able to list the project's buckets (signed in, and the ref is one it may use).

Only a file whose row is still in the copy's database is sent: a row that was deleted there since
the restore (an account closed again, a photo removed) stays deleted, on every run, and is
counted. So is a row the copy has and the data file does not (an upload since the restore; right
after a restore there is none, unless this is not the backup that was restored). The rows are
looked up again before every call of the CLI. An upload cannot be told to write only where a row
is, so a file whose row is deleted in the moment between that look and its upload is stored
again, under a row of its own. The script sees that afterwards (the row under the name is not the
one it saw, is younger than the run and has no uploader), counts it, writes bucket, name and the
new row's id to stored-again.txt in the folder it works in and ends with NOT DONE: such a file is
to be removed from its bucket again. A later run does not need that list to know such a row: the
data file has every row's id, a restore keeps the ids and so does an upload over a row, so a row
under one of the backup's names that has another id was made since the restore. No file is sent
over such a row. One without an uploader is taken for a file stored again (by a run of this
script, also one that was stopped before its end or that worked in another folder): the run lists
it and says NOT DONE as long as it is there, and the list goes when none is. (The row alone
cannot tell such a file from one a person put back by hand without an uploader, as the dashboard
does; the script says so and names it all the same.) One with an uploader is somebody's own
upload under the same name: it is counted with the rows the backup does not have. (A data file
without the id column: then the list of an earlier run is all that tells such a row.) A file
without a row in the data file is left out (it was uploaded while the backup was made, and
nothing in the data points at it); a row without a file is counted and said. A file whose name
the CLI cannot send as it is (it puts the name into the address unchanged: ? # % or a backslash,
a control character, a space at the end) is left out and counted. A file counts as placed when
the row the script saw at its start holds a new version, written since the run began: every
upload writes one. Each placed file's type, size, cache setting and uploader are then compared
with the data file's row.

Prints counts and bucket names, never the name of a file or other text a member chose (progress
goes to the error stream, a line a group). Ends with `FILES: ALL PLACED` and exit 0 when every
file of the backup whose row the copy still has was written and reads as the data file says.
`FILES: NOT DONE: ...` (exit 1) says what is missing, refused or different; `FILES: NOTHING
PLACED: ...` (exit 1) that nothing was uploaded and why; exit 2 is a call that cannot work (a
missing tool, a wrong address, another project). It can be run again at any time: an upload
replaces what is there.
"""
import binascii
import collections
import glob
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import unicodedata

GIVE_UP = 3  # tries of one group in a row that bring no file further

# What the copy's database says about a file, as hex (an object name and a declared type are a
# member's text): bucket, name, then the four things an upload must leave as they were. The
# uploader is read through to_jsonb because Storage versions differ in which of the two columns
# they have.
ABOUT = ", ".join(
    "encode(convert_to(coalesce(%s, ''), 'utf8'), 'hex')" % column
    for column in (
        "o.bucket_id",
        "o.name",
        "o.metadata ->> 'mimetype'",
        "o.metadata ->> 'cacheControl'",
        "o.metadata ->> 'size'",
        "coalesce(to_jsonb(o) ->> 'owner_id', to_jsonb(o) ->> 'owner')",
    )
)
KINDS = ("type", "cache setting", "size", "uploader")
# What tells one row from another and one upload from the next: the row's id (an upload over a
# row keeps it, an upload where no row is makes one) and its version (every upload writes a new
# one). Then whether the row is one a bucket that keeps versions holds beside the current one;
# read through to_jsonb because older Storage versions have no such columns.
MARKS = (
    "o.id::text, encode(convert_to(coalesce(o.version, ''), 'utf8'), 'hex'), "
    "(to_jsonb(o) ->> 'archived_at' is not null or to_jsonb(o) ->> 'is_delete_marker' = 'true'"
    " or to_jsonb(o) ->> 'is_versioned' = 'true')::int"
)
Row = collections.namedtuple("Row", "record id version written made")
# Where the files are listed that were stored again after their row was deleted (see above): a
# line a file, of its bucket, its name and the id of the row the upload made, with tabs between.
AGAIN = "stored-again.txt"
# What a terminal's colours are made of: the CLI may put them into its words.
COLOURS = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
# Files a computer puts into a folder that is looked at: no object of the backup unless a row
# names one.
LITTER = re.compile(r"(?:^|/)(?:\.DS_Store|Thumbs\.db|desktop\.ini|\._[^/]*)\Z")
# A data file as `supabase db dump --data-only --use-copy` writes it: a block a table, one row a
# line, a tab between fields, a line of \. at the end.
BLOCK = re.compile(rb'^COPY "((?:[^"]|"")+)"\."((?:[^"]|"")+)" \((.*)\) FROM stdin;\n$')
END = b"\\.\n"
ESCAPED = {0x62: 0x08, 0x66: 0x0C, 0x6E: 0x0A, 0x72: 0x0D, 0x74: 0x09, 0x76: 0x0B}
UNREADABLE = "FILES: NOTHING PLACED: the rows of storage.objects in the backup's data.sql cannot be read (is the file whole? unpack the backup again)"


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


def looked(url, started=None, bucket=None):
    """What the copy's database holds now, of one bucket or of all: ({bucket: {name: Row}}, and
    {bucket: how many rows of older versions and the like}, which are in no bucket's names).
    With the time the run began, a Row also says whether it was written, and made, since."""
    marks = "(o.updated_at >= '%s'::timestamptz)::int, (o.created_at >= '%s'::timestamptz)::int" % (started, started) if started else "0, 0"
    only = " where o.bucket_id = convert_from(decode('%s', 'hex'), 'utf8')" % hexed(bucket) if bucket is not None else ""
    found, kept = {}, {}
    for row in ask(url, "select %s, %s, %s from storage.objects o%s" % (ABOUT, MARKS, marks, only)):
        where, name, kind, cache, size, owner = (unhexed(v) for v in row[:6])
        if row[8] == "1":
            kept[where] = kept.get(where, 0) + 1
            continue
        found.setdefault(where, {})[name] = Row((kind, cache, size, owner), row[6], unhexed(row[7]), row[9] == "1", row[10] == "1")
    return found, kept


def plain(raw):
    """A field of COPY's text format as the text it stands for; None for a field that is null."""
    if raw == b"\\N":
        return None
    if b"\\" not in raw:
        return raw.decode("utf-8")
    out, i = bytearray(), 0
    while i < len(raw):
        if raw[i] == 0x5C and i + 1 < len(raw):
            out.append(ESCAPED.get(raw[i + 1], raw[i + 1]))
            i += 2
        else:
            out.append(raw[i])
            i += 1
    return out.decode("utf-8")


def said(meta, key):
    """What `metadata ->> key` gives in the database, for the metadata a data file holds."""
    value = meta.get(key) if isinstance(meta, dict) else None
    if value is None:
        return ""
    if isinstance(value, str):  # a number too: it is read as the text the file has
        return value
    if isinstance(value, bool):
        return "true" if value else "false"
    return "\x00"  # a list or an object: the database's text of it is not rebuilt here, so it never compares equal


def backed_up(path):
    """({bucket: {name: (type, cache setting, size, uploader, id)}} as the backup's data file has
    the rows of storage.objects, the id None when the block has no such column, and {bucket: how
    many rows of older versions and the like}, which are in no bucket's names); (None, {}) when
    it has no block of the table."""
    found, kept = None, {}
    with open(path, "rb") as f:
        for line in f:
            block = BLOCK.match(line) if line.startswith(b"COPY ") else None
            if block is None:
                continue
            ended = False
            if (block.group(1), block.group(2)) != (b"storage", b"objects"):
                # Another table's rows. They are passed over as rows, so that no text in one of
                # them can be taken for the start of a block.
                for row in f:
                    if row == END:
                        ended = True
                        break
                if not ended:
                    stop(UNREADABLE, 1)
                continue
            columns = [c[1:-1].replace('""', '"') for c in re.findall(r'"(?:[^"]|"")+"', block.group(3).decode("utf-8"))]
            at = {c: i for i, c in enumerate(columns)}
            if not {"bucket_id", "name", "metadata"} <= set(at):
                stop(UNREADABLE, 1)
            found = {} if found is None else found
            for row in f:
                if row == END:
                    ended = True
                    break
                fields = row[:-1].split(b"\t")
                if len(fields) != len(columns):
                    stop(UNREADABLE, 1)
                bucket, name, meta = (plain(fields[at[c]]) for c in ("bucket_id", "name", "metadata"))
                if (
                    ("archived_at" in at and plain(fields[at["archived_at"]]) is not None)
                    or any(c in at and plain(fields[at[c]]) == "t" for c in ("is_delete_marker", "is_versioned"))
                ):
                    kept[bucket or ""] = kept.get(bucket or "", 0) + 1
                    continue
                try:
                    meta = None if meta is None else json.loads(meta, parse_int=str, parse_float=str)
                except ValueError:
                    stop(UNREADABLE, 1)
                owners = (plain(fields[at[c]]) for c in ("owner_id", "owner") if c in at)
                owner = next((v for v in owners if v is not None), "")
                ident = plain(fields[at["id"]]) if "id" in at else None
                found.setdefault(bucket or "", {})[name or ""] = (said(meta, "mimetype"), said(meta, "cacheControl"), said(meta, "size"), owner, ident)
            if not ended:
                stop(UNREADABLE, 1)
    return found, kept


def target_of(where):
    """('local' or the hosted project's ref, the CLI's words for it), or None when <where> is not
    one of the two plain forms."""
    if where == ["--local"]:
        return "local", ["--local"]
    ref = None
    if len(where) == 3 and where[:2] == ["--linked", "--project-ref"]:
        ref = where[2]
    elif len(where) == 3 and where[0] == "--project-ref" and where[2] == "--linked":
        ref = where[1]
    elif len(where) == 2 and "--linked" in where:
        other = where[1 - where.index("--linked")]
        ref = other[len("--project-ref=") :] if other.startswith("--project-ref=") else None
    if ref is not None and re.fullmatch(r"[a-z0-9]{10,40}", ref):
        return ref, ["--linked", "--project-ref", ref]
    return None


def ref_in(address):
    """The hosted project a database address names by itself: the pooler's user name
    (postgres.<ref>) or the direct host (db.<ref>.supabase.co), in an address or in psql's
    key=value words; None for an address that names none (a local one, a service name)."""
    for form in (
        r"//postgres\.([a-z0-9]+)[:@]",
        r"(?:^|[\s?&])user=postgres\.([a-z0-9]+)(?:[\s&]|$)",
        r"[/@]db\.([a-z0-9]+)\.supabase\.co(?:[:/?]|$)",
        r"(?:^|[\s?&])host=db\.([a-z0-9]+)\.supabase\.co(?:[\s&]|$)",
    ):
        found = re.search(form, address)
        if found:
            return found.group(1)
    return None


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
    """{bucket: (files, files not named like litter)} as the backup wrote them, the second None
    in a list that has one number a bucket; None for a backup that has no such list."""
    try:
        with open(os.path.join(root, "file-counts.txt"), encoding="utf-8") as f:
            lines = [line for line in f.read().split("\n") if line]
    except FileNotFoundError:
        return None
    found = {}
    try:
        for bucket, count, *more in (line.split("\t") for line in lines):
            every, neat = int(count), int(more[0]) if more else None
            if len(more) > 1 or every < 0 or (neat is not None and not 0 <= neat <= every):
                raise ValueError
            found[bucket] = (every, neat)
    except ValueError:
        stop("FILES: NOTHING PLACED: file-counts.txt in the storage folder cannot be read (unpack the backup again)", 1)
    return found


def listed_again(path):
    """{(bucket, name): the id of the row} from the list an earlier run left there (see AGAIN)."""
    found = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f.read().split("\n"):
                if line.count("\t") == 2:
                    bucket, name, row = line.split("\t")
                    found[(bucket, name)] = row
    except FileNotFoundError:
        pass
    return found


def list_again(path, rows):
    """Writes the list (see AGAIN); takes it away when there is nothing to list."""
    if rows:
        with open(path, "w", encoding="utf-8") as f:
            f.write("".join("%s\t%s\t%s\n" % (key[0], key[1], row) for key, row in sorted(rows.items())))
    elif os.path.lexists(path):
        os.remove(path)


def one_letter(root):
    """Whether the disk under this folder keeps A.jpg and a.jpg as one file (a Mac's own disk
    does): asked of the disk itself, with the name of something the folder holds."""
    names = os.listdir(root)
    for name in names:
        other = name.swapcase()
        if other != name and other not in names:
            return os.path.lexists(os.path.join(root, other))
    return False


def alike(names):
    """How many of these names such a disk cannot keep apart from another of them: the name, or
    a folder in it, is spelled as another's, capitals aside."""
    spelled = {}
    for name in names:
        parts = name.split("/")
        for i in range(1, len(parts) + 1):
            part = "/".join(parts[:i])
            flat = unicodedata.normalize("NFD", unicodedata.normalize("NFD", part).casefold())
            spelled.setdefault(flat, set()).add(part)
    clash = set(part for group in spelled.values() if len(group) > 1 for part in group)
    return sum(1 for name in names if any("/".join(name.split("/")[:i]) in clash for i in range(1, name.count("/") + 2)))


def sendable(name):
    """Whether the CLI sends this name as it is: it puts it into the address unchanged."""
    return not (
        re.search(r"[?#%\\\x00-\x1f\x7f]", name) or name.endswith(" ") or any(part in ("", ".", "..") for part in name.split("/"))
    )


def carried(value):
    """Whether a recorded type or cache setting can be given to the CLI as it is."""
    return not re.search(r"[\x00-\x1f\x7f]", value)


def shown(bucket):
    return bucket if re.fullmatch(r"[A-Za-z0-9._-]{1,63}", bucket) else "(a bucket)"


def in_order(names):
    """The order the CLI sends a folder in: the names of each folder sorted, as JavaScript sorts."""
    return sorted(names, key=lambda name: [part.encode("utf-16-be", "surrogatepass") for part in name.split("/")])


def reason_in(words):
    """What can be shown of why the CLI failed (its own words name files), and whether it is the
    project's lasting refusal of one file. Only the CLI's fixed phrases and the answer's status
    and error code are read, never a message: that can hold a file's name."""
    words = COLOURS.sub("", words)
    status = re.findall(r"Error status (\d{3}): (.*)", words)
    if status:
        code, body = status[-1]
        try:
            answer = json.loads(body)
        except ValueError:
            answer = None
        answer = answer if isinstance(answer, dict) else {}
        inner, error = str(answer.get("statusCode", "")), str(answer.get("error", "")).lower()
        code = inner if re.fullmatch(r"\d{3}", inner) else code
        if code == "415" or error == "invalid_mime_type":
            return "a file's type is not one its bucket takes", True
        if code == "413" or error in ("payload too large", "entitytoolarge"):
            return "a file is larger than its bucket takes", True
        if error == "bucket not found":
            return "the project has no such bucket", False
        if code in ("401", "403"):
            return "the project refused the CLI's key", False
        # (423: the object is being written or removed by someone else at this moment.)
        return "the project answered HTTP %s" % code, code[0] == "4" and code not in ("404", "408", "423", "429")
    if "Access token not provided" in words:
        return "the CLI is not signed in (supabase login, or SUPABASE_ACCESS_TOKEN)", False
    if "Invalid access token format" in words:
        return "the CLI's access token is not one in the form it takes (supabase login, or SUPABASE_ACCESS_TOKEN)", False
    if "Authorization failed for the access token and project ref pair" in words:
        return "the CLI's access token may not use that project (supabase login, or SUPABASE_ACCESS_TOKEN)", False
    if "failed to get api keys" in words:
        return "the Supabase API could not be reached", False
    if "failed to execute http request" in words:
        return "the project could not be reached", False
    return "the CLI gave no reason that can be shown here", False


def send(tree, root, bucket, names, kind, cache, where, jobs, first, look):
    """Uploads one group. <first> is {name: (id, version)} of each file's row as the plan saw it,
    <look> gives the bucket's rows as they are now. Returns the files the project refused
    ({name: why}), the names that did not arrive for another reason, and that reason."""
    left, refused, idle, last, tries = set(names), {}, 0, "", [0]

    def cp(these):
        """One `storage cp -r` of these names: its exit code, its words without the lines that
        name files, and the order it announced the files in."""
        top = os.path.join(tree, str(tries[0]), bucket)
        tries[0] += 1
        for name in these:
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
        if jobs:
            command.append("--jobs=" + jobs)
        done = subprocess.run(command + where, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        shutil.rmtree(os.path.dirname(top), ignore_errors=True)
        # "Uploading: <file> => /<bucket>/<name>", one a file, before the first upload.
        head, middle, order, words = "Uploading: " + top + os.sep, " => /" + bucket + "/", [], []
        for line in COLOURS.sub("", done.stdout).split("\n"):
            if not line.startswith("Uploading: "):
                words.append(line)
            elif line.startswith(head):
                size = (len(line) - len(head) - len(middle)) // 2
                name = line[len(head) : len(head) + size].replace(os.sep, "/")
                if size > 0 and line[len(head) + size :] == middle + name:
                    order.append(name)
        return done.returncode, "\n".join(words), order

    def settle():
        """Takes out of what is left to send every file that needs no upload, or no further one:
        the row the plan saw holds a new version, written since the run began (the file
        arrived), or the row under its name is not that row any more (deleted in the copy
        since, or another in its place: an upload now would make the row again, or write over
        the other). Returns how many."""
        now = look(bucket).get(bucket, {})
        done = set(n for n in left if n not in now or now[n].id != first[n][0] or (now[n].written and now[n].version != first[n][1]))
        left.difference_update(done)
        return len(done)

    settle()
    while left and idle < GIVE_UP:
        code, words, order = cp(left)
        last = "" if code == 0 else words
        if settle():
            idle = 0
            continue
        moved = False
        if code != 0 and reason_in(words)[1]:
            # The CLI stopped at a file the project refuses, and sent none after it. Sent alone,
            # in the CLI's own order, each file shows whether it is such a one, until one goes
            # through: then the rest goes as a group again.
            for name in [n for n in order if n in left] or in_order(left):
                if name not in left:
                    continue
                code, words, _ = cp([name])
                settle()
                if name not in left:
                    moved = True
                    break
                why, lasting = reason_in(words)
                if code == 0 or not lasting:
                    last = last if code == 0 else words
                    break
                refused[name] = why
                left.discard(name)
                moved = True
        idle = 0 if moved else idle + 1
    if left and not last:
        return refused, left, "the CLI reported no failure, but the records do not show the files as written"
    return refused, left, reason_in(last)[0] if left else ""


def main():
    args, only, work, jobs = sys.argv[1:], None, None, None
    while len(args) >= 2 and args[0] in ("--buckets", "--jobs", "--work"):
        if args[0] == "--buckets":
            only = [b for b in args[1].split(",") if b]
            if not only:
                stop("FILES: --buckets names no bucket")
        elif args[0] == "--jobs":
            jobs = args[1]
            if not re.fullmatch(r"[1-9]|1[0-6]", jobs):
                stop("FILES: --jobs takes a number from 1 to 16")
        else:
            work = args[1]
        args = args[2:]
    if len(args) < 3 or not os.path.isdir(os.path.join(args[0], "storage")) or not os.path.isfile(os.path.join(args[0], "data.sql")):
        stop("\n\n".join(__doc__.split("\n\n")[1:2]).strip("\n") + "\n\nThe folder of the backup was not found (it holds data.sql and the folder storage), or an argument is missing.")
    target = target_of(args[2:])
    if target is None:
        stop("FILES: say which project the files go to, in these words and no others: --linked --project-ref <ref> (or --local for a local stack)")
    project, where = target
    backup, url = os.path.abspath(args[0]), args[1]
    root = os.path.join(backup, "storage")
    work = os.path.abspath(work) if work else backup
    for tool in ("psql", "supabase"):
        if shutil.which(tool) is None:
            stop("FILES: %s is not installed (or not on the PATH)" % tool)
    if not os.path.isdir(work):
        stop("FILES: the folder given with --work is not there")

    # The database that is asked and the project the CLI uploads to must be one and the same: by
    # the address's own words where it has some, and by what the database calls itself.
    named = ref_in(url)
    if project != "local" and named is not None and named != project:
        stop("FILES: the database address names the project %s, and the files would go to the project %s. Nothing was uploaded: the address and the ref must be the same project's." % (named, project))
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

    # What the backup says (its data file), what the copy still has (its database), and what the
    # folder holds, against what the backup wrote there.
    backed, backed_versions = backed_up(os.path.join(backup, "data.sql"))
    if backed is None:
        stop("FILES: NOTHING PLACED: data.sql in the backup's folder has no rows of storage.objects (is this the folder of a backup?)", 1)
    live, live_versions = looked(url)
    folders = set(b for b in os.listdir(root) if os.path.isdir(os.path.join(root, b)))
    nowhere = [b for b in only or [] if b not in folders and b not in backed and b not in backed_versions]
    if nowhere:
        stop("FILES: --buckets names %d that the backup has neither a folder nor a record of" % len(nowhere))
    buckets = sorted(only if only is not None else folders | set(backed) | set(backed_versions))
    versions = [
        "%s (%d such records in the backup's data file, %d in the copy)" % (shown(b), backed_versions.get(b, 0), live_versions.get(b, 0))
        for b in buckets
        if backed_versions.get(b) or live_versions.get(b)
    ]
    if versions:
        stop("FILES: NOTHING PLACED: a bucket keeps older versions of its objects, or deletions as records: %s. The backup holds one file a name, and neither it nor this script puts versions back." % "; ".join(versions), 1)
    wrote = counts_of(root)
    # What an earlier run listed as stored again, as far as it is still so: the row is there, with
    # that id. The list is put right at once, so that a run that stops below leaves no stale one.
    noted = listed_again(os.path.join(work, AGAIN))
    earlier = dict((key, row) for key, row in noted.items() if key[1] in live.get(key[0], {}) and live[key[0]][key[1]].id == row)
    if earlier != noted:
        list_again(os.path.join(work, AGAIN), earlier)
    plan, groups, no_file, no_record, odd, gone, beyond, kept, unlike, unlisted = {}, {}, {}, {}, {}, {}, {}, {}, [], []
    for bucket in buckets:
        known = backed.get(bucket, {})
        here = files_of(os.path.join(root, bucket)) if bucket in folders else set()
        have = set(n for n in here if n in known or not LITTER.search(n))
        if wrote is not None and bucket in wrote:
            every, neat = wrote[bucket]
            tidy = sum(1 for n in here if not LITTER.search(n))
            if neat is None:
                # A list with one number a bucket. Litter without a row may be the backup's own
                # file (then the backup counted it) or this computer's (then it did not): the
                # folder is as written when the number fits either way.
                if not len(have) <= every <= len(here):
                    unlike.append("%s holds %d files, the backup wrote %d" % (shown(bucket), len(have) if every < len(have) else len(here), every))
            elif tidy != neat:
                # This computer adds litter only: every other file is the backup's, to the number.
                unlike.append("%s holds %d files, the backup wrote %d" % (shown(bucket), tidy, neat))
            elif len(here) - tidy < every - neat:
                unlike.append("%s holds %d files, the backup wrote %d" % (shown(bucket), len(here), every))
        if wrote is not None and bucket not in wrote and known:
            unlisted.append("%s has %d records and is not among the buckets whose files the backup copied" % (shown(bucket), len(known)))
        both, there = have & set(known), set(live.get(bucket, {}))
        # A row under one of the backup's names that is not the backup's own (see above): it has
        # another id than the data file's row. No file is sent over it. Without an uploader it is
        # a file stored again; with one it is somebody's upload, which the backup does not have,
        # in the place of a row it had. An earlier run's list is asked only where the data file
        # has no id: a list left by the run of another backup must not speak against this one's
        # own rows.
        swapped = set(n for n in both & there if known[n][4] is not None and live[bucket][n].id != known[n][4])
        told = set(n for n in both & there if known[n][4] is None and earlier.get((bucket, n)) == live[bucket][n].id)
        kept[bucket] = dict((n, live[bucket][n].id) for n in told | set(n for n in swapped if not live[bucket][n].record[3]))
        theirs = swapped - set(kept[bucket])
        plan[bucket] = sorted(n for n in (both & there) - set(kept[bucket]) - theirs if sendable(n) and carried(known[n][0]) and carried(known[n][1]))
        odd[bucket] = len(both & there) - len(kept[bucket]) - len(theirs) - len(plan[bucket])
        gone[bucket] = len(both - there) + len(theirs)
        beyond[bucket] = len(there - set(known)) + len(theirs)
        no_file[bucket] = len(set(known) - have)
        no_record[bucket] = len(have - set(known))
        for name in plan[bucket]:
            groups.setdefault((bucket,) + known[name][:2], []).append(name)
    total, missing, loose = sum(len(names) for names in plan.values()), sum(no_file.values()), sum(no_record.values())
    deleted, waiting = sum(gone.values()), sum(odd.values()) + sum(len(names) for names in kept.values())
    mixed = sum(alike(backed.get(bucket, {})) for bucket in buckets) if one_letter(root) else 0
    if mixed:
        stop("FILES: NOTHING PLACED: %d file names of the backup differ from another only in capital letters, and the disk this folder is on keeps such names as one file. Unpack the backup on a disk that tells them apart, and run this there." % mixed, 1)
    if unlike:
        stop("FILES: NOTHING PLACED: the storage folder is not as the backup wrote it (%s). Unpack the backup again, into a folder of its own." % "; ".join(unlike), 1)
    if total == 0 and loose and not any(backed.get(b) for b in buckets):
        stop("FILES: NOTHING PLACED: the backup's data file has no record of any file, and the folder holds %d (is this the folder of one backup?)" % loose, 1)
    if total == 0 and deleted and not waiting:
        stop("FILES: NOTHING PLACED: the copy's database has none of the %d file records this backup has files for (was this backup's data file restored into that database?)" % deleted, 1)
    if total == 0 and missing and not waiting:
        stop("FILES: NOTHING PLACED: none of the %d records has a file here (is this the backup's storage folder?)" % missing, 1)

    stuck, refused, final = {}, {}, live
    # Each planned file's row as it is now: its id and its version.
    first = dict((bucket, dict((name, (live[bucket][name].id, live[bucket][name].version)) for name in plan[bucket])) for bucket in buckets)
    if groups:
        listed = subprocess.run(["supabase", "--experimental", "storage", "ls", "ss:///"] + where, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        if listed.returncode != 0:
            stop("FILES: the Supabase CLI could not list the buckets of that project (%s). Nothing was uploaded." % reason_in(listed.stdout)[0])
        for stale in glob.glob(os.path.join(glob.escape(work), ".restore-files-*")):
            shutil.rmtree(stale, ignore_errors=True)
        started = ask(url, "select now()")[0][0]

        def look(bucket=None):
            return looked(url, started, bucket)[0]

        # One folder a group and a try, the bucket's own layout inside it, made of links to the
        # backup's files (copies where the disk has no links).
        tree = tempfile.mkdtemp(prefix=".restore-files-", dir=work)
        try:
            for number, key in enumerate(sorted(groups)):
                bucket, kind, cache = key
                print("FILES: sending %d files to %s (group %d of %d)" % (len(groups[key]), shown(bucket), number + 1, len(groups)), file=sys.stderr, flush=True)
                no, left, why = send(os.path.join(tree, str(number)), root, bucket, groups[key], kind, cache, where, jobs, first[bucket], look)
                refused.setdefault(bucket, {}).update(no)
                if left:
                    stuck.setdefault(bucket, []).append("%d: %s" % (len(left), why))
            final = look()
        finally:
            shutil.rmtree(tree, ignore_errors=True)

    late, turned, different, others, bare, total, renamed, back, sets = 0, 0, 0, 0, [], 0, 0, {}, set()
    for bucket in buckets:
        sent, now, ident, known, no = set(plan[bucket]), final.get(bucket, {}), first[bucket], backed.get(bucket, {}), refused.get(bucket, {})
        # Of the files the plan meant to send: those whose row is gone since, and those whose
        # name has another row now. Of the latter, a row made since the run began that has no
        # uploader is the one this run's upload made, where the row had just been deleted.
        lost = set(n for n in sent if n not in now)
        other = set(n for n in sent if n in now and now[n].id != ident[n][0])
        again = set(n for n in other if now[n].made and not now[n].record[3])
        still = set(n for n in kept[bucket] if n in now and now[n].id == kept[bucket][n])
        want = sent - lost - other
        got = set(n for n in want if now[n].written and now[n].version != ident[n][1])
        total += len(want)
        sets.update((bucket,) + known[name][:2] for name in want)
        gone[bucket] += len(lost) + len(set(kept[bucket]) - still)
        back.update(((bucket, name), now[name].id) for name in again | still)
        if want:
            line = "FILES %s: %d of %d placed" % (shown(bucket), len(got), len(want))
        else:
            line = "FILES %s: none to place" % shown(bucket)
            if known and no_file[bucket] == len(known):
                bare.append("%s has no file for any of its %d records" % (shown(bucket), len(known)))
        absent = want - got
        if absent:
            notes = []
            if absent & set(no):
                turned += len(absent & set(no))
                whys = [no[name] for name in absent & set(no)]
                notes.append("the project refused %s" % "; ".join("%d: %s" % (whys.count(why), why) for why in sorted(set(whys))))
            if absent - set(no):
                late += len(absent - set(no))
                notes.append("did not arrive: %s" % "; ".join(stuck.get(bucket, ["%d" % len(absent - set(no))])))
            line += " (NOT ALL: %s)" % "; ".join(notes)
        strangers = set(n for n in now if now[n].written and n not in sent) | (other - again)
        if strangers:
            others += len(strangers)
            line += "; %d other objects were written meanwhile" % len(strangers)
        # (The CLI sets the type of a file whose recorded type holds text/plain: not compared.)
        loose = set(n for n in got if "text/plain" in known[n][0])
        changed = [sum(1 for name in got if now[name].record[i] != known[name][i] and not (i == 0 and name in loose)) for i in (0, 1, 2, 3)]
        if any(changed):
            different += sum(1 for name in got if any(now[name].record[i] != known[name][i] and not (i == 0 and name in loose) for i in (0, 1, 2, 3)))
            line += "; not as the backup's record says: %s" % ", ".join("the %s of %d" % (KINDS[i], changed[i]) for i in (0, 1, 2, 3) if changed[i])
        retyped = sum(1 for name in loose if now[name].record[0] != known[name][0])
        if retyped:
            renamed += retyped
            line += "; the type of %d is the one the CLI gives their names (their recorded type holds text/plain)" % retyped
        if no_file[bucket]:
            line += "; %d records have no file in the backup" % no_file[bucket]
        if no_record[bucket]:
            line += "; %d files have no record and were left out" % no_record[bucket]
        if gone[bucket]:
            line += "; %d records are no longer in the copy and their files were left out" % gone[bucket]
        if again:
            line += "; %d were stored again although their record was deleted in the copy while this ran" % len(again)
        if still:
            line += "; %d that were stored again before this run are still in the bucket" % len(still)
        if beyond[bucket]:
            line += "; %d records of the copy are not in the backup's data file" % beyond[bucket]
        if odd[bucket]:
            line += "; %d files have a name or a setting the upload cannot carry and were left out" % odd[bucket]
        print(line)
    problems = []
    # The list of such files: this run's buckets as they are now, another bucket's lines as they were.
    keep = dict((key, row) for key, row in earlier.items() if key[0] not in buckets)
    keep.update(back)
    list_again(os.path.join(work, AGAIN), keep)
    if back:
        problems.append("%d files are in their bucket although their record was deleted in the copy: an upload without an uploader stored them again since, under a record of its own. An upload of this script does that when it comes right after the deletion, in this run or an earlier one: then remove them from the bucket and run this again. A file that somebody put back by hand since the restore is right as it is, and is named here all the same. (%s, in the folder this script works in, lists them)" % (len(back), AGAIN))
    if turned:
        problems.append("%d files were refused by the project (the lines above say why; running again does not change that)" % turned)
    if late:
        problems.append("%d files did not arrive (run the same command again: an upload replaces what is there)" % late)
    if different:
        problems.append("%d of %d files are not as the backup's record says (the lines above say in what)" % (different, total))
    if sum(odd.values()):
        problems.append("%d files have a name or a setting the upload cannot carry and were left out" % sum(odd.values()))
    if others:
        problems.append("%d objects were written that this run did not send (is something else writing to the copy?)" % others)
    if unlisted:
        problems.append("%s (their files are in no backup)" % "; ".join(unlisted))
    if bare and wrote is None:
        problems.append("%s (was the backup unpacked completely?)" % "; ".join(bare))
    if problems:
        print("FILES: NOT DONE: %s" % "; ".join(problems))
        return 1
    deleted, newer = sum(gone.values()), sum(beyond.values())
    print(
        "FILES: ALL PLACED (%d files in %d groups of one type and cache setting, each as the backup's data file records it)%s%s%s%s"
        % (
            total,
            len(sets),
            ", and %d records have no file in the backup" % missing if missing else "",
            ", and %d records are no longer in the copy and their files were left out" % deleted if deleted else "",
            ", and %d records of the copy are not in the backup's data file" % newer if newer else "",
            ", and the type of %d is the one the CLI gives their names" % renamed if renamed else "",
        )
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
