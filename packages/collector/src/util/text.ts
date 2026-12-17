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
// 404-555-0123, a 0-prefixed area code with at least 7 digits in all), never with a colon.

const CONTACT_LABEL =
  "(?:(?:e-?mail|mail|email-adresse|kontakt|contact|tel(?:efon|ephone)?|phone|fon|mobil(?:e|telefon)?|handy|fax|whats-?app|call|ruf(?:\\s+an)?)\\.?\\s*:?\\s*)?";
const EMAIL = new RegExp(
  `${CONTACT_LABEL}(?:mailto:)?[A-Z0-9._%+-]+@[A-Z0-9-]+(?:\\.[A-Z0-9-]+)*\\.[A-Z]{2,24}\\b`,
  "gi",
);
const EMAIL_SPELLED = new RegExp(
  `${CONTACT_LABEL}[A-Z0-9._%+-]+\\s*(?:\\[at\\]|\\(at\\)|\\{at\\}|\\[ät\\]|\\(ät\\)|\\s\\[?@\\]?\\s)\\s*[A-Z0-9-]+(?:\\s*(?:\\[dot\\]|\\(dot\\)|\\{dot\\}|\\[punkt\\]|\\(punkt\\)|\\.)\\s*[A-Z0-9-]+)+`,
  "gi",
);
const PHONE_LABELLED =
  /(?:tel(?:efon|ephone)?|phone|fon|mobil(?:e|telefon)?|handy|fax|whats-?app|call|ruf(?:\s+an)?|hotline)\.?\s*:?\s*(?:\+|00)?[\d(][\d\s()./-]{4,}\d/gi;
const PHONE_INTL = /(?:\+|\b00)\d{1,3}[\s./-]?(?:\(0?\d{1,5}\)[\s./-]?)?\d[\d\s./-]{4,}\d/g;
const PHONE_US = /(?:\(\d{3}\)\s?|\b\d{3}[.-])\d{3}[.-]\d{4}\b/g;
const PHONE_NATIONAL = /\b0\d{2,5}(?:\s?\/\s?|[\s-])\d{3,}(?:[\s-]\d{1,6})*\b/g;

const digits = (s: string) => s.replace(/\D/g, "").length;

/** Text with email addresses and phone numbers (and their labels) removed. */
export function scrubContacts(text: string): string {
  if (!text) return text;
  const phone = (min: number) => (m: string) => {
    const n = digits(m);
    return n >= min && n <= 16 ? " " : m;
  };
  const out = text
    .replace(EMAIL, " ")
    .replace(EMAIL_SPELLED, " ")
    .replace(PHONE_LABELLED, phone(6))
    .replace(PHONE_INTL, phone(8))
    .replace(PHONE_US, phone(10))
    .replace(PHONE_NATIONAL, phone(7));
  if (out === text) return text;
  return out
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
}
