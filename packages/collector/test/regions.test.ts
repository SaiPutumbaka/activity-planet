import { describe, expect, it } from "vitest";
import { flatCounts, recordRun } from "../src/runs.ts";
import { collect } from "../src/collect.ts";
import { loadCities } from "../src/config.ts";
import { PoliteFetcher } from "../src/net/fetcher.ts";
import { Denylist } from "../src/policy/denylist.ts";
import {
  discoveredCities,
  fetchRegions,
  fetchSources,
  recordRegions,
  recordSources,
  regionCounts,
  regionFromRow,
  sourceResults,
  withCityRegions,
  zoneAt,
} from "../src/regions.ts";
import type { CityFile, ImportItem, Region, SourceBatch } from "../src/types.ts";
import { ATL, fakeClock, fakeTransport, fixture, NOW } from "./helpers.ts";

const ID_ATL = "0b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d";
const ID_LEIPZIG = "11111111-2222-4333-8444-555555555555";
const BASE = "https://example.supabase.co/functions/v1/collector";
const SECRET = "s".repeat(64);

const row = (o: Record<string, unknown> = {}) => ({
  id: ID_LEIPZIG,
  lat: 51.3,
  lng: 12.4,
  radius_km: 25,
  label: null,
  timezone: null,
  priority: 10,
  last_collected_at: null,
  ...o,
});

const collectorAtl: Region = {
  id: ID_ATL,
  label: "Atlanta",
  lat: 33.7,
  lng: -84.4,
  radiusKm: 50,
  timezone: "America/New_York",
  collector: true,
};

