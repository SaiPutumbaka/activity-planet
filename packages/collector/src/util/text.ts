// Text helpers shared by every lane. Same rules as supabase/functions/import-feed/adapters.ts
// (entities decode, tags go, whitespace collapses) so items look alike whatever the source.

const NAMED_ENTITIES: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
  rsquo: "’",
  lsquo: "‘",
  rdquo: "”",
  ldquo: "“",
  ndash: "–",
  mdash: "—",
  hellip: "…",
  middot: "·",
  bull: "•",
  eacute: "é",
  copy: "©",
  reg: "®",
  trade: "™",
};

export function decodeEntities(text: string): string {
  return text.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (match, code: string) => {
    if (code[0] === "#") {
      const n =
        code[1] === "x" || code[1] === "X"
          ? parseInt(code.slice(2), 16)
          : parseInt(code.slice(1), 10);
      return Number.isFinite(n) && n > 0 && n <= 0x10ffff ? String.fromCodePoint(n) : match;
    }
    return NAMED_ENTITIES[code.toLowerCase()] ?? match;
  });
}

/**
 * Drops <script> and <style> elements in one forward pass. An element with no closing tag runs
 * to the end of the text, as a browser reads it. Linear in the input, whatever it holds.
 */
function dropScriptsAndStyles(html: string): string {
  const open = /<(script|style)\b/gi;
  let out = "";
  let pos = 0;
  for (;;) {
    open.lastIndex = pos;
    const m = open.exec(html);
    if (!m) break;
    out += html.slice(pos, m.index) + " ";
    const close = new RegExp(`</${m[1]}\\s*>`, "gi");
    close.lastIndex = m.index + m[0].length;
    const c = close.exec(html);
    if (!c) return out;
    pos = c.index + c[0].length;
  }
  return out + html.slice(pos);
}

/** Tags go; [^<>] keeps the scan linear even when a "<" never closes. */
function stripTags(text: string): string {
  return text
    .replace(/<br\s*\/?>/gi, "\n")
    .replace(/<\/(p|div|li|h[1-6]|tr)\s*>/gi, "\n")
    .replace(/<[^<>]*>/g, " ");
}

/**
 * HTML to plain text: block ends become line breaks, tags go, entities decode, spaces collapse.
 * Decoding can reveal markup that was escaped ("&lt;img onerror=...&gt;"), so decode and strip
 * repeat until the text stops changing, and no "<" or ">" survives.
 */
