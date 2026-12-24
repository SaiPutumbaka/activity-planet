#!/usr/bin/env python3
"""Is the schema of a restored copy the schema of its source?

usage: schema-same.py <schema.sql of the source> <schema.sql of the copy>

Both files are `supabase db dump` of this repository's own schemas. They are compared as two
bags of lines, since a repaired list of privileges can come out in another order. Three things
are not compared:

- Blank lines and comment lines. The comments are pg_dump's headers and the platform's own
  statements, which the CLI comments out (event triggers, the realtime publications, another
  role's default privileges): the local stack has its own. A comment line inside a function
  body is not compared here either; restore-check.sh compares the bodies themselves.
- The brackets around an AND inside an AND, or an OR inside an OR. PostgreSQL stores
  "x BETWEEN a AND b AND y" as ((x >= a) AND (x <= b)) AND y, writes it so, and reads that back
  as one AND of three. After a reload the same constraint is written with one pair of brackets
  fewer (seen on Dec 24, 2026, in the fourth rehearsal: two CHECK constraints). So two lines
  count as one when they are the same once every AND that is a whole operand of an AND is
  written without its own brackets (and the same for OR): the same in meaning, since AND and
  OR do not depend on how their operands are grouped. No other brackets are passed over. The
  number of such lines is printed.

Prints the verdict on the first line, then up to 20 differing lines ("<" the source, ">" the
copy). When both files have pg_dump's headers, a last line names the objects only one side has
a header for: the platform's own, since a difference in one of ours is a differing line above.
Exit status: 0 the same, 1 different, 2 not compared.
"""
import collections
import re
import sys

HEAD = re.compile(r"^-- Name: (.*); Type: ([A-Z ]+); Schema: (.*); Owner: .*$")


def read(path):
    lines = collections.Counter()
    heads = collections.Counter()
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line.strip():
                continue
            if line.startswith("--"):
                m = HEAD.match(line)
                if m:
                    heads["%s %s" % (m.group(2).strip(), m.group(1))] += 1
                continue
            lines[line] += 1
    return lines, heads


TOKEN = re.compile(r"""'(?:[^']|'')*'|"(?:[^"]|"")*"|\(|\)|\s+|[^\s()'"]+""")


def _op(items):
    """AND or OR when that is the only one of the two at the top level of a group."""
    ops = {i for i in items if isinstance(i, str) and i in ("AND", "OR")}
    return ops.pop() if len(ops) == 1 else None


def _flat(items):
    items = [_flat(i) if isinstance(i, list) else i for i in items]
    op = _op(items)
    if op is None:
        return items
    out = []
    for n, item in enumerate(items):
        if isinstance(item, list) and _op(item) == op:
            before = [i for i in items[:n] if isinstance(i, list) or i.strip()]
            after = [i for i in items[n + 1 :] if isinstance(i, list) or i.strip()]
            if (not before or before[-1] == op) and (not after or after[0] == op):
                out.extend(item)
                continue
        out.append(item)
    return out


def _text(items):
    return "".join("(" + _text(i) + ")" if isinstance(i, list) else i for i in items)


def flat(line):
    """The line with nested ANDs in an AND (and ORs in an OR) written as one; None when the
    line cannot be read that way (brackets that do not close on it, or a BETWEEN, whose AND is
    not the operator)."""
    stack = [[]]
    for token in TOKEN.findall(line):
        if token == "(":
            stack.append([])
        elif token == ")":
            if len(stack) == 1:
                return None
            group = stack.pop()
            stack[-1].append(group)
        elif token == "BETWEEN":
            return None
        else:
            stack[-1].append(token)
    if len(stack) != 1:
        return None
    return _text(_flat(stack[0]))


def main():
    if len(sys.argv) != 3:
        print("SCHEMA not compared: two files are needed")
        return 2
    try:
        src, src_heads = read(sys.argv[1])
        dst, dst_heads = read(sys.argv[2])
    except OSError as e:
        print("SCHEMA not compared: %s" % e.strerror)
        return 2
    if not src or not dst:
        print("SCHEMA not compared: a file holds no statement")
        return 2
    only_src = src - dst
    only_dst = dst - src

    # Lines that differ only in the brackets of an AND inside an AND, or an OR inside an OR.
    forms = {}
    for line in list(only_src) + list(only_dst):
        if line not in forms and (" AND " in line or " OR " in line):
            forms[line] = flat(line)

    def keys(counter):
        k = collections.Counter()
        for line, n in counter.items():
            if forms.get(line) is not None:
                k[forms[line]] += n
        return k

    pairs = keys(only_src) & keys(only_dst)
    brackets = sum(pairs.values())
    for counter in (only_src, only_dst):
        left = collections.Counter(pairs)
        for line in sorted(counter):
            if forms.get(line) is not None:
                take = min(counter[line], left[forms[line]])
                if take:
                    counter[line] -= take
                    left[forms[line]] -= take
    only_src = +only_src
    only_dst = +only_dst

    differing = sum(only_src.values()) + sum(only_dst.values())
    if differing == 0:
        note = ""
        if brackets:
            note = "; %d of them come back with other brackets, the same in meaning" % brackets
        print("SCHEMA SAME (%d lines%s)" % (sum(src.values()), note))
    else:
        print("SCHEMA DIFFERENT: %d lines (< the source, > the copy)" % differing)
        shown = [("< " + line) for line in sorted(only_src.elements())] + [("> " + line) for line in sorted(only_dst.elements())]
        for line in shown[:20]:
            print(line[:220])

    if src_heads and dst_heads:
        more = dst_heads - src_heads
        less = src_heads - dst_heads
        parts = []
        for label, counter in (("only in the copy", more), ("only in the source", less)):
            if counter:
                names = sorted(counter.elements())
                text = ", ".join(n[:80] for n in names[:8])
                if len(names) > 8:
                    text += ", and %d more" % (len(names) - 8)
                parts.append("%s: %s" % (label, text))
        if parts:
            print("not compared (headers of the platform's own objects): " + "; ".join(parts))
    return 0 if differing == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
