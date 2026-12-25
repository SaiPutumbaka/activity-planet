// One collector run: regions in, one SourceBatch per source out.
//   Lane 1  API adapters per region (only those whose key is set) and open-data seeds.
//   Lane 2  ICS and RSS/Atom seeds, Localist API seeds, plus feeds discovered on seed pages.
//           A page's own calendar-wide feed is preferred: when it yields events, single-event
//           exports and event pages are not crawled (unless the seed sets crawlPages).
//   Lane 3  schema.org Event JSON-LD and microdata on seed pages and on same-site event pages
//           linked from them (one level), honouring noindex, nofollow and X-Robots-Tag.
// Every request goes through the PoliteFetcher; every item through normalize() and the
// region, window and dedupe filters.
//
// EU sources (a region in the EU, the EEA or the UK, or an EU country domain; policy/eu.ts) get
// the EU findings' rules whatever meta.eu_discovery says: lane 2 and 3 seeds that are not
// organizer-connected are read only when no text and data mining reservation covers them (the
// fetcher's tdm option, plus the tdm-reservation and noai meta tags here) and only when they are
// first party (no known aggregator host or news or tourism page type, and 80% of their items at
// one venue or under one organizer; otherwise the whole batch is dropped as eu_aggregator); every
// EU item gets a 160-character excerpt, no cover image and no host that is not the site's own.

import { type ApiAdapter, enabledAdapters, redactUrl } from "./adapters/api.ts";
import { LOCALIST_MAX_PAGES, localistEventsUrl, parseLocalist } from "./adapters/localist.ts";
import { arcgisUrl, parseArcgis, parseSocrata, socrataUrl } from "./adapters/opendata.ts";
import { citiesFor } from "./config.ts";
import {
  byteSize,
  type DiagnosticEntry,
  detectBodyType,
  expectsFeed,
  isFeedType,
  jsonLdTypes,
  looksLikeChallenge,
  isOrganizerSourceKey,
  pageHints,
  redactForLog,
} from "./diagnose.ts";
import { type Candidate, dedupe, inAnyRegion, windowReason } from "./filter.ts";
import type { Fetcher, FetchOptions, FetchResult } from "./net/fetcher.ts";
import { EU_EXCERPT_MAX, EXCERPT_MAX, normalize } from "./normalize.ts";
import { parseFeed } from "./parse/feed.ts";
import { discoverLinks, isPastView, scanHtml, tecListViewsFor } from "./parse/html.ts";
import { parseIcs } from "./parse/ics.ts";
import { isPerEventExport } from "./parse/links.ts";
import { jsonLdEvents, schemaEvents } from "./parse/schema.ts";
import {
  aggregatorHost,
  aggregatorPageType,
  euRulesFor,
  firstPartyRulesApply,
  firstPartyVerdict,
} from "./policy/eu.ts";
import { mergeDirectives, metaDirectives, parseXRobotsTag, snippetLimit } from "./policy/meta.ts";
import { tdmMetaReserved } from "./policy/tdm.ts";
import { isGap, type SourceInfo, sourceForApi, sourceForSeed } from "./sources.ts";
import type { CityFile, ImportItem, RawEvent, Region, Seed, SourceBatch } from "./types.ts";
import { utcToCivil } from "./util/time.ts";
import { hostOf, shortHash, siteOf } from "./util/url.ts";

export interface CollectOptions {
  regions: Region[];
  cities: CityFile[];
  fetcher: Fetcher;
  env?: Record<string, string | undefined>;
  now?: Date;
  windowDays?: number;
  /** Discovered event pages per page seed (default 25). */
  maxPagesPerSeed?: number;
  /** Discovered feeds per page seed (default 10). */
  maxFeedsPerSeed?: number;
  /** Listing views read per seed (default MAX_LISTING_VIEWS, 3; the discovery probe reads 1). */
  maxListingViews?: number;
  /** Seeds processed at once; per-host spacing still applies (default 4). */
  concurrency?: number;
  adapters?: ApiAdapter[];
  /**
   * Requests each API adapter may send this run, by adapter id: the calls the nightly job took
   * from the day's budget (collector_api_budget_take, D-042 slice 10). Regions are served in
   * order while calls are left; a region that gets none is not run (no batch, so nothing of it
   * counts as missed), and one cut off mid-way is a partial read. An adapter missing from the
   * map gets no calls. Unset: no budget (local runs), only each adapter's paging cap.
   */
  apiCalls?: Record<string, number>;
  log?: (line: string) => void;
  /**
   * Apply the EU source rules to every source of this run, whatever its region (the discovery
   * probe sets it for a candidate whose own country is an EU, EEA or UK one). Unset: decided per
   * source from its region and host (policy/eu.ts euRulesFor).
   */
  euRules?: boolean;
  /**
   * --diagnose: called once per request (and per URL the precheck refused) with request
   * metadata and the parser's verdict, never with item text (see diagnose.ts).
   */
  diagnose?: (entry: DiagnosticEntry) => void;
}