export function htmlToText(html: string): string {
  let text = stripTags(dropScriptsAndStyles(html.replace(/\r\n?/g, "\n")));
  for (let i = 0; i < 4; i++) {
    const next = stripTags(decodeEntities(text));
    if (next === text) break;
    text = next;
  }
  return noAngles(text)
    .replace(/[ \t\u00a0]+/g, " ")
    .replace(/ *\n */g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

/** "<" and ">" as look-alike angle quotes, so no item text can carry markup. */
function noAngles(text: string): string {
  return text.replace(/</g, "\u2039").replace(/>/g, "\u203a");
}

/** Decoded text; escaped HTML inside is decoded first, then stripped. No markup survives. */
export function plain(value: string | null | undefined): string {
  if (!value) return "";
  const decoded = decodeEntities(value);
  return /<[a-z!/][^<>]*>/i.test(decoded)
    ? htmlToText(decoded)
    : noAngles(decoded).replace(/\s+/g, " ").trim();
}

/** One line: every run of whitespace becomes a single space. */
export function oneLine(value: string): string {
  return value.replace(/\s+/g, " ").trim();
}

/**
 * A verbatim prefix of at most max characters, cut at a word boundary where one is close,
 * ending with an ellipsis when cut.
 */
export function excerpt(text: string, max: number): string {
  if (max <= 0) return "";
  const clean = text.trim();
  if (clean.length <= max) return clean;
  const cut = clean.slice(0, max - 1);
  const space = cut.lastIndexOf(" ");
  return `${(space > max * 0.6 ? cut.slice(0, space) : cut).trimEnd()}…`;
}

/** import_clip(): at most max characters, the last one an ellipsis when cut. */
export function clip(text: string, max: number): string {
  return text.length <= max ? text : `${text.slice(0, max - 1).trimEnd()}…`;
}

export function str(value: unknown): string | null {
  if (typeof value === "string") {
    const t = value.trim();
    return t === "" ? null : t;
  }
  if (typeof value === "number" && Number.isFinite(value)) return String(value);
  return null;
}

export function num(value: unknown): number | null {
  if (typeof value === "number" && Number.isFinite(value)) return value;
  if (typeof value === "string" && value.trim() !== "") {
    const n = Number(value);
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

/** A value at a dotted path ("venue.location.lat") in a JSON object. */
export function pick(obj: unknown, path: string): unknown {
  let cur: unknown = obj;
  for (const part of path.split(".")) {
    if (!cur || typeof cur !== "object") return undefined;
    cur = (cur as Record<string, unknown>)[part];
  }
  return cur;
}

// Contact details in event text (condition 5 of the EU findings, applied in every region): an
// excerpt keeps what the event is, never how to reach a person. Email addresses (also the
// "name [at] example [dot] de" spellings common on German sites) and phone numbers go, with the
// label in front of them ("Tel.:", "E-Mail:"). Dates, times, prices and years stay: a number is
// taken for a phone only with a leading + or (, a phone label, or a national layout (US
// 404-555-0123, a 0-prefixed area code with at least 7 digits in all), never with a colon. A label
// is a word of its own (not the end of "saxophone"), and a date, a season ("2026/27") or a time
// range ("0900-1700") after or without one is none. "Jazz @ Eddies. Doors at 8" names a place: an
// @ with spaces around it is an address only before a whole domain ("info @ example.de").
// Line breaks are spaces by now, so a date, a time or a price may follow a number directly
// ("030 1234567 19:30"): those are set aside first and put back as they were.
//
// Only the first SCRUB_MAX characters are read and given back: the callers cut to 280 at most, and
// one feed with a picture written into its text must not hold up the run. For the same reason a
// name in front of an @ is only looked for where a word starts, at most 64 characters long.

export const SCRUB_MAX = 2000;

const WORD_START = "(?<![\\p{L}\\p{N}])";
const LOCAL_PART = "(?<![A-Z0-9._%+-])[A-Z0-9._%+-]{1,64}";
const CONTACT_LABEL = `(?:${WORD_START}(?:e-?mail|mail|email-adresse|kontakt|contact|tel(?:efon|ephone)?|phone|fon|mobil(?:e|telefon)?|handy|fax|whats-?app|call|ruf(?:\\s+an)?)\\.?\\s*:?\\s*)?`;
const EMAIL = new RegExp(
  `${CONTACT_LABEL}(?:mailto:)?${LOCAL_PART}@[A-Z0-9-]+(?:\\.[A-Z0-9-]+)*\\.[A-Z]{2,24}\\b`,
  "giu",
);
/** The at sign spelled out or in brackets; the dots may be spelled or have spaces around them. */
const EMAIL_SPELLED = new RegExp(
  `${CONTACT_LABEL}${LOCAL_PART}\\s*(?:\\[at\\]|\\(at\\)|\\{at\\}|\\[ät\\]|\\(ät\\)|\\[@\\]|\\(@\\))\\s*[A-Z0-9-]+(?:\\s*(?:\\[dot\\]|\\(dot\\)|\\{dot\\}|\\[punkt\\]|\\(punkt\\)|\\.)\\s*[A-Z0-9-]+)*?\\s*(?:\\[dot\\]|\\(dot\\)|\\{dot\\}|\\[punkt\\]|\\(punkt\\)|\\.)\\s*[A-Z]{2,24}\\b`,
  "giu",
);
/** A bare @ with a space on either side: only before a domain written as one, its end in small letters. */
const EMAIL_SPACED =
  /(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]{1,64}(?:\s+@\s*|\s*@\s+)(?:[A-Za-z0-9-]+\.)+(?:[a-z]{2}|com|org|net|edu|gov|info|biz|events|club|app|berlin|hamburg|koeln|cologne|bayern|nrw|saarland|wien|tirol|london|paris|museum|art|online|email)\b/g;
const PHONE_LABELLED = new RegExp(
  `(${WORD_START}(?:tel(?:efon|ephone)?|phone|fon|mobil(?:e|telefon)?|handy|fax|whats-?app|call|ruf(?:\\s+an)?|hotline)\\.?\\s*:?\\s*)((?:\\+|00)?[\\d(][\\d\\s()./-]{4,}\\d)`,
  "giu",
);
const PHONE_INTL = /(?:\+|\b00)\d{1,3}[\s./-]?(?:\(0?\d{1,5}\)[\s./-]?)?\d[\d\s./-]{4,}\d/g;
const PHONE_US = /(?:\(\d{3}\)\s?|\b\d{3}[.-])\d{3}[.-]\d{4}\b/g;
const PHONE_NATIONAL = /\b0\d{2,5}(?:\s?\/\s?|[\s-])\d{3,}(?:[\s-]\d{1,6})*\b/g;
/** Five pairs, as in France: 01 23 45 67 89. */
const PHONE_PAIRS = /\b0[1-9](?:[\s.-]\d{2}){4}\b/g;

const YEAR = "(?:19|20)\\d{2}";
const DAY = "(?:0?[1-9]|[12]\\d|3[01])";
const MONTH = "(?:0?[1-9]|1[0-2])";
const CLOCK = "(?:[01]\\d|2[0-4])[0-5][05]";
/** A year range, a date in either order, or a range of times: never a phone number. */
const DATE_LIKE = new RegExp(
  `^(?:${YEAR}\\s?[/-]\\s?(?:${YEAR}|\\d{2})|${YEAR}\\s${YEAR}|${YEAR}[\\s./-]${MONTH}[\\s./-]${DAY}|${DAY}[\\s./-]${MONTH}[\\s./-]${YEAR}|${MONTH}[\\s./-]${DAY}[\\s./-]${YEAR}|${CLOCK}\\s?-\\s?${CLOCK})$`,
);

const digits = (s: string) => s.replace(/\D/g, "").length;

/** Stands for a date, a time or a price while numbers are looked for (a private-use character). */
const MARK = "\uE000";
const MARKS = /\uE000/g;
const HOUR = "(?:[01]?\\d|2[0-4])(?:[:.][0-5]\\d)?";
const MONTH_NAME =
  "(?:jan|feb|m[aä]r|mrz|apr|ma[iy]|jun|jul|aug|sep|okt|oct|nov|de[cz])(?:\\p{L}{0,7})(?!\\p{L})";
const NOT_PHONE = new RegExp(
  `(?<![\\p{L}\\d+./:-])(?:${[
    `${YEAR}-${MONTH}-${DAY}(?!\\d)`,
    `(?:${DAY}[./]${MONTH}|${MONTH}/${DAY})[./](?:${YEAR}|\\d{2})(?![./-]?\\d)`,
    `${DAY}\\.${MONTH}\\.(?!\\d)`,
    `${YEAR}\\s?[/-]\\s?(?:${YEAR}|\\d{2})(?![./-]?\\d)`,
    `${CLOCK}\\s?-\\s?${CLOCK}(?![./-]?\\d)`,
    `(?:${HOUR}\\s?[-–]\\s?)?${HOUR}\\s?(?:uhr|h|[ap]\\.?m\\.?)(?![\\p{L}\\d])`,
    "(?:[01]?\\d|2[0-4]):[0-5]\\d(?!\\d)",
    `${DAY}\\.?\\s${MONTH_NAME}`,
    "\\d{1,3}(?:[.,]\\d{2})?\\s?(?:[€£$](?!\\d)|(?:eur|euro|usd|gbp)(?!\\p{L}))",
  ].join("|")})`,
  "giu",
);

/**
 * The start of a text (SCRUB_MAX characters, cut at a space where one is close) with email
 * addresses and phone numbers (and their labels) removed.
 */
export function scrubContacts(whole: string): string {
  if (!whole) return whole;
  let text = whole;
  if (text.length > SCRUB_MAX) {
    text = text.slice(0, SCRUB_MAX);
    const space = text.lastIndexOf(" ");
    if (space > SCRUB_MAX * 0.8) text = text.slice(0, space);
  }
  const isPhone = (s: string, min: number) => {
    const n = digits(s);
    return n >= min && n <= 16 && !DATE_LIKE.test(s.trim());
  };
  const phone = (min: number) => (m: string) => (isPhone(m, min) ? " " : m);
  const aside: string[] = [];
  const marked = text
    .replace(MARKS, "")
    .replace(EMAIL, " ")
    .replace(EMAIL_SPELLED, " ")
    .replace(EMAIL_SPACED, " ")
    .replace(NOT_PHONE, (m) => {
      aside.push(m);
      return MARK;
    });
  const back = (s: string) => {
    let i = 0;
    return s.replace(MARKS, () => aside[i++] ?? "");
  };
  const out = marked
    .replace(PHONE_LABELLED, (m: string, _label: string, number: string) =>
      isPhone(number, 6) ? " " : m,
    )
    .replace(PHONE_INTL, phone(8))
    .replace(PHONE_US, phone(10))
    .replace(PHONE_NATIONAL, phone(7))
    .replace(PHONE_PAIRS, phone(10));
  if (back(out) === text) return text;
  const tidy = out
    .replace(/[ \t]+/g, " ")
    .replace(/\s+([,.;:!?)])/g, "$1")
    .replace(/(?:\(\s*\)|\[\s*\])/g, "")
    .replace(/(?:^|\s)(?:or|oder|und|and|,|;|:|\/|-|–)(?=\s*(?:[.;,]|$))/gim, "")
    .replace(/(?:\s*[,;:/–-])+\s*(?=[.!?]|$)/gm, "")
    .replace(/([?!.])[.,;:]+/g, "$1")
    .replace(/ {2,}/g, " ")
    .replace(/ *\n */g, "\n")
    .replace(/^[\s,.;:/–—-]+$/, "")
    .trim();
  return back(tidy);
}