describe("collector regions (D-042 slice 6)", () => {
  it("looks a missing zone up offline and keeps a stored one", () => {
    expect(zoneAt(51.34, 12.37)).toBe("Europe/Berlin");
    expect(zoneAt(33.75, -84.39)).toBe("America/New_York");
    const looked = regionFromRow(row());
    expect(looked.timezoneResolved).toBe(true);
    expect(looked.region).toEqual({
      id: ID_LEIPZIG,
      label: "Collector region 11111111",
      lat: 51.3,
      lng: 12.4,
      radiusKm: 25,
      timezone: "Europe/Berlin",
      collector: true,
    });
    const stored = regionFromRow(row({ timezone: "Europe/Berlin", label: "Leipzig" }));
    expect(stored.timezoneResolved).toBe(false);
    expect(stored.region.label).toBe("Leipzig");
    expect(() => regionFromRow(row({ id: "atl" }))).toThrow(/bad id/);
    expect(() => regionFromRow(row({ radius_km: 500 }))).toThrow(/radiusKm/);
  });

  it("adds a city file's own area (seeds only) when it contains a collector region", () => {
    const cities = loadCities();
    const regions = withCityRegions([collectorAtl, regionFromRow(row()).region], cities);
    expect(regions.map((r) => r.id)).toEqual([ID_ATL, ID_LEIPZIG, "atl"]);
    expect(regions[2]).toMatchObject({ id: "atl", radiusKm: 60, seedsOnly: true });
    expect(withCityRegions([regionFromRow(row()).region], cities).map((r) => r.id)).toEqual([
      ID_LEIPZIG,
    ]);
  });

  it("turns discovered sources into seeds of their collector region", () => {
    const seed = (id: string, url = `https://${id}.example.org/events`) => ({
      id,
      kind: "page",
      url,
      name: `Source ${id}`,
      attribution: `Events from Source ${id} (${id}.example.org).`,
    });
    const { cities, dropped } = discoveredCities(
      {
        sources: [
          { region_id: ID_ATL, seed: seed("disc-one") },
          { region_id: ID_ATL, seed: seed("disc-one") },
          { region_id: ID_LEIPZIG, seed: seed("disc-two") },
          { region_id: "atl", seed: seed("disc-three") },
          { region_id: ID_ATL, seed: seed("disc-four", "http://insecure.example.org/") },
        ],
      },
      [collectorAtl, { ...ATL, seedsOnly: true }],
    );
    expect(dropped).toBe(4);
    expect(cities).toHaveLength(1);
    expect(cities[0]!.region.id).toBe(ID_ATL);
    expect(cities[0]!.seeds.map((s) => s.id)).toEqual(["disc-one"]);
    expect(discoveredCities({}, [collectorAtl])).toEqual({ cities: [], dropped: 0 });
  });

  it("counts sources and items inside each collector region", () => {
    const item = (lat: number | null, lng: number | null) =>
      ({ lat, lng }) as unknown as ImportItem;
    const batch = (items: ImportItem[], area = { lat: 33.75, lng: -84.39 }) =>
      ({ items, source: { region: { ...area, radius_km: 60 } } }) as unknown as SourceBatch;
    const counts = regionCounts(
      [collectorAtl, { ...ATL, seedsOnly: true }, regionFromRow(row()).region],
      [
        batch([item(33.75, -84.39), item(34.6, -84.4), item(null, null)]),
        batch([item(null, null)], { lat: 51.3, lng: 12.4 }),
        batch([]),
      ],
    );
    expect(counts).toEqual([
      { id: ID_ATL, sources: 1, items: 2 },
      { id: ID_LEIPZIG, sources: 1, items: 1 },
    ]);
  });

  it("talks to the collector function with the secret, and treats a missing sources route as none", async () => {
    const calls: { url: string; method: string; secret: string | null; body?: string }[] = [];
    const f = (async (url: string, init: RequestInit = {}) => {
      const h = init.headers as Record<string, string>;
      calls.push({
        url,
        method: init.method ?? "GET",
        secret: h["x-collector-secret"] ?? null,
        body: init.body as string | undefined,
      });
      if (url.includes("/regions?"))
        return new Response(
          JSON.stringify({
            regions: [
              row(),
              row({ id: ID_ATL, lat: 33.7, lng: -84.4, timezone: "America/New_York" }),
            ],
          }),
        );
      if (url.includes("/sources?")) return new Response('{"error":"not_found"}', { status: 404 });
      if (url.endsWith("/regions/record"))
        return new Response(JSON.stringify({ updated: 2, unknown: 0 }));
      return new Response("", { status: 500 });
    }) as typeof fetch;
    const regions = await fetchRegions({ baseUrl: BASE, secret: SECRET, fetch: f, limit: 500 });
    expect(regions.map((r) => [r.region.id, r.timezoneResolved])).toEqual([
      [ID_LEIPZIG, true],
      [ID_ATL, false],
    ]);
    expect(calls[0]!.url).toBe(`${BASE}/regions?due=1&limit=100`);
    expect(calls[0]!.secret).toBe(SECRET);
    expect(await fetchSources({ baseUrl: BASE, secret: SECRET, fetch: f }, [ID_ATL])).toEqual({
      available: false,
      sources: [],
    });
    const rec = await recordRegions({ baseUrl: BASE, secret: SECRET, fetch: f, runId: "gh-1-1" }, [
      { id: ID_ATL, sources: 1, items: 2 },
      { id: ID_LEIPZIG, sources: 0, items: 0, timezone: "Europe/Berlin" },
    ]);
    expect(rec).toEqual({ updated: 2, unknown: 0 });
    expect(JSON.parse(calls.at(-1)!.body!)).toEqual({
      run_id: "gh-1-1",
      regions: [
        { id: ID_ATL, sources: 1, items: 2 },
        { id: ID_LEIPZIG, sources: 0, items: 0, timezone: "Europe/Berlin" },
      ],
    });
    await expect(fetchRegions({ baseUrl: BASE, secret: "short", fetch: f })).rejects.toThrow(
      /COLLECTOR_SECRET/,
    );
    await expect(
      fetchRegions({ baseUrl: "http://example.org/collector", secret: SECRET, fetch: f }),
    ).rejects.toThrow(/base URL/);
  });

  it("fresh: asks for the new regions only (first night, migration 82)", async () => {
    const urls: string[] = [];
    const f = (async (url: string) => {
      urls.push(url);
      if (url.includes("/regions/new?"))
        return new Response(JSON.stringify({ regions: [row({ last_collected_at: null })] }));
      return new Response("", { status: 500 });
    }) as typeof fetch;
    const regions = await fetchRegions({
      baseUrl: BASE,
      secret: SECRET,
      fetch: f,
      fresh: true,
      limit: 50,
    });
    expect(regions.map((r) => r.region.id)).toEqual([ID_LEIPZIG]);
    expect(urls).toEqual([`${BASE}/regions/new?limit=20`]);
    await fetchRegions({ baseUrl: BASE, secret: SECRET, fetch: f, fresh: true });
    expect(urls[1]).toBe(`${BASE}/regions/new?limit=20`);
    const g = (async () => new Response("{}", { status: 404 })) as unknown as typeof fetch;
    await expect(
      fetchRegions({ baseUrl: BASE, secret: SECRET, fetch: g, fresh: true }),
    ).rejects.toThrow("GET /regions/new failed: 404");
  });

  it("runs a discovered seed as its region's source, and API adapters only for collector regions", async () => {
    const { cities } = discoveredCities(
      {
        sources: [
          {
            region_id: ID_ATL,
            seed: {
              id: "disc-cal",
              kind: "ics",
              url: "https://cal.example.org/events.ics",
              name: "Discovered calendar",
              attribution: "Events from Discovered calendar (cal.example.org).",
            },
          },
        ],
      },
      [collectorAtl],
    );
    const city: CityFile = { region: ATL, seeds: [] };
    const c = fakeClock();
    const { transport, log } = fakeTransport(
      {
        "https://cal.example.org/robots.txt": { status: 404 },
        "https://cal.example.org/events.ics": {
          headers: { "content-type": "text/calendar" },
          body: fixture("calendar.ics"),
        },
      },
      c.clock,
    );
    const fetcher = new PoliteFetcher({
      denylist: Denylist.load(),
      transport,
      now: c.now,
      sleep: c.sleep,
    });
    const result = await collect({
      regions: withCityRegions([collectorAtl], [city]),
      cities: [city, ...cities],
      fetcher,
      env: { TICKETMASTER_API_KEY: "k".repeat(20) },
      now: NOW,
    });
    const disc = result.batches.find((b) => b.sourceKey === "disc-cal");
    expect(disc?.regionId).toBe(ID_ATL);
    expect(disc?.source.region).toMatchObject({ lat: 33.7, lng: -84.4, radius_km: 50 });
    const apiHosts = log.filter((l) => l.url.startsWith("https://app.ticketmaster.com/"));
    expect(apiHosts).toHaveLength(1);
    expect(result.batches.some((b) => b.sourceKey === "ticketmaster-atl")).toBe(false);
  });

  it("turns each discovered source's batch into a lifecycle result (migration 46)", () => {
    const C1 = "aaaaaaaa-1111-4111-8111-111111111111";
    const C2 = "bbbbbbbb-2222-4222-8222-222222222222";
    const C3 = "cccccccc-3333-4333-8333-333333333333";
    const C4 = "dddddddd-4444-4444-8444-444444444444";
    const item = (lat: number | null, lng: number | null) =>
      ({ lat, lng }) as unknown as ImportItem;
    const batch = (
      key: string,
      items: ImportItem[],
      errors: Record<string, number> = {},
      complete = true,
    ) => ({ sourceKey: key, items, errors, complete }) as unknown as SourceBatch;
    const entry = (candidate: string, seed: string, region = ID_ATL) => ({
      region_id: region,
      candidate_id: candidate,
      status: "probation",
      seed: { id: seed },
    });
    const results = sourceResults(
      {
        sources: [
          entry(C1, "disc-a"),
          entry(C2, "disc-b"),
          entry(C3, "disc-c"),
          entry(C4, "disc-d"),
          entry(C4, "disc-d"),
          entry("not-a-uuid", "disc-e"),
          entry(C1, "disc-f", ID_LEIPZIG),
          entry(C1, "disc-missing"),
        ],
      },
      [collectorAtl],
      [
        batch("disc-a", [item(33.75, -84.39), item(51.3, 12.4), item(null, null)], {
          http_error: 1,
        }),
        batch("disc-b", [item(51.3, 12.4)]),
        batch("disc-c", [], { robots_disallowed: 1 }),
        batch("disc-d", [], { "not_a_feed:html": 2 }, false),
        batch("disc-e", [item(33.75, -84.39)]),
        batch("disc-f", [item(33.75, -84.39)]),
      ],
    );
    expect(results).toEqual([
      // The item without a point counts as inside (it passed the run's region filter).
      { candidate_id: C1, outcome: "ok", items: 3, in_region: 2, errors: 1, complete: true },
      { candidate_id: C2, outcome: "empty", items: 1, in_region: 0, errors: 0, complete: true },
      { candidate_id: C3, outcome: "robots", items: 0, in_region: 0, errors: 1, complete: true },
      { candidate_id: C4, outcome: "no_feed", items: 0, in_region: 0, errors: 2, complete: false },
    ]);
    expect(sourceResults({}, [collectorAtl], [])).toEqual([]);
    // A clear no ends a source at once: a disallow, noindex, a rights reservation, a sign-in page.
    // One refused or unreadable night does not: it is an error run, and the database pauses the
    // source after three in a row (Dec 9: two city calendars were lost for 30 days to one lost
    // robots.txt request; Dec 24: five sites refused one machine).
    const one = (errors: Record<string, number>, own: Partial<SourceBatch> = {}) =>
      sourceResults(
        { sources: [entry(C1, "disc-a")] },
        [collectorAtl],
        [{ ...batch("disc-a", [], errors), ...own }],
      )[0]?.outcome;
    expect(one({ robots_disallowed: 1 })).toBe("robots");
    expect(one({ tdm_reserved: 1 })).toBe("robots");
    expect(one({ noindex: 1 }, { noindex: true })).toBe("noindex");
    // An export, a side feed or an event page that says noindex was only skipped.
    expect(one({ noindex: 2 })).toBe("empty");
    expect(one({ noindex: 1, timeout: 1 })).toBe("error");
    expect(one({ login_page: 1 })).toBe("blocked");
    expect(one({ eu_aggregator: 1 })).toBe("blocked");
    expect(one({ "auth_required:403": 1 })).toBe("error");
    expect(one({ auth_required: 2 })).toBe("error");
    expect(one({ robots_unavailable: 1 })).toBe("error");
    expect(one({ tdm_unavailable: 1 })).toBe("error");
    expect(one({ http_error: 1 })).toBe("error");
    // A clear no wins over a failure in the same run.
    expect(one({ robots_unavailable: 1, robots_disallowed: 1 })).toBe("robots");
    expect(one({ auth_required: 1, noindex: 1 }, { noindex: true })).toBe("noindex");
    // A sample of listing views is a whole read for the lifecycle unless a fetch left a gap.
    const sampled = (gap: boolean) =>
      ({
        sourceKey: "disc-a",
        items: [item(33.75, -84.39)],
        errors: {},
        complete: false,
        sampled: true,
        ...(gap ? { gap: true } : {}),
      }) as unknown as SourceBatch;
    expect(
      sourceResults({ sources: [entry(C1, "disc-a")] }, [collectorAtl], [sampled(false)])[0]
        ?.complete,
    ).toBe(true);
    expect(
      sourceResults({ sources: [entry(C1, "disc-a")] }, [collectorAtl], [sampled(true)])[0]
        ?.complete,
    ).toBe(false);
  });

  it("posts discovered source results in chunks and sums the counts", async () => {
    const bodies: unknown[] = [];
    const f = (async (_url: string, init: RequestInit = {}) => {
      bodies.push(JSON.parse(init.body as string));
      return new Response(JSON.stringify({ recorded: 2, probation: 1, repeat: 0 }));
    }) as typeof fetch;
    const r = {
      candidate_id: "aaaaaaaa-1111-4111-8111-111111111111",
      outcome: "ok" as const,
      items: 1,
      in_region: 1,
      errors: 0,
      complete: true,
    };
    const out = await recordSources(
      { baseUrl: BASE, secret: SECRET, fetch: f, runId: "gh-2-1" },
      Array.from({ length: 501 }, () => r),
    );
    expect(bodies).toHaveLength(2);
    expect((bodies[0] as { run_id: string; results: unknown[] }).results).toHaveLength(500);
    expect((bodies[1] as { run_id: string }).run_id).toBe("gh-2-1");
    expect(out).toEqual({ recorded: 4, probation: 2, repeat: 0 });
    const bad = (async () => new Response("{}", { status: 400 })) as typeof fetch;
    await expect(
      recordSources({ baseUrl: BASE, secret: SECRET, fetch: bad, runId: "r" }, [r]),
    ).rejects.toThrow(/sources\/record failed: 400/);
  });
});

