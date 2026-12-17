// Text and data mining reservations (EU findings, condition 2; DSM Directive 2019/790 Art. 4(3),
// German UrhG section 44b(3)): in the EU a rightholder may reserve TDM "in machine-readable
// form", and the collector reads a source there only when none of these says so:
//
//   - TDMRep (W3C community report, 2024-05-10): the HTTP header `tdm-reservation: 1`, the HTML
//     `<meta name="tdm-reservation" content="1">`, and `/.well-known/tdmrep.json` rules whose
//     location matches the URL with "tdm-reservation": 1,
//   - ai.txt (Spawning's robots.txt-style file at /ai.txt): any Disallow that covers the page,
//     the whole site, or text and calendar files,
//   - robots.txt groups for data-mining and AI crawlers (GPTBot, CCBot, Google-Extended,
//     ClaudeBot and the others below): a Disallow there that covers the URL counts as a
//     reservation of TDM in general, though our own group (or "*") allows us; and
//     `Content-Signal: search=no`,
//   - the "noai" robots directive (meta robots or X-Robots-Tag), for us or for every bot.
//
// The two files are read once per host per run, only for EU sources (fetcher option `tdm`). As
// with robots.txt (RFC 9309), a 4xx means no reservation and a 5xx or a network failure means the
// host is not read until it can be (fail closed). A 200 that is not a TDMRep JSON document (a
// soft 404 serving the homepage) counts as no file. Which forms a court will accept as
// machine-readable is unsettled (OLG Hamburg 5 U 104/24); these are the ones most likely to count.

/** Our product token (robots.ts BOT_TOKEN; not imported, robots.ts imports this file). */
export const TDM_OWN_TOKEN = "activityplanetbot";
const BOT_TOKEN = TDM_OWN_TOKEN;

/**
 * Crawlers that exist to mine text and data or to train AI models. A robots.txt group naming
 * one of them is the site's machine-readable word on TDM, so a Disallow there covers us too.
 */
export const TDM_AGENTS = [
  "gptbot",
  "chatgpt-user",
  "oai-searchbot",
  "ccbot",
  "google-extended",
  "anthropic-ai",
  "claudebot",
  "claude-web",
  "claude-searchbot",
  "applebot-extended",
  "bytespider",
  "perplexitybot",
  "cohere-ai",
  "cohere-training-data-crawler",
  "diffbot",
  "omgili",
  "omgilibot",
  "meta-externalagent",
  "meta-externalfetcher",
  "facebookbot",
  "imagesiftbot",
  "timpibot",
  "youbot",
  "ai2bot",
  "img2dataset",
  "amazonbot",
  "duckassistbot",
  "mistralai-user",
  "tdmbot",
] as const;

function globToRegExp(path: string): RegExp {
  let anchored = false;
  let p = path;
  if (p.endsWith("$")) {
    anchored = true;
    p = p.slice(0, -1);
  }
  const body = p
    .split("*")
    .map((part) => part.replace(/[.+?^${}()|[\]\\]/g, "\\$&"))
    .join(".*");
  return new RegExp(`^${body}${anchored ? "$" : ""}`, "i");
}

function pathOf(url: string): string | null {
  try {
    const u = new URL(url);
    return u.pathname + u.search;
  } catch {
    return null;
  }
}

/** One TDMRep rule: a location pattern and whether it reserves TDM. */
export interface TdmRepRule {
  location: string;
  reserved: boolean;
  re: RegExp;
}

/**
 * /.well-known/tdmrep.json: an array of {location, "tdm-reservation", "tdm-policy"?}. Null when
 * the body is not such a document (a soft 404, HTML), which counts as no file.
 */
