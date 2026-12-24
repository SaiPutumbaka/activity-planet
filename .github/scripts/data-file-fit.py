#!/usr/bin/env python3
"""Takes out of a data dump the rows of the platform's own tables that cannot be loaded.

usage: data-file-fit.py drop <data.sql> <out.sql> <schema.table,schema.table,...>
       data-file-fit.py have <data.sql> <out.sql> <target.tsv>
       data-file-fit.py sql

drop and have are backup.yml's, and both touch COPY blocks of the auth and storage schemas
only. Every other line, and so every row of this repository's own schemas, passes through
unchanged. The rows of every table are read as rows, to the line that ends their block, so no
text inside a row (a member's message, say) can be taken for the start of a block. A file that
ends inside a block is refused: it is not a whole dump.

drop, when the backup is made: the named tables are ones the project's own role may not write.
A restore runs as that role, and a COPY into such a table stops it even when the block has no
rows (seen on Dec 24, 2026: storage.buckets_vectors and storage.vector_indexes, both empty).
Only the platform could load them, so they are left out of the file.

have, in the restore check only: the check loads the dump into the Supabase CLI's local stack.
The hosted platform is updated all the time and the CLI's images are the ones of its release,
so the hosted schemas can have a table or a column the local ones do not have yet (seen on Dec
23, 2026, at the second table of the file). A new hosted project is never older than the
project a backup came from, so a real restore normally needs none of this. A table the target
does not have (or its role may not write) is left out, and a column it does not have is taken
out of the block: COPY's text format has one row on a line and a tab between fields (a tab inside a
value is written \\t), so fields split exactly. A setval of a sequence that is not there is
left out too. <target.tsv> lists what the database to load into has, one a line:
c<TAB>schema<TAB>table<TAB>column, or s<TAB>schema<TAB>sequence<TAB>.

sql prints the query that makes that list, to be run on the database to load into as the role
that will load (psql -At). It is there for the check, and for a real restore that stops in
data.sql at one of the platform's tables because the platform changed one between the backup
and the restore (docs/ops/backup-restore.md says when and how).

Prints what was left out, "; " between the entries: the platform's table and column names and
row counts, never a value. Prints "none" when nothing was.
"""
import re
import sys

# One value a row, with tabs inside it, so psql -At prints the list as it is read here. Only
# columns that can be loaded count: not generated ones, and only in tables the role may write.
LIST_SQL = (
    "select concat_ws(chr(9), 'c', n.nspname, c.relname, a.attname)"
    " from pg_attribute a join pg_class c on c.oid = a.attrelid join pg_namespace n on n.oid = c.relnamespace"
    " where n.nspname in ('auth', 'storage') and c.relkind in ('r', 'p') and a.attnum > 0 and not a.attisdropped"
    " and a.attgenerated = '' and has_table_privilege(c.oid, 'insert')"
    " union all"
    " select concat_ws(chr(9), 's', n.nspname, c.relname, '')"
    " from pg_class c join pg_namespace n on n.oid = c.relnamespace"
    " where n.nspname in ('auth', 'storage') and c.relkind = 'S'"
)

if sys.argv[1:] == ["sql"]:
    print(LIST_SQL)
    sys.exit(0)
if len(sys.argv) != 5:
    sys.exit(__doc__.split("\n\n")[1])
mode, src, dst, what = sys.argv[1:5]
columns = {}
sequences = set()
dropped = set()
if mode == "drop":
    dropped = {tuple(t.split(".", 1)) for t in what.split(",") if "." in t}
elif mode == "have":
    with open(what, encoding="utf-8") as f:
        for line in f:
            kind, schema, name, column = line.rstrip("\n").split("\t")
            if kind == "c":
                columns.setdefault((schema, name), set()).add(column)
            elif kind == "s":
                sequences.add((schema, name))
    if not columns:
        sys.exit("the list of the target's tables is empty")
else:
    sys.exit("the first argument is drop, have or sql")

COPY = re.compile(rb'^COPY "((?:[^"]|"")+)"\."((?:[^"]|"")+)" \((.*)\) FROM stdin;\n$')
SETVAL = re.compile(rb"""^SELECT pg_catalog\.setval\('"(auth|storage)"\."((?:[^"]|"")+)"', """)
END = b"\\.\n"


def ident(raw):
    return raw.decode("utf-8").replace('""', '"')


def cut_short(schema, table):
    sys.exit("the data file ends inside the rows of %s.%s: it is not a whole dump" % (schema, table))


left_out = []
with open(src, "rb") as f, open(dst, "wb") as out:
    for line in f:
        m = COPY.match(line) if line.startswith(b"COPY ") else None
        if not m:
            s = SETVAL.match(line) if mode == "have" else None
            if s and (ident(s.group(1)), ident(s.group(2))) not in sequences:
                left_out.append("%s.%s (sequence)" % (ident(s.group(1)), ident(s.group(2))))
                continue
            out.write(line)
            continue
        schema, table = ident(m.group(1)), ident(m.group(2))
        names = [c[1:-1].replace('""', '"') for c in re.findall(r'"(?:[^"]|"")+"', m.group(3).decode("utf-8"))]
        if schema not in ("auth", "storage"):
            have = set(names)  # not the platform's: every row as it is
        elif mode == "drop":
            have = None if (schema, table) in dropped else set(names)
        else:
            have = columns.get((schema, table))
        keep = [i for i, c in enumerate(names) if have is not None and c in have]
        ended = False
        if len(keep) == len(names):
            out.write(line)
            for row in f:
                out.write(row)
                if row == END:
                    ended = True
                    break
            if not ended:
                cut_short(schema, table)
            continue
        if keep:
            kept = ", ".join('"%s"' % names[i].replace('"', '""') for i in keep)
            out.write(('COPY "%s"."%s" (%s) FROM stdin;\n' % (schema, table, kept)).encode("utf-8"))
        rows = 0
        for row in f:
            if row == END:
                ended = True
                if keep:
                    out.write(row)
                break
            rows += 1
            if keep:
                fields = row[:-1].split(b"\t")
                if len(fields) != len(names):
                    sys.exit("a row of %s.%s has %d fields for %d columns" % (schema, table, len(fields), len(names)))
                out.write(b"\t".join(fields[i] for i in keep) + b"\n")
        if not ended:
            cut_short(schema, table)
        if have is None:
            left_out.append("%s.%s (table, %d rows)" % (schema, table, rows))
        elif not keep:
            left_out.append("%s.%s (every column, %d rows)" % (schema, table, rows))
        else:
            left_out.append("%s.%s (%s)" % (schema, table, ", ".join("column " + c for c in names if c not in have)))
print("; ".join(left_out) if left_out else "none")
