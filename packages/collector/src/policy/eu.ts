// EU source rules (EU findings Dec 17 2026; data/eu-policy.json). Automatic discovery in the EU,
// the EEA and the UK stays off (meta.eu_discovery and euGate in discovery.json); these rules
// make it safe to switch on later, and they already hold for every source in such a region
// (member suggestions today), whatever those switches say:
//
//   1. First-party sources only: a lane 2 or 3 source is read only when its events are the site
//      owner's own. Known aggregators (ticket resellers, event portals, tourism boards,
//      newspapers) are refused by host before any request and by schema.org page type, and a
//      source whose items do not share one venue or one organizer (at least 80%) is dropped
//      whole (firstPartyVerdict). When unsure, reject.
//   2. Text and data mining reservations (policy/tdm.ts, through the fetcher's `tdm` option).
//   3. A 160-character excerpt (US 280), still within nosnippet and max-snippet (normalize.ts
//      EU_EXCERPT_MAX).
//   4. No images: cover_url is never set for an EU source, licensed or not, so no third-party
//      image is ever hotlinked to EU users.
//   5. Private people: a host that is not the site's own name is dropped (normalize.ts); in every
//      region a schema.org Person organizer is dropped and emails and phone numbers are scrubbed.
//
// Organizer-connected feeds (seed id org-..., migration 62) are the organizer's own calendar,
// connected by them: rules 3 to 5 hold, 1 and 2 do not. API lanes (Ticketmaster, SeatGeek, open
// data portals) run under their own licences: rules 3 to 5 hold.

import { readFileSync } from "node:fs";
import { hostInEu, regionInEu } from "../discovery/eu.ts";
import type { ImportItem, Region, Seed } from "../types.ts";
import { siteOf } from "../util/url.ts";

export interface EuPolicyData {
  /** Where the rules hold: the EU, the EEA and the UK (not the gate's list, see the file). */
  countries: string[];
  firstPartyShare: number;
  aggregators: {
    domains: { domain: string; reason?: string }[];
    anyTld: { name: string; reason?: string }[];
    siteWords: { word: string; reason?: string }[];
    sitePrefixes: { prefix: string; reason?: string }[];
    tlds: { tld: string; reason?: string }[];
    pageTypes: string[];
  };
}

export const EU_POLICY_PATH = new URL("../../data/eu-policy.json", import.meta.url);

export function parseEuPolicy(text: string): EuPolicyData {
  const d = JSON.parse(text) as EuPolicyData;
  const fail = (m: string): never => {
    throw new Error(`eu-policy.json: ${m}`);
  };
  if (
    !Array.isArray(d.countries) ||
    d.countries.length === 0 ||
    d.countries.some((c) => typeof c !== "string" || !/^[A-Z]{2}$/.test(c))
  )
    fail("countries must be a list of two-letter country codes");
  if (typeof d.firstPartyShare !== "number" || d.firstPartyShare < 0.5 || d.firstPartyShare > 1)
    fail("firstPartyShare must be 0.5..1");
  const a = d.aggregators;
  if (!a || typeof a !== "object") fail("aggregators missing");
  for (const k of ["domains", "anyTld", "siteWords", "sitePrefixes", "tlds", "pageTypes"] as const)
    if (!Array.isArray(a[k])) fail(`aggregators.${k} must be a list`);
  return d;
}

let cached: EuPolicyData | null = null;

/** The policy, read once. */
export function euPolicy(): EuPolicyData {
  cached ??= parseEuPolicy(readFileSync(EU_POLICY_PATH, "utf8"));
  return cached;
}

function hostOfUrl(url: string): string {
  try {
    return new URL(url).hostname.toLowerCase();
  } catch {
    return "";
  }
}

/** Whether the EU rules hold for a source: its region reaches the EU, EEA or UK, or its host. */
export function euRulesFor(region: Region, url?: string | null): boolean {
  const { countries } = euPolicy();
  if (regionInEu(region, countries)) return true;
  const host = url ? hostOfUrl(url) : "";
  return host !== "" && hostInEu(host, countries);
}

/** An organizer-connected feed (migration 62): the organizer's own calendar, connected by them. */
export function isOrganizerSeed(seed: Pick<Seed, "id">): boolean {
  return /^org-[0-9a-f]{12}(?:$|[^0-9a-f])/.test(seed.id);
}

/** Seeds the first-party and TDM rules (1 and 2) apply to: lanes 2 and 3, not organizer feeds. */
export function firstPartyRulesApply(seed: Seed): boolean {
  return (
    !isOrganizerSeed(seed) &&
    (seed.kind === "page" || seed.kind === "ics" || seed.kind === "rss" || seed.kind === "localist")
  );
}

