// RawEvent -> ImportItem within the events constraints import_upsert_batch() applies
// (supabase/migrations/*importer*.sql): title 3 to 120 after whitespace collapse, description
// at most 2000 (we keep a 280-character excerpt, 160 for EU sources), https link required,
// ends_at always set (start + 2 h, or the end of the day for all-day items) and at most 3 days
// after starts_at, location at most 120, price text at most 40, external id 1 to 200. The
// database checks again; doing it here keeps the dry-run counts honest and the payload small.

import type { ImportItem, RawEvent, Region } from "./types.ts";
import { validPoint } from "./util/geo.ts";
import { isOwnName } from "./policy/eu.ts";
import { clip, excerpt, oneLine, plain, scrubContacts } from "./util/text.ts";
import { resolveTime, resolveZone } from "./util/time.ts";
import { httpsUrl, shortHash } from "./util/url.ts";

export const TITLE_MIN = 3;
export const TITLE_MAX = 120;
export const EXCERPT_MAX = 280;
/** The excerpt for EU sources (EU findings, condition 3: about 160 characters). */
export const EU_EXCERPT_MAX = 160;
export const DESCRIPTION_MAX = 2000;
export const LOCATION_MAX = 120;
export const PRICE_MAX = 40;
export const HOST_MAX = 120;
export const URL_MAX = 2000;
export const COVER_URL_MAX = 500;
export const EXTERNAL_ID_MAX = 200;
export const MAX_SPAN_MS = 3 * 24 * 3600 * 1000;
const DEFAULT_SPAN_MS = 2 * 3600 * 1000;
const ALL_DAY_SPAN_MS = 24 * 3600 * 1000 - 60 * 1000;

export type SkipReason =
  "title_too_short" | "no_start" | "no_https_url" | "longer_than_3_days" | "postponed";

export interface NormalizeContext {
  region: Region;
  attribution: string;
  /** Link used when the event has none of its own (the calendar page it is listed on). */
  fallbackUrl?: string | null;
  imagesLicensed?: boolean;
  /** Prepended to the external id, so ids from different feeds of one source cannot collide. */
  idPrefix?: string;
  hostOrg?: string | null;
  extraCategories?: string[];
  /**
   * The longest excerpt the source allows (nosnippet: 0, max-snippet:N: N); never above
   * EXCERPT_MAX. Unset means EXCERPT_MAX.
   */
  snippetMax?: number;
  /**
   * The EU source rules apply (policy/eu.ts euRulesFor): a 160-character excerpt, no cover image
   * even when licensed (never hotlinked to EU users), and a host the source does not mark as an
   * organization is kept only when it is the site's own name.
   */
  eu?: boolean;
  /** The source's site, for the EU own-name test: its host and the seed's name. */
  site?: { host: string; name?: string | null };
}

/** The host_org to keep (EU findings, condition 5): no private person's name, no contact details. */
export function hostFor(raw: Pick<RawEvent, "host" | "hostKind">, ctx: NormalizeContext): string {
  let own = raw.hostKind === "person" ? "" : oneLine(scrubContacts(plain(raw.host ?? "")));
  // An address or a number alone is not a name.
  if (!/\p{L}{2}/u.test(own)) own = "";
  if (own && ctx.eu && raw.hostKind !== "org" && !(ctx.site && isOwnName(own, ctx.site))) own = "";
  return own || oneLine(plain(ctx.hostOrg ?? ""));
}

export type NormalizeResult = { ok: true; item: ImportItem } | { ok: false; reason: SkipReason };

/**
 * A calendar entry that only says something is not happening ("Club Closed", "NO DANCE: Happy
 * Holidays!", "Holiday Closure: Christmas"). It is sent as cancelled, so the database never lists a
 * new one and takes down one it already lists. Ticket sellers' titles (lane api) are names of shows
 * and are never read this way. "Closed" counts only at the end of the title or before the words a
 * notice goes on with, so "Behind Closed Doors", "Closed Captioned Screening" and "Closing
 * Reception" stay.
 */
