// robots.txt path patterns (RFC 9309: "*" is any run of characters, a "$" at the end is the end of
// the path), for robots.txt, ai.txt and tdmrep.json. No regular expression on purpose: a pattern
// of many stars makes a backtracking engine try every way to split a path, so one robots.txt with
// ten of them held up a whole run for hours. Here each part between the stars is taken at its
// first place after the part before it, which finds a match whenever there is one, and the time
// grows with the length of the path only.

/** A matcher for one pattern, from the start of the path. */
export function wildcard(pattern: string, ignoreCase = false): (path: string) => boolean {
  const fold = (s: string) => (ignoreCase ? s.toLowerCase() : s);
  const anchored = pattern.endsWith("$");
  const parts = fold(anchored ? pattern.slice(0, -1) : pattern).split("*");
  const first = parts[0] ?? "";
  if (parts.length === 1)
    return anchored ? (path) => fold(path) === first : (path) => fold(path).startsWith(first);
  const last = anchored ? (parts.pop() ?? "") : "";
  const middle = parts.slice(1).filter((p) => p !== "");
  return (path) => {
    const p = fold(path);
    if (!p.startsWith(first)) return false;
    let at = first.length;
    for (const part of middle) {
      const i = p.indexOf(part, at);
      if (i < 0) return false;
      at = i + part.length;
    }
    return p.length - last.length >= at && p.endsWith(last);
  };
}