export function parseTdmRep(body: string): TdmRepRule[] | null {
  let data: unknown;
  try {
    data = JSON.parse(body.replace(/^\uFEFF/, ""));
  } catch {
    return null;
  }
  if (!Array.isArray(data)) return null;
  const rules: TdmRepRule[] = [];
  for (const e of data) {
    if (!e || typeof e !== "object") continue;
    const o = e as Record<string, unknown>;
    if (typeof o.location !== "string") continue;
    let loc = o.location.trim();
    if (/^https?:\/\//i.test(loc)) loc = pathOf(loc) ?? "/";
    if (!loc.startsWith("/")) loc = `/${loc}`;
    const r = o["tdm-reservation"];
    rules.push({
      location: loc,
      reserved: r === 1 || r === "1" || r === true,
      re: globToRegExp(loc),
    });
  }
  return rules;
}

/** Whether any TDMRep rule matching the URL reserves TDM (any, not first: the stricter reading). */
export function tdmRepReserved(rules: TdmRepRule[], url: string): boolean {
  const p = pathOf(url);
  if (p === null) return true;
  return rules.some((r) => r.reserved && r.re.test(p));
}

const TEXT_FILES = /\.(?:html?|php|aspx?|jsp|txt|ics|ical|xml|rss|atom|json|jsonld)\$?$/i;

/**
 * ai.txt: robots.txt syntax. Every Disallow counts whatever the group (the file speaks to AI
 * and data-mining use as a whole). Reserved for a URL when a Disallow matches its path, is "/" or
 * "*", or names a text, page, feed or calendar file type ("*.html", "*.ics"). Allow lines do not
 * lift a reservation: the stricter reading.
 */
export function parseAiTxt(body: string): (url: string) => boolean {
  const rules: RegExp[] = [];
  let wholeSite = false;
  for (const raw of body.split(/\r\n|\r|\n/)) {
    const line = raw.replace(/#.*$/, "").trim();
    const m = /^disallow\s*:\s*(.*)$/i.exec(line);
    if (!m) continue;
    const v = (m[1] ?? "").trim();
    if (v === "") continue;
    if (v === "/" || v === "*" || v === "/*" || TEXT_FILES.test(v)) wholeSite = true;
    else rules.push(globToRegExp(v.startsWith("/") || v.startsWith("*") ? v : `/${v}`));
  }
  return (url) => {
    if (wholeSite) return true;
    const p = pathOf(url);
    if (p === null) return true;
    return rules.some((re) => re.test(p) || (p.split("?")[0] ?? "").match(re) !== null);
  };
}

/**
 * The TDM part of a robots.txt: the agents of TDM_AGENTS whose own group disallows the URL, and
 * Content-Signal lines that refuse search use. Our own product token never counts here.
 */
export function robotsTdm(body: string): (url: string) => string | null {
  interface G {
    agents: string[];
    rules: { allow: boolean; path: string; re: RegExp }[];
  }
  const groups: G[] = [];
  let current: G | null = null;
  let lastWasAgent = false;
  let searchNo = false;
  for (const raw of body.split(/\r\n|\r|\n/)) {
    const line = raw.replace(/#.*$/, "").trim();
    if (!line) continue;
    const m = /^([A-Za-z-]+)\s*:\s*(.*)$/.exec(line);
    if (!m) continue;
    const key = (m[1] ?? "").toLowerCase();
    const value = (m[2] ?? "").trim();
    if (key === "content-signal") {
      if (/(?:^|[\s,;])search\s*=\s*no\b/i.test(value)) searchNo = true;
      continue;
    }
    if (key === "user-agent") {
      if (!current || !lastWasAgent) {
        current = { agents: [], rules: [] };
        groups.push(current);
      }
      current.agents.push(value.toLowerCase().split("/")[0]!.trim());
      lastWasAgent = true;
      continue;
    }
    lastWasAgent = false;
    if (!current) continue;
    if ((key === "allow" || key === "disallow") && value !== "")
      current.rules.push({ allow: key === "allow", path: value, re: globToRegExp(value) });
  }
  const agents = new Set<string>(TDM_AGENTS);
  const tdmGroups = groups.filter((g) => g.agents.some((a) => agents.has(a) && a !== BOT_TOKEN));
  return (url) => {
    if (searchNo) return "content-signal";
    const p = pathOf(url);
    if (p === null) return "bad_url";
    for (const g of tdmGroups) {
      let best: { allow: boolean; path: string } | null = null;
      for (const r of g.rules) {
        if (!r.re.test(p)) continue;
        if (
          !best ||
          r.path.length > best.path.length ||
          (r.path.length === best.path.length && r.allow && !best.allow)
        )
          best = r;
      }
      if (best && !best.allow) return g.agents.find((a) => agents.has(a)) ?? "tdm-agent";
    }
    return null;
  };
}

/** `noai` in a robots directive list (meta robots or X-Robots-Tag) for us or every bot. */
function hasNoAi(value: string): boolean {
  return value
    .split(",")
    .map((d) => d.trim().toLowerCase())
    .some((d) => d === "noai");
}

/** The TDMRep and noai signals in a response's headers. */
export function tdmHeaderReserved(headers: {
  tdmReservation: string | null;
  xRobotsTag: string | null;
}): boolean {
  if ((headers.tdmReservation ?? "").trim() === "1") return true;
  const x = headers.xRobotsTag;
  if (!x) return false;
  for (const section of x.split(/,(?=\s*[A-Za-z0-9_-]+\s*:)/)) {
    const m = /^\s*([A-Za-z0-9_-]+)\s*:\s*(.*)$/.exec(section);
    if (
      m &&
      !/^(unavailable_after|max-snippet|max-image-preview|max-video-preview)$/i.test(m[1]!)
    ) {
      const agent = m[1]!.toLowerCase();
      if ((agent === BOT_TOKEN || agent === "*") && hasNoAi(m[2] ?? "")) return true;
    } else if (hasNoAi(section)) return true;
  }
  return false;
}

/** The TDMRep and noai signals in a page's meta tags. */
export function tdmMetaReserved(metas: { name: string; content: string }[]): boolean {
  for (const m of metas) {
    const name = m.name.trim().toLowerCase();
    if (name === "tdm-reservation" && m.content.trim() === "1") return true;
    if ((name === "robots" || name === BOT_TOKEN) && hasNoAi(m.content)) return true;
  }
  return false;
}

/** What the collector knows of one host's TDM reservations for the run. */
export interface TdmPolicy {
  /** A file could not be read (5xx, network): nothing is fetched from the host (fail closed). */
  unavailable: boolean;
  reserved(url: string): boolean;
}

export const TDM_NONE: TdmPolicy = { unavailable: false, reserved: () => false };
export const TDM_UNAVAILABLE: TdmPolicy = { unavailable: true, reserved: () => true };