const CLOSURE_NOTICE = [
  /\bclosed\b(?=\s*(?:$|[!.,:;()[\]\u2013\u2014-]|(?:in observance|to the public|for|on|due|today|all day|until|through)\b))/i,
  /\bis clos(?:ed|ing early)\b/i,
  /^\W*cancell?ed\b|\(\s*cancell?ed\s*\)/i,
  /\b(?:holiday|office|offices|building|facility|school|campus|library|park|center|centre|museum|city hall)\s+closures?\b/i,
  /(?:^|[:\u2013\u2014-]\s*)no\s+(?:dance|dancing|class|classes|practice|rehearsal|meeting|school|session|group run)\b(?=\s*(?:$|[!.,:;()\u2013\u2014-]|(?:today|tonight|this week|on|for|due)\b))/i,
];

export function closureNotice(title: string): boolean {
  return CLOSURE_NOTICE.some((re) => re.test(title));
}

export function normalize(raw: RawEvent, ctx: NormalizeContext): NormalizeResult {
  if (raw.postponed) return { ok: false, reason: "postponed" };

  const title = oneLine(plain(raw.title));
  if (title.length < TITLE_MIN) return { ok: false, reason: "title_too_short" };

  const zone = resolveZone(raw.timezone) ?? resolveZone(ctx.region.timezone) ?? "UTC";
  const start = resolveTime(raw.start, zone);
  if (!start) return { ok: false, reason: "no_start" };
  const allDay = raw.allDay ?? start.dateOnly;

  let endMs: number | null = null;
  if (raw.end) {
    const end = resolveTime(raw.end, zone);
    if (end) endMs = end.dateOnly ? end.date.getTime() + ALL_DAY_SPAN_MS : end.date.getTime();
  }
  const startMs = start.date.getTime();
  if (endMs === null || endMs <= startMs)
    endMs = startMs + (allDay ? ALL_DAY_SPAN_MS : DEFAULT_SPAN_MS);
  if (endMs - startMs > MAX_SPAN_MS) return { ok: false, reason: "longer_than_3_days" };

  const url = httpsUrl(raw.url) ?? httpsUrl(ctx.fallbackUrl ?? null);
  if (!url || url.length > URL_MAX) return { ok: false, reason: "no_https_url" };

  const startsAt = new Date(startMs).toISOString();
  const baseId = raw.uid?.trim() || `${url}#${startsAt}`;
  let externalId = `${ctx.idPrefix ?? ""}${baseId}`;
  if (externalId.length > EXTERNAL_ID_MAX)
    externalId = `${ctx.idPrefix ?? ""}h:${shortHash(baseId, 40)}`;

  // Images: only from a source that licenses them, and never in the EU (a cover_url is shown by
  // its address, so it would be hotlinked from the source's server; EU findings, condition 4).
  const cover = ctx.imagesLicensed && !ctx.eu ? httpsUrl(raw.imageUrl ?? null) : null;
  const point = validPoint(raw.lat, raw.lng);
  const categories = [
    ...new Set(
      [...(ctx.extraCategories ?? []), ...(raw.categories ?? [])]
        .map((c) => clip(oneLine(c), 60))
        .filter(Boolean),
    ),
  ].slice(0, 10);
  const host = hostFor(raw, ctx);
  const cap = ctx.eu ? EU_EXCERPT_MAX : EXCERPT_MAX;
  const price = raw.priceText ? oneLine(raw.priceText) : "";

  return {
    ok: true,
    item: {
      external_id: externalId,
      title: clip(title, TITLE_MAX),
      description: excerpt(
        scrubContacts(oneLine(plain(raw.description))),
        Math.max(0, Math.min(cap, ctx.snippetMax ?? cap)),
      ),
      starts_at: startsAt,
      ends_at: new Date(endMs).toISOString(),
      all_day: allDay,
      location: clip(oneLine(plain(raw.location)) || (raw.online ? "Online" : ""), LOCATION_MAX),
      lat: point ? raw.lat : null,
      lng: point ? raw.lng : null,
      url,
      cover_url: cover && cover.length <= COVER_URL_MAX ? cover : null,
      is_free: raw.isFree ?? null,
      price_text: price ? clip(price, PRICE_MAX) : null,
      categories,
      host_org: host ? clip(host, HOST_MAX) : null,
      open_to_public: null,
      cancelled: raw.cancelled === true || (raw.lane !== "api" && closureNotice(title)),
      attribution: ctx.attribution,
      lane: raw.lane,
      raw: {
        lane: raw.lane,
        uid: raw.uid,
        source_url: raw.sourceUrl,
        start: raw.start,
        end: raw.end,
        timezone: raw.timezone ?? null,
        zone_used: zone,
        online: raw.online === true,
        attribution: ctx.attribution,
      },
    },
  };
}
