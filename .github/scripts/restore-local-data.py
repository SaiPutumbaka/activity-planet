#!/usr/bin/env python3
"""Restore check only: fits the platform's own tables in a data dump to an older local stack.

usage: restore-local-data.py <data.sql> <out.sql> <local.tsv>

backup.yml's restore check loads a dump of a hosted project into the Supabase CLI's local stack.
The hosted platform is updated all the time, and the CLI's images are the ones of its release,
so the hosted auth and storage schemas can have a table or a column the local ones do not have
yet. The COPY of that table then stops the whole restore (seen on Dec 23, 2026, at the second
table of the file). A new hosted project is never older than the project a backup came from,
so this is the check's problem only, and the backup itself keeps the file as it was dumped.

For COPY blocks of the auth and storage schemas only: a table the local stack does not have is
left out, and a column it does not have is taken out of the block. COPY's text format has one
row on a line and a tab between fields (a tab inside a value is written \\t), so fields split
exactly. A setval of a sequence the local stack does not have is left out too. Every other line,
and so every row of this repository's own schemas, passes through unchanged.

<local.tsv> lists what the local stack has, one a line: c<TAB>schema<TAB>table<TAB>column, or
s<TAB>schema<TAB>sequence<TAB>. Prints what was left out (names of the platform's tables and
columns, and row counts, never a value), or "none".
"""
import re
import sys

src, dst, local = sys.argv[1:4]
columns = {}
sequences = set()
with open(local, encoding="utf-8") as f:
    for line in f:
        kind, schema, name, column = line.rstrip("\n").split("\t")
        if kind == "c":
            columns.setdefault((schema, name), set()).add(column)
        elif kind == "s":
            sequences.add((schema, name))
if not columns:
    sys.exit("the list of the local stack's tables is empty")

COPY = re.compile(rb'^COPY "(auth|storage)"\."((?:[^"]|"")+)" \((.*)\) FROM stdin;\n$')
SETVAL = re.compile(rb"""^SELECT pg_catalog\.setval\('"(auth|storage)"\."((?:[^"]|"")+)"', """)
END = b"\\.\n"


def ident(raw):
    return raw.decode("utf-8").replace('""', '"')


left_out = []
with open(src, "rb") as f, open(dst, "wb") as out:
    for line in f:
        m = COPY.match(line)
        if not m:
            s = SETVAL.match(line)
            if s and (ident(s.group(1)), ident(s.group(2))) not in sequences:
                left_out.append("%s.%s (sequence)" % (ident(s.group(1)), ident(s.group(2))))
                continue
            out.write(line)
            continue
        schema, table = ident(m.group(1)), ident(m.group(2))
        names = [c[1:-1].replace('""', '"') for c in re.findall(r'"(?:[^"]|"")+"', m.group(3).decode("utf-8"))]
        have = columns.get((schema, table))
        keep = [i for i, c in enumerate(names) if have is not None and c in have]
        if len(keep) == len(names):
            out.write(line)
            for row in f:
                out.write(row)
                if row == END:
                    break
            continue
        if keep:
            kept = ", ".join('"%s"' % names[i].replace('"', '""') for i in keep)
            out.write(('COPY "%s"."%s" (%s) FROM stdin;\n' % (schema, table, kept)).encode("utf-8"))
        rows = 0
        for row in f:
            if row == END:
                if keep:
                    out.write(row)
                break
            rows += 1
            if keep:
                fields = row[:-1].split(b"\t")
                if len(fields) != len(names):
                    sys.exit("a row of %s.%s has %d fields for %d columns" % (schema, table, len(fields), len(names)))
                out.write(b"\t".join(fields[i] for i in keep) + b"\n")
        if have is None:
            left_out.append("%s.%s (table, %d rows)" % (schema, table, rows))
        elif not keep:
            left_out.append("%s.%s (every column, %d rows)" % (schema, table, rows))
        else:
            left_out.append("%s.%s (%s)" % (schema, table, ", ".join("column " + c for c in names if c not in have)))
print("; ".join(left_out) if left_out else "none")