export interface SourceError {
  sourceKey: string;
  url: string;
  reason: string;
  status?: number;
  /** not_a_feed: what the body was instead (html, json, text, empty, ...). */
  detected?: string;
  /** Part of the source was not read (sources.ts isGap): its batch is not complete. */
  gap?: boolean;
}

/** The summary key for an error: "not_a_feed:html", or the bare reason. */
export function errorKey(e: SourceError): string {
  return e.detected ? `${e.reason}:${e.detected}` : e.reason;
}

const count = (text: string, re: RegExp): number => text.match(re)?.length ?? 0;

/** Listing views (The Events Calendar's /list/, /month/, ?eventDisplay=list) read per seed. */
export const MAX_LISTING_VIEWS = 3;

/** Posting order by the source's lane: official feeds first, then APIs, then page markup. */
const LANE_POST_ORDER: Record<SourceInfo["lane"], number> = { feed: 0, api: 1, page: 2 };

/** The most external ids one batch sends as seen (collector_ingest_events' limit). */
export const MAX_SEEN_IDS = 2000;

/** Fetch failures that mean the host's or the run's budget is spent: the seed stops there. */
const BUDGET_STOP = new Set<string>(["host_budget_spent", "crawl_budget_spent", "run_deadline"]);

/** A URL as a coverage key: no fragment, no trailing slash. */
const urlKey = (u: string): string => u.replace(/#.*$/, "").replace(/\/+$/, "");

/** A single event's page (/event/<slug>/), as The Events Calendar and Localist lay them out. */
const isSingleEventPath = (u: string): boolean => {
  try {
    return /^\/event\/[^/]+\/?$/i.test(new URL(u).pathname);
  } catch {
    return false;
  }
};

interface PageRead {
  feeds: string[];
  pages: string[];
  listings: string[];
  /** Event URLs the page's own markup gave (their pages need not be fetched). */
  eventUrls: string[];
  verdict: string;
  /** The page (or the feed it turned out to be) says noindex. */
  noindex: boolean;
}

export interface CollectResult {
  batches: SourceBatch[];
  errors: SourceError[];
  stats: {
    sources: number;
    fetched: number;
    raw: number;
    items: number;
    skipped: Record<string, number>;
    requestsByHost: Record<string, number>;
    /** Discovered links never followed (Google Calendar pages, action pages), by reason. */
    linksSkipped: Record<string, number>;
    /**
     * Per API adapter that ran: requests sent and regions it read or left out for want of
     * budget. Empty when no key is set.
     */
    api: Record<string, { calls: number; regions: number; skipped: number }>;
  };
}

interface SourceRun {
  key: string;
  name: string;
  attribution: string;
  regionId: string;
  /** The city's region for seeds, the requested region for API sources. */
  region: Region;
  order: number;
  seed?: Seed;
  /** The feed_sources row the run's batch is for. */
  source: SourceInfo;
  /**
   * True when the items came from listing views and event pages (lane 3 behind a listing):
   * views are dated and capped, so the set is a sample of the calendar, not all of it.
   */
  sampled?: boolean;
  /** Raw events with their normalize context bits. */
  raws: { raw: RawEvent; idPrefix: string; fallbackUrl: string | null; snippetMax?: number }[];
  /** The EU source rules apply (policy/eu.ts): excerpt, images, hosts. */
  eu?: boolean;
  /** EU and a lane 2 or 3 seed that is not organizer-connected: TDM and first-party rules too. */
  strict?: boolean;
  /** A page of the source declared a news or tourism portal type (EU): the batch is dropped. */
  aggregator?: string;
  /** The source's own page or feed says noindex (types.ts SourceBatch). */
  noindex?: boolean;
}

async function pool<T>(items: T[], n: number, fn: (item: T) => Promise<void>): Promise<void> {
  let i = 0;
  const workers = Array.from({ length: Math.max(1, Math.min(n, items.length)) }, async () => {
    while (i < items.length) {
      const item = items[i++] as T;
      await fn(item);
    }
  });
  await Promise.all(workers);
}

export async function collect(opts: CollectOptions): Promise<CollectResult> {
  const now = opts.now ?? new Date();
  const windowDays = opts.windowDays ?? 60;
  const windowStart = now;
  const windowEnd = new Date(now.getTime() + windowDays * 86_400_000);
  const env = opts.env ?? {};
  const log = opts.log ?? (() => undefined);
  const fetcher = opts.fetcher;
  const maxPages = opts.maxPagesPerSeed ?? 25;
  const maxFeeds = opts.maxFeedsPerSeed ?? 10;
  const maxViews = opts.maxListingViews ?? MAX_LISTING_VIEWS;
  const errors: SourceError[] = [];
  const visited = new Set<string>();
  const linksSkipped: Record<string, number> = {};
  let fetched = 0;

  /** One --diagnose line: `res` null when the precheck refused the URL before any request. */
  const diag = (
    sourceKey: string,
    url: string,
    res: FetchResult | null,
    verdict: string,
    api = false,
  ) => {
    if (!opts.diagnose) return;
    const finalUrl = res ? res.url : null;
    opts.diagnose({
      sourceKey,
      url,
      status: res ? (res.ok ? res.status : (res.status ?? null)) : null,
      finalUrl,
      contentType: res?.ok ? res.contentType : null,
      bytes: res?.ok ? byteSize(res.body) : null,
      robots: api ? "n/a" : finalUrl ? fetcher.robotsVerdict(finalUrl) : "unchecked",
      verdict,
      cached: res?.ok ? res.notModified : false,
    });
  };

  const fail = (
    sourceKey: string,
    res: Extract<FetchResult, { ok: false }>,
    requested: string = res.url,
    api = false,
    first = false,
  ) => {
    errors.push({
      sourceKey,
      url: redactUrl(res.url),
      reason: res.reason,
      status: res.status,
      gap: isGap(res.reason, res.status, first),
    });
    log(
      `skip ${sourceKey} ${redactForLog(res.url, { hidePath: isOrganizerSourceKey(sourceKey) })}: ${res.reason}${res.status ? ` (${res.status})` : ""}`,
    );
    diag(sourceKey, requested, res, `fetch_failed reason=${res.reason}`, api);
  };

  /** A URL the precheck refused: recorded, and never requested. */
  const refused = (sourceKey: string, url: string, reason: string) => {
    errors.push({ sourceKey, url: redactUrl(url), reason });
    diag(sourceKey, url, null, `not_requested reason=${reason}`);
  };

  // Seeds from every city overlapping a requested region, once each.
  const seedRuns: SourceRun[] = [];
  const seen = new Set<string>();
  let order = 0;
  for (const region of opts.regions) {
    for (const city of citiesFor(region, opts.cities)) {
      for (const seed of city.seeds) {
        if (seed.enabled === false || seen.has(seed.id)) continue;
        seen.add(seed.id);
        const eu = opts.euRules === true || euRulesFor(city.region, seed.url);
        const source = sourceForSeed(seed, city.region);
        // Condition 4: no images for EU sources, so the database drops any cover_url too.
        if (eu) source.images_licensed = false;
        seedRuns.push({
          key: seed.id,
          name: seed.name,
          attribution: seed.attribution,
          regionId: city.region.id,
          region: city.region,
          order: order++,
          seed,
          source,
          raws: [],
          eu,
          strict: eu && firstPartyRulesApply(seed),
        });
      }
    }
  }

  const zoneFor = (run: SourceRun) => run.region.timezone ?? "UTC";
  /** Today where the source is, as YYYY-MM-DD. */
  const todayFor = (run: SourceRun) => {
    const c = utcToCivil(now, zoneFor(run));
    return [c.year, c.month, c.day].map((n) => String(n).padStart(2, "0")).join("-");
  };
  /** Fetch options for a run's seed requests: the TDM check for strict EU sources. */
  const fo = (run: SourceRun, extra: FetchOptions = {}): FetchOptions =>
    run.strict ? { ...extra, tdm: true } : extra;
  /** The excerpt cap before nosnippet and max-snippet. */
  const capFor = (run: SourceRun) => (run.eu ? EU_EXCERPT_MAX : EXCERPT_MAX);

  /** Reads a feed into the run; returns how many events it gave and the parser's verdict. */
  const readFeed = (
    run: SourceRun,
    res: Extract<FetchResult, { ok: true }>,
    idPrefix: string,
  ): { events: number; verdict: string; noindex: boolean } => {
    const directives = parseXRobotsTag(res.xRobotsTag);
    if (directives.noindex) {
      errors.push({ sourceKey: run.key, url: redactUrl(res.url), reason: "noindex" });
      return { events: 0, verdict: "noindex (x-robots-tag)", noindex: true };
    }
    // Sniffed from the body: a feed URL that answers with an HTML page (a ?ical=1 export
    // turned off, a bot challenge, an error page sent as 200) is not a feed, whatever its
    // Content-Type says.
    const type = detectBodyType(res.body, res.contentType);
    let events: RawEvent[];
    let verdict: string;
    if (type === "ics") {
      events = parseIcs(res.body, {
        sourceUrl: res.url,
        defaultZone: zoneFor(run),
        windowStart,
        windowEnd,
      });
      verdict = `ics vevents=${count(res.body, /^BEGIN:VEVENT\b/gim)} events=${events.length}`;
    } else if (isFeedType(type)) {
      events = parseFeed(res.body, { sourceUrl: res.url });
      const items = count(res.body, /<item\b/gi) + count(res.body, /<entry\b/gi);
      verdict = `${type} items=${items} events=${events.length}`;
    } else {
      errors.push({
        sourceKey: run.key,
        url: redactUrl(res.url),
        reason: "not_a_feed",
        detected: type,
      });
      const challenge = type === "html" && looksLikeChallenge(res.body) ? " bot-challenge" : "";
      return { events: 0, verdict: `not_a_feed detected=${type}${challenge}`, noindex: false };
    }
    const fallback = run.seed?.kind === "page" ? run.seed.url : null;
    const snippetMax = snippetLimit(directives, capFor(run));
    for (const raw of events) run.raws.push({ raw, idPrefix, fallbackUrl: fallback, snippetMax });
    return { events: events.length, verdict, noindex: false };
  };

  const readPage = (
    run: SourceRun,
    res: Extract<FetchResult, { ok: true }>,
    discover: boolean,
    requested: string = res.url,
  ): PageRead => {
    const type = detectBodyType(res.body, res.contentType);
    if (isFeedType(type)) {
      const { verdict, noindex } = readFeed(
        run,
        res,
        run.seed && res.url === run.seed.url ? "" : `f${shortHash(res.url, 8)}:`,
      );
      return { feeds: [], pages: [], listings: [], eventUrls: [], verdict, noindex };
    }
    const parts: string[] = [];
    // A feed export URL (?ical=1, .ics, iCalendar.aspx?catID=) that answered with a page.
    if (expectsFeed(requested) || expectsFeed(res.url)) {
      errors.push({
        sourceKey: run.key,
        url: redactUrl(res.url),
        reason: "not_a_feed",
        detected: type,
      });
      parts.push(`not_a_feed detected=${type}`);
    }
    parts.push(type);
    if (type === "html" && looksLikeChallenge(res.body)) parts.push("bot-challenge");
    const eventUrls: string[] = [];
    let saysNoindex = false;
    const done = (): PageRead => ({
      feeds: [],
      pages: [],
      listings: [],
      eventUrls,
      verdict: parts.join(" "),
      noindex: saysNoindex,
    });
    const scan = scanHtml(res.body, res.url);
    if (scan.loginForm) {
      errors.push({ sourceKey: run.key, url: redactUrl(res.url), reason: "login_page" });
      parts.push("login-form");
      return done();
    }
    if (run.strict) {
      // EU (condition 2): a page that reserves text and data mining is not read, nor followed.
      if (tdmMetaReserved(scan.metas)) {
        errors.push({ sourceKey: run.key, url: redactUrl(res.url), reason: "tdm_reserved" });
        parts.push("tdm-reserved");
        return done();
      }
      // EU (condition 1): a news or tourism portal's page.
      const types = [
        ...jsonLdTypes(scan.jsonLd, 60),
        ...scan.microdata.flatMap((m) => {
          const t = (m as Record<string, unknown>)["@type"];
          return Array.isArray(t) ? t.map(String) : typeof t === "string" ? [t] : [];
        }),
      ];
      const portal = aggregatorPageType(types);
      if (portal) {
        run.aggregator = portal;
        errors.push({ sourceKey: run.key, url: redactUrl(res.url), reason: "eu_aggregator" });
        parts.push(`eu-aggregator type=${portal}`);
        return done();
      }
    }
    const directives = mergeDirectives(parseXRobotsTag(res.xRobotsTag), metaDirectives(scan.metas));
    const { noindex, nofollow } = directives;
    const snippetMax = snippetLimit(directives, capFor(run));
    if (noindex) {
      errors.push({ sourceKey: run.key, url: redactUrl(res.url), reason: "noindex" });
      parts.push("noindex");
      saysNoindex = true;
    } else {
      const ld = jsonLdEvents(scan.jsonLd, { pageUrl: res.url });
      const micro = schemaEvents(scan.microdata, { pageUrl: res.url });
      for (const raw of [...ld, ...micro]) {
        run.raws.push({ raw, idPrefix: "p:", fallbackUrl: res.url, snippetMax });
        if (raw.url) eventUrls.push(raw.url);
      }
      if (ld.length + micro.length === 0) {
        parts.push("no-event-markup", `jsonld blocks=${scan.jsonLd.length}`);
        const types = jsonLdTypes(scan.jsonLd);
        if (types.length > 0) parts.push(`types=${types.join(",")}`);
        parts.push(`microdata items=${scan.microdata.length}`);
        parts.push("hints", ...pageHints(res.body, res.url));
      } else {
        parts.push(`jsonld events=${ld.length}`, `microdata events=${micro.length}`);
      }
    }
    if (!discover) return done();
    if (nofollow) {
      parts.push("nofollow");
      return done();
    }
    const site = siteOf(hostOf(res.url));
    const found = discoverLinks(scan, (u) => siteOf(hostOf(u)) === site);
    for (const [reason, n] of Object.entries(found.skipped))
      linksSkipped[reason] = (linksSkipped[reason] ?? 0) + (n ?? 0);
    parts.push(`feed links found=${found.feeds.length}`, `page links found=${found.pages.length}`);
    if (found.listings.length > 0) parts.push(`listing links found=${found.listings.length}`);
    return {
      feeds: found.feeds,
      pages: found.pages,
      listings: found.listings,
      eventUrls,
      verdict: parts.join(" "),
      noindex: saysNoindex,
    };
  };

  const runSeed = async (run: SourceRun) => {
    const seed = run.seed as Seed;
    const region = run.region;

    // EU (condition 1): a known aggregator (ticket reseller, portal, tourism board, newspaper) is
    // never requested.
    if (run.strict) {
      let host = "";
      try {
        host = new URL(seed.url).hostname;
      } catch {
        // validateSeed only lets https URLs through
      }
      const why = aggregatorHost(host);
      if (why) {
        run.aggregator = why;
        refused(run.key, seed.url, "eu_aggregator");
        return;
      }
    }

    if (seed.kind === "socrata" || seed.kind === "arcgis") {
      const url =
        seed.kind === "socrata"
          ? socrataUrl(seed, region, { start: windowStart, end: windowEnd })
          : arcgisUrl(seed, region);
      // An optional free Socrata app token raises its throttling limit; it travels as a header,
      // never in the URL, so no log line can carry it.
      const appToken = seed.kind === "socrata" ? (env.SOCRATA_APP_TOKEN ?? "").trim() : "";
      const res = await fetcher.get(url, {
        accept: "application/json",
        ...(appToken ? { headers: { "X-App-Token": appToken } } : {}),
      });
      if (!res.ok) return fail(run.key, res, url, false, true);
      fetched++;
      try {
        const events =
          seed.kind === "socrata" ? parseSocrata(res.body, seed) : parseArcgis(res.body, seed);
        for (const raw of events) run.raws.push({ raw, idPrefix: "", fallbackUrl: null });
        diag(run.key, url, res, `${seed.kind} events=${events.length}`);
      } catch {
        errors.push({ sourceKey: run.key, url: redactUrl(url), reason: "bad_json", gap: true });
        diag(run.key, url, res, `bad_json detected=${detectBodyType(res.body, res.contentType)}`);
      }
      return;
    }

    let pageUrl = seed.url;
    if (seed.kind === "localist") {
      const days = Math.ceil((windowEnd.getTime() - windowStart.getTime()) / 86_400_000);
      let fallback = false;
      for (let page = 1; page <= LOCALIST_MAX_PAGES; page++) {
        const url = localistEventsUrl(seed, days, page);
        const res = await fetcher.get(url, fo(run, { accept: "application/json" }));
        if (!res.ok) {
          fail(run.key, res, url, false, page === 1);
          // A calendar whose robots.txt keeps us off its API is read as a page instead
          // (schema.org markup and its own feed links), like any other calendar.
          fallback = page === 1 && res.reason === "robots_disallowed";
          break;
        }
        fetched++;
        const directives = parseXRobotsTag(res.xRobotsTag);
        if (directives.noindex) {
          errors.push({ sourceKey: run.key, url: redactUrl(url), reason: "noindex" });
          diag(run.key, url, res, "noindex (x-robots-tag)");
          run.noindex = true;
          return;
        }
        let parsed: ReturnType<typeof parseLocalist>;
        try {
          parsed = parseLocalist(res.body, url);
        } catch {
          errors.push({ sourceKey: run.key, url: redactUrl(url), reason: "bad_json", gap: true });
          diag(run.key, url, res, `bad_json detected=${detectBodyType(res.body, res.contentType)}`);
          return;
        }
        // nosnippet / max-snippet on the API response limit the excerpt like on any feed.
        const snippetMax = snippetLimit(directives, capFor(run));
        for (const raw of parsed.events)
          run.raws.push({ raw, idPrefix: "", fallbackUrl: null, snippetMax });
        diag(
          run.key,
          url,
          res,
          `localist events=${parsed.events.length} page=${parsed.page}/${parsed.totalPages}`,
        );
        if (parsed.page >= parsed.totalPages || parsed.events.length === 0) return;
      }
      if (!fallback) return;
      pageUrl = `${new URL(seed.url).origin}/`;
    }

    visited.add(pageUrl);
    const res = await fetcher.get(pageUrl, fo(run));
    if (!res.ok) return fail(run.key, res, pageUrl, false, true);
    fetched++;
    if (seed.kind === "ics" || seed.kind === "rss") {
      const read = readFeed(run, res, "");
      diag(run.key, pageUrl, res, read.verdict);
      // A calendar-wide The Events Calendar export that says noindex is not read. The
      // calendar's own HTML list view may still be indexable: read it (lane 3) instead, with
      // the same per-page noindex, nosnippet and nofollow checks. The plugin marks every export
      // noindex, so that view, not the export, says whether the source is ours to read.
      const views = read.noindex ? tecListViewsFor(pageUrl) : null;
      if (views) await crawlListings(run, seed, [views], [], new Set(), true);
      else if (read.noindex) run.noindex = true;
      return;
    }

    const found = readPage(run, res, seed.discover !== false, pageUrl);
    diag(run.key, pageUrl, res, found.verdict);
    if (found.noindex) run.noindex = true;
    const feeds = found.feeds.filter((u) => !visited.has(u)).slice(0, maxFeeds);
    // The source's own calendar-wide feed first; single-event exports and event pages are a
    // fallback for when it gives nothing.
    let feedEvents = 0;
    const noindexExports: string[] = [];
    for (const url of feeds) {
      if (feedEvents > 0 && isPerEventExport(url)) continue;
      visited.add(url);
      const pre = fetcher.precheck(url);
      if (pre) {
        refused(run.key, url, pre);
        continue;
      }
      const fr = await fetcher.get(url, fo(run));
      if (!fr.ok) {
        fail(run.key, fr, url);
        if (BUDGET_STOP.has(fr.reason)) return;
        continue;
      }
      fetched++;
      const read = readFeed(run, fr, `f${shortHash(url, 8)}:`);
      diag(run.key, url, fr, read.verdict);
      if (read.noindex) noindexExports.push(url);
      if (!isPerEventExport(url)) feedEvents += read.events;
    }
    if (feedEvents > 0 && seed.crawlPages !== true) return;
    // No events from a feed (none offered, or noindex): the listing views the page links to,
    // or, for a The Events Calendar export skipped for noindex, its list view.
    const groups: string[][] = found.listings.map((u) => [u]);
    if (groups.length === 0) {
      for (const u of noindexExports) {
        const views = tecListViewsFor(u);
        if (views) {
          groups.push(views);
          break;
        }
      }
    }
    await crawlListings(run, seed, groups, found.pages, new Set(found.eventUrls.map(urlKey)));
  };

  /**
   * Lane 3 behind a listing: reads up to MAX_LISTING_VIEWS listing views (each group is one
   * view and its alternative addresses, tried in order while the previous one is missing),
   * then the event pages found on the seed page and those views, within the seed's page
   * budget. Event pages whose events the listings' own markup already gave are not fetched
   * (unless the seed sets crawlPages). Views and pages of days that are over are never asked for.
   * A host or run budget that runs out ends the seed.
   * standIn: the views are read in place of the seed's own feed, so their noindex is its own.
   */
  const crawlListings = async (
    run: SourceRun,
    seed: Seed,
    groups: string[][],
    seedPages: string[],
    covered: Set<string>,
    standIn = false,
  ) => {
    run.sampled = true;
    const pages: string[] = [...seedPages];
    const today = todayFor(run);
    let views = 0;
    groupLoop: for (const group of groups) {
      if (views >= maxViews) break;
      if (group.every((u) => isPastView(u, today))) continue;
      for (const url of group) {
        if (visited.has(url)) break;
        visited.add(url);
        const pre = fetcher.precheck(url);
        if (pre) {
          refused(run.key, url, pre);
          break;
        }
        const lr = await fetcher.get(url, fo(run));
        if (!lr.ok) {
          fail(run.key, lr, url);
          if (BUDGET_STOP.has(lr.reason)) return;
          // A missing view: try the group's next address.
          if (lr.reason === "http_error" && lr.status === 404) continue;
          break;
        }
        fetched++;
        views++;
        const read = readPage(run, lr, seed.discover !== false, url);
        diag(run.key, url, lr, read.verdict);
        if (standIn && read.noindex) run.noindex = true;
        pages.push(...read.pages);
        for (const u of read.eventUrls) covered.add(urlKey(u));
        continue groupLoop;
      }
    }
    const crawlAll = seed.crawlPages === true;
    const todo = [...new Set(pages)]
      .filter((u) => !visited.has(u) && !isPastView(u, today))
      .filter((u) => crawlAll || !covered.has(urlKey(u)))
      // Single-event pages (/event/<slug>/) before category and other listing pages.
      .sort((a, b) => Number(isSingleEventPath(b)) - Number(isSingleEventPath(a)))
      .slice(0, seed.maxPages ?? maxPages);
    for (const url of todo) {
      visited.add(url);
      const pre = fetcher.precheck(url);
      if (pre) {
        refused(run.key, url, pre);
        continue;
      }
      const pr = await fetcher.get(url, fo(run));
      if (!pr.ok) {
        fail(run.key, pr, url);
        if (BUDGET_STOP.has(pr.reason)) return;
        continue;
      }
      fetched++;
      diag(run.key, url, pr, readPage(run, pr, false, url).verdict);
    }
  };

  // API adapters: one source per adapter per region.
  const apiRuns: { run: SourceRun; adapter: ApiAdapter; key: string; region: Region }[] = [];
  for (const { adapter, key } of enabledAdapters(env, opts.adapters)) {
    for (const region of opts.regions) {
      if (region.seedsOnly) continue;
      apiRuns.push({
        adapter,
        key,
        region,
        run: {
          key: `${adapter.id}-${region.id}`,
          name: adapter.name,
          attribution: adapter.attribution,
          regionId: region.id,
          region,
          order: order++,
          source: sourceForApi(adapter, region),
          raws: [],
          // Licensed APIs: excerpt, images and hosts follow the EU rules; TDM and first party do not.
          eu: opts.euRules === true || euRulesFor(region),
        },
      });
    }
  }
  const apiLeft = new Map<string, number>();
  const apiStats: CollectResult["stats"]["api"] = {};
  for (const { adapter } of apiRuns) {
    apiStats[adapter.id] ??= { calls: 0, regions: 0, skipped: 0 };
    if (opts.apiCalls) apiLeft.set(adapter.id, Math.max(0, opts.apiCalls[adapter.id] ?? 0));
  }
  /** Takes one call from the adapter's budget; false when none is left. */
  const takeCall = (id: string): boolean => {
    const left = apiLeft.get(id);
    if (left === undefined) return true;
    if (left < 1) return false;
    apiLeft.set(id, left - 1);
    return true;
  };
  const apiSkipped = new Set<string>();
  const runApi = async ({ run, adapter, key, region }: (typeof apiRuns)[number]) => {
    const stats = apiStats[adapter.id]!;
    if (!takeCall(adapter.id)) {
      apiSkipped.add(run.key);
      stats.skipped++;
      return;
    }
    stats.regions++;
    let url: string | null = adapter.firstUrl(region, { start: windowStart, end: windowEnd }, key);
    let first = true;
    while (url) {
      const current: string = url;
      if (!first && !takeCall(adapter.id)) {
        // The day's calls ran out mid-way: what was read stands, the rest is a gap.
        errors.push({
          sourceKey: run.key,
          url: redactUrl(current),
          reason: "api_budget_spent",
          gap: true,
        });
        return;
      }
      stats.calls++;
      const res = await fetcher.get(current, { api: true, accept: "application/json" });
      if (!res.ok) return fail(run.key, res, current, true, first);
      first = false;
      fetched++;
      try {
        const page = adapter.parse(res.body, current);
        for (const raw of page.events) run.raws.push({ raw, idPrefix: "", fallbackUrl: null });
        diag(run.key, current, res, `api events=${page.events.length}`, true);
        if (page.truncated) run.sampled = true;
        url = page.next;
      } catch {
        errors.push({ sourceKey: run.key, url: redactUrl(current), reason: "bad_json", gap: true });
        diag(
          run.key,
          current,
          res,
          `bad_json detected=${detectBodyType(res.body, res.contentType)}`,
          true,
        );
        return;
      }
    }
  };

  // One source never ends the others: whatever a parser could not take (a page made to break it, a
  // case nobody thought of) is that source's failure alone, and a gap, so nothing it listed before
  // is cancelled for it.
  const broken = (run: SourceRun, e: unknown) => {
    const url = redactUrl(run.seed?.url ?? "");
    errors.push({ sourceKey: run.key, url, reason: "read_failed", gap: true });
    log(`fail ${run.key}: read_failed (${e instanceof Error ? e.name : "error"})`);
  };
  const concurrency = opts.concurrency ?? 4;
  await Promise.all([
    pool(seedRuns, concurrency, (run) => runSeed(run).catch((e) => broken(run, e))),
    pool(apiRuns, Math.max(1, Math.min(2, concurrency)), (a) =>
      runApi(a).catch((e) => broken(a.run, e)),
    ),
  ]);

  // Normalize, then region and window filters, then dedupe within each source.
  const allRuns = [...seedRuns, ...apiRuns.map((a) => a.run).filter((r) => !apiSkipped.has(r.key))];
  const skipped = new Map<string, Record<string, number>>();
  const bump = (key: string, reason: string) => {
    const s = skipped.get(key) ?? {};
    s[reason] = (s[reason] ?? 0) + 1;
    skipped.set(key, s);
  };
  const candidates: Candidate[] = [];
  // External ids a source still lists that the run does not send (outside the regions, past
  // the window, a duplicate within the source): sent as `seen`, so they count as listed and are
  // never cancelled for it. An item that ended is not needed (only upcoming events are missed).
  const notSent = new Map<string, Set<string>>();
  const markNotSent = (key: string, id: string) => {
    const set = notSent.get(key) ?? new Set<string>();
    set.add(id);
    notSent.set(key, set);
  };
  let rawCount = 0;
  const prepare = (run: SourceRun) => {
    skipped.set(run.key, skipped.get(run.key) ?? {});
    const region = run.region;
    let siteHost = "";
    try {
      siteHost = run.seed ? new URL(run.seed.url).hostname : "";
    } catch {
      // validateSeed only lets https URLs through
    }
    const site = { host: siteHost, name: run.seed?.name ?? null };
    const normalized: { item: ImportItem; host: string | null }[] = [];
    for (const { raw, idPrefix, fallbackUrl, snippetMax } of run.raws) {
      rawCount++;
      const res = normalize(raw, {
        region,
        attribution: run.attribution,
        fallbackUrl,
        idPrefix,
        imagesLicensed: run.seed?.imagesLicensed === true,
        hostOrg: run.seed?.host_org ?? null,
        extraCategories: run.seed?.categories,
        snippetMax,
        eu: run.eu === true,
        site,
      });
      if (!res.ok) {
        bump(run.key, res.reason);
        continue;
      }
      // The source's own word on the organizer, before rule 5 drops any, for the first-party test.
      normalized.push({
        item: res.item,
        host: raw.hostKind === "person" ? null : (raw.host ?? run.seed?.host_org ?? null),
      });
    }
    // EU (condition 1): the whole batch goes when a page declared a portal type or the items are
    // not one venue's or one organizer's. Its ids are not sent as seen, so items it gave before are
    // cancelled like any that are no longer listed.
    if (run.strict && normalized.length > 0) {
      const verdict = firstPartyVerdict(
        normalized.map((n) => ({ location: n.item.location, host_org: n.host })),
        site,
      );
      if (run.aggregator || !verdict.firstParty) {
        if (!run.aggregator)
          errors.push({
            sourceKey: run.key,
            url: redactUrl(run.seed?.url ?? ""),
            reason: "eu_aggregator",
          });
        log(
          `skip ${run.key}: eu_aggregator ${run.aggregator ? `(${run.aggregator})` : `venue=${verdict.venueShare.toFixed(2)} organizer=${verdict.organizerShare.toFixed(2)} items=${verdict.items}`}`,
        );
        const s = skipped.get(run.key) ?? {};
        s.eu_not_first_party = (s.eu_not_first_party ?? 0) + normalized.length;
        skipped.set(run.key, s);
        return;
      }
    }
    for (const { item } of normalized) {
      if (!inAnyRegion(item, opts.regions, region)) {
        bump(run.key, "outside_region");
        markNotSent(run.key, item.external_id);
        continue;
      }
      const w = windowReason(item, windowStart, windowEnd);
      if (w) {
        bump(run.key, w);
        if (w === "beyond_window") markNotSent(run.key, item.external_id);
        continue;
      }
      candidates.push({ sourceKey: run.key, item, order: run.order });
    }
  };
  for (const run of allRuns) {
    try {
      prepare(run);
    } catch (e) {
      broken(run, e);
    }
  }
  const { kept, dropped, notSent: dupIds } = dedupe(candidates);
  for (const [key, ids] of dupIds) for (const id of ids) markNotSent(key, id);
  for (const [key, n] of dropped) {
    const s = skipped.get(key) ?? {};
    s.duplicate_in_run = (s.duplicate_in_run ?? 0) + n;
    skipped.set(key, s);
  }

  const errorsBySource = new Map<string, Record<string, number>>();
  for (const e of errors) {
    const s = errorsBySource.get(e.sourceKey) ?? {};
    const k = errorKey(e);
    s[k] = (s[k] ?? 0) + 1;
    errorsBySource.set(e.sourceKey, s);
  }

  // Posted in lane order (feeds, then APIs, then pages), so when two sources list one event
  // the official calendar's copy makes it and the others link to it.
  const laneOrder = (run: SourceRun) => LANE_POST_ORDER[run.source.lane];
  const batches: SourceBatch[] = [...allRuns]
    .sort((a, b) => laneOrder(a) - laneOrder(b) || a.order - b.order)
    .map((run) => {
      const items = kept.filter((c) => c.sourceKey === run.key).map((c) => c.item);
      const sent = new Set(items.map((i) => i.external_id));
      const seen = [...(notSent.get(run.key) ?? [])]
        .filter((id) => !sent.has(id))
        .slice(0, MAX_SEEN_IDS);
      const gap = errors.some((e) => e.sourceKey === run.key && e.gap);
      return {
        sourceKey: run.key,
        sourceName: run.name,
        attribution: run.attribution,
        regionId: run.regionId,
        items,
        seen,
        skipped: skipped.get(run.key) ?? {},
        errors: errorsBySource.get(run.key) ?? {},
        // A sampled set (listing views) is never complete: an event missing from today's views
        // may still be listed, so it must not count toward the two missed runs that cancel it.
        // Nor is a set with any failed fetch other than an answer (sources.ts isGap): a 5xx or
        // 429 on page 3 of an API, or on one of a page's feeds, leaves those events unread.
        complete: run.sampled !== true && !gap,
        ...(run.sampled === true ? { sampled: true } : {}),
        ...(gap ? { gap: true } : {}),
        ...(run.noindex === true ? { noindex: true } : {}),
        source: run.source,
      };
    });

  const totalSkipped: Record<string, number> = {};
  for (const s of skipped.values())
    for (const [k, v] of Object.entries(s)) totalSkipped[k] = (totalSkipped[k] ?? 0) + v;

  return {
    batches,
    errors,
    stats: {
      sources: allRuns.length,
      fetched,
      raw: rawCount,
      items: kept.length,
      skipped: totalSkipped,
      requestsByHost: Object.fromEntries(fetcher.requests),
      linksSkipped,
      api: apiStats,
    },
  };
}