// Collector completion 2.4 and 2.6.
describe("organizer-connected feeds and run records", () => {
  const region = {
    id: "11111111-2222-4333-8444-555555555555",
    label: "R",
    lat: 51.0,
    lng: -114.1,
    radiusKm: 25,
    collector: true,
  };
  const entry = {
    region_id: region.id,
    candidate_id: null,
    status: "organizer",
    seed: {
      id: "org-0123456789ab",
      kind: "ics",
      url: "https://cal.example.org/feed.ics",
      name: "Feed",
      attribution: "Listed by the organizer (example.org).",
      enabled: true,
      verified: true,
      imagesLicensed: true,
    },
  };
  it("runs connected feeds as seeds of their region, with no discovery lifecycle", () => {
    const { cities, dropped } = discoveredCities({ sources: [entry] }, [region]);
    expect(dropped).toBe(0);
    expect(cities[0]?.seeds.map((s) => s.id)).toEqual(["org-0123456789ab"]);
    expect(cities[0]?.seeds[0]?.imagesLicensed).toBe(true);
    const batch = {
      sourceKey: "org-0123456789ab",
      sourceName: "Feed",
      attribution: "x",
      regionId: region.id,
      items: [],
      skipped: {},
      complete: true,
      source: {} as never,
    };
    expect(sourceResults({ sources: [entry] }, [region], [batch])).toEqual([]);
  });

  const svc = (status: number, seen: { path: string; body: unknown }[]) => ({
    baseUrl: "https://x.supabase.co/functions/v1/collector",
    secret: "s".repeat(64),
    fetch: (async (url: string, init?: RequestInit) => {
      seen.push({ path: new URL(url).pathname, body: JSON.parse(String(init?.body ?? "null")) });
      return new Response(JSON.stringify({ recorded: true }), { status });
    }) as typeof fetch,
  });

  it("posts the run with counts only; a 404 from an older function is ignored", async () => {
    const seen: { path: string; body: unknown }[] = [];
    const stats = flatCounts({
      sources: 3,
      items: 12,
      mode: "regions",
      skipped: { age_21: 1 },
      perSource: [{ source: "x" }],
    });
    expect(stats).toEqual({ sources: 3, items: 12, skipped_age_21: 1 });
    expect(
      await recordRun(svc(200, seen), { job: "ingest", run_id: "gh-1-1", outcome: "ok", stats }),
    ).toEqual({ recorded: true, status: 200 });
    expect(seen[0]).toEqual({
      path: "/functions/v1/collector/runs/record",
      body: { job: "ingest", run_id: "gh-1-1", outcome: "ok", stats },
    });
    expect(
      await recordRun(svc(404, []), { job: "verify", run_id: "gh-1-1", outcome: "failed" }),
    ).toEqual({ recorded: false, status: 404 });
    await expect(
      recordRun(svc(500, []), { job: "verify", run_id: "gh-1-1", outcome: "ok" }),
    ).rejects.toThrow(/500/);
  });
});