/** Why a host is a known aggregator (ticket reseller, portal, tourism board, newspaper), or null. */
export function aggregatorHost(host: string, data: EuPolicyData = euPolicy()): string | null {
  const h = host
    .toLowerCase()
    .replace(/\.$/, "")
    .replace(/^www\./, "");
  if (!h) return null;
  const a = data.aggregators;
  for (const d of a.domains) {
    const dom = d.domain.toLowerCase();
    if (h === dom || h.endsWith(`.${dom}`)) return d.reason ?? "aggregator";
  }
  const site = siteOf(h);
  const label = site.split(".")[0] ?? "";
  for (const t of a.anyTld) if (label === t.name) return t.reason ?? "aggregator";
  for (const w of a.siteWords) if (label.includes(w.word)) return w.reason ?? "aggregator";
  for (const p of a.sitePrefixes)
    if (label.startsWith(p.prefix) && label.length > p.prefix.length + 2)
      return p.reason ?? "aggregator";
  const tld = h.split(".").pop() ?? "";
  for (const t of a.tlds) if (tld === t.tld) return t.reason ?? "aggregator";
  return null;
}

/** The schema.org type among a page's types that marks a news or tourism portal, or null. */
export function aggregatorPageType(
  types: string[],
  data: EuPolicyData = euPolicy(),
): string | null {
  const bad = new Set(data.aggregators.pageTypes);
  return types.find((t) => bad.has(t.replace(/^https?:\/\/schema\.org\//, ""))) ?? null;
}

/** Lower-case letters and digits only (any script), for name comparisons. */
export function normName(s: string): string {
  return s
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/ß/g, "ss")
    .replace(/[^\p{L}\p{N}]+/gu, "");
}

/** What a source calls itself: its host's site label and the seed's name. */
export interface SiteIdentity {
  host: string;
  name?: string | null;
}

/** The site's own names, normalized, at least 4 characters each. */
function ownNames(site: SiteIdentity): string[] {
  const label = siteOf(site.host.toLowerCase().replace(/^www\./, "")).split(".")[0] ?? "";
  const out = [normName(label), normName(site.name ?? "")];
  // "Stadtbibliothek Leipzig (Hauptstelle)" also goes by its first part.
  const first = (site.name ?? "").split(/[,(|–—:]/)[0] ?? "";
  out.push(normName(first));
  return [...new Set(out.filter((n) => n.length >= 4))];
}

/** Whether a name (a venue or an organizer) is the site's own. */
export function isOwnName(text: string, site: SiteIdentity): boolean {
  const t = normName(text);
  if (t.length < 4) return false;
  return ownNames(site).some((n) => t.includes(n) || n.includes(t));
}

/** The first part of a place line ("Moritzbastei, Kurt-Masur-Platz 1" is "moritzbastei"). */
function venueKey(location: string): string {
  return normName(location.split(/[,;|(\n]|\s[–—-]\s/)[0] ?? "");
}

/**
 * The largest share of items that fall under one key, where the site itself is one key (items
 * with no value or the site's own name) and keys that contain each other count together
 * ("moritzbastei" and "moritzbasteifuchsbau").
 */
function topShare(
  values: (string | null)[],
  site: SiteIdentity,
  key: (v: string) => string,
  missingIsSelf: boolean,
): number {
  if (values.length === 0) return 1;
  const keys = values.map((v, i) => {
    const s = (v ?? "").trim();
    const missing = s === "" || key(s).length === 0;
    if (missing) return missingIsSelf ? "@self" : `@none${i}`;
    if (/^online$/i.test(s) || isOwnName(s, site)) return "@self";
    return key(s);
  });
  const distinct = [...new Set(keys)];
  let best = 0;
  for (const k of distinct) {
    let n = 0;
    if (k.startsWith("@none")) continue;
    for (const x of keys) {
      if (x === k) n++;
      else if (
        !k.startsWith("@") &&
        !x.startsWith("@") &&
        Math.min(k.length, x.length) >= 4 &&
        (x.includes(k) || k.includes(x))
      )
        n++;
    }
    best = Math.max(best, n);
  }
  return best / keys.length;
}

export interface FirstPartyVerdict {
  firstParty: boolean;
  items: number;
  venueShare: number;
  organizerShare: number;
}

/**
 * Condition 1's test: the source is first party when at least firstPartyShare (0.8) of its items
 * share one venue or one organizer. A venue or organizer with the site's own name, or "Online",
 * counts as the site itself. An item with no venue counts as at the site's own venue (a venue's
 * calendar seldom repeats its address); an item with no organizer counts toward no organizer, so
 * a portal without organizer data is judged by its venues alone. Organizers are the source's own
 * words before rule 5 drops any (pass the raw host). With no items there is nothing to judge.
 */
export function firstPartyVerdict(
  items: Pick<ImportItem, "location" | "host_org">[],
  site: SiteIdentity,
  share: number = euPolicy().firstPartyShare,
): FirstPartyVerdict {
  const venueShare = topShare(
    items.map((i) => i.location),
    site,
    venueKey,
    true,
  );
  const organizerShare = topShare(
    items.map((i) => i.host_org),
    site,
    normName,
    false,
  );
  return {
    firstParty: items.length === 0 || venueShare >= share || organizerShare >= share,
    items: items.length,
    venueShare,
    organizerShare,
  };
}
