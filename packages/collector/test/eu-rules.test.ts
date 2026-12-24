// EU findings (Dec 17 2026), conditions 1, 3, 4 and 5, and the gate that keeps automatic EU
// discovery off. Condition 2 (TDM reservations) is test/eu-tdm.test.ts.
import { readdirSync, readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { collect } from "../src/collect.ts";
import { loadDiscoveryConfig } from "../src/discovery/config.ts";
import { hostInEu, listedZones, regionInEu } from "../src/discovery/eu.ts";
import { probe } from "../src/discovery/probe.ts";
import { PoliteFetcher } from "../src/net/fetcher.ts";
import { EU_EXCERPT_MAX, EXCERPT_MAX, normalize, type NormalizeContext } from "../src/normalize.ts";
import { jsonLdEvents } from "../src/parse/schema.ts";
import { parseIcs } from "../src/parse/ics.ts";
import { Denylist } from "../src/policy/denylist.ts";
import {
  aggregatorHost,
  aggregatorPageType,
  EU_POLICY_PATH,
  euPolicy,
  euRulesFor,
  firstPartyVerdict,
  isOwnName,
  parseEuPolicy,
} from "../src/policy/eu.ts";
import { sourceResults } from "../src/regions.ts";
import type { CityFile, ImportItem, RawEvent, Region, Seed, SourceBatch } from "../src/types.ts";
import { scrubContacts } from "../src/util/text.ts";
import { ATL, fakeClock, fakeTransport, NOW, type FakeResponse } from "./helpers.ts";

const LEIPZIG: Region = {
  id: "lej",
  label: "Leipzig",
  lat: 51.34,
  lng: 12.37,
  radiusKm: 25,
  timezone: "Europe/Berlin",
};
const countries = euPolicy().countries;

function raw(over: Partial<RawEvent> = {}): RawEvent {
  return {
    lane: "page",
    uid: "u1",
    title: "Lesung im Saal",
    description: "Eine Lesung.",
    url: "https://venue.example.de/e/1",
    start: "2026-11-10T18:00:00Z",
    end: null,
    location: "Moritzbastei",
    lat: null,
    lng: null,
    sourceUrl: "https://venue.example.de/programm",
    ...over,
  };
}
const ok = (r: ReturnType<typeof normalize>): ImportItem => {
  if (!r.ok) throw new Error(r.reason);
  return r.item;
};
const usCtx: NormalizeContext = { region: ATL, attribution: "Listed from a test calendar." };
const euCtx: NormalizeContext = {
  region: LEIPZIG,
  attribution: "Events from moritzbastei.de",
  eu: true,
  site: { host: "www.moritzbastei.de", name: "Moritzbastei" },
};

describe("where the EU rules apply", () => {
  it("the EU, the EEA and the UK, by the policy's own list and not the gate's", () => {
    // Opening discovery for one country (a shorter euGate list) must leave its rules in force.
    expect(new Set(countries).size).toBe(31);
    for (const c of loadDiscoveryConfig().euGate.countries) expect(countries).toContain(c);
    const zones = new Set(Object.values(listedZones()));
    for (const c of countries) expect(zones.has(c)).toBe(true);
    const text = readFileSync(EU_POLICY_PATH, "utf8");
    expect(parseEuPolicy(text).countries).toEqual(countries);
    const data = JSON.parse(text) as Record<string, unknown>;
    for (const bad of [undefined, [], ["Germany"], "DE"])
      expect(() => parseEuPolicy(JSON.stringify({ ...data, countries: bad }))).toThrow(/countries/);
  });
  it("regions in the EU, the EEA and the UK, and regions that reach them", () => {
    expect(regionInEu(LEIPZIG, countries)).toBe(true);
    expect(regionInEu(ATL, countries)).toBe(false);
    expect(
      regionInEu({ lat: 51.5, lng: -0.12, radiusKm: 25, timezone: "Europe/London" }, countries),
    ).toBe(true);
    // Basel is in Europe/Zurich, but a 25 km circle reaches Germany and France.
    expect(
      regionInEu({ lat: 47.56, lng: 7.59, radiusKm: 25, timezone: "Europe/Zurich" }, countries),
    ).toBe(true);
    // Central Zurich with a small circle stays outside.
    expect(
      regionInEu({ lat: 47.37, lng: 8.54, radiusKm: 5, timezone: "Europe/Zurich" }, countries),
    ).toBe(false);
    // No stored zone: read from the point.
    expect(regionInEu({ lat: 52.52, lng: 13.4, radiusKm: 25 }, countries)).toBe(true);
  });
  it("hosts under an EU, EEA or UK country domain or .eu, in any region", () => {
    expect(hostInEu("www.moritzbastei.de", countries)).toBe(true);
    expect(hostInEu("example.co.uk", countries)).toBe(true);
    expect(hostInEu("example.eu", countries)).toBe(true);
    expect(hostInEu("example.com", countries)).toBe(false);
    expect(euRulesFor(ATL, "https://club.example.fr/agenda")).toBe(true);
    expect(euRulesFor(ATL, "https://atlantabg.org/events/")).toBe(false);
  });
});

describe("EU discovery stays off", () => {
  it("the code gate is on in discovery.json", () => {
    expect(loadDiscoveryConfig().euGate.enabled).toBe(true);
  });
  it("no migration switches meta.eu_discovery on", () => {
    const dir = new URL("../../../supabase/migrations/", import.meta.url);
    const sql = readdirSync(dir)
      .filter((f) => f.endsWith(".sql"))
      .map((f) => readFileSync(new URL(f, dir), "utf8"))
      .join("\n");
    expect(sql).toMatch(/\('eu_discovery', 'off'\)/);
    expect(sql).not.toMatch(/\('eu_discovery',\s*'on'\)/);
    expect(sql).not.toMatch(/set value\s*=\s*'on'\s+where key\s*=\s*'eu_discovery'/i);
  });
});

describe("condition 1: first party only", () => {
  it("known aggregators by host: resellers, portals, tourism boards, newspapers", () => {
    expect(aggregatorHost("www.eventim.de")).toMatch(/reseller/);
    expect(aggregatorHost("shop.reservix.de")).toMatch(/reseller/);
    expect(aggregatorHost("www.leipziger-zeitung.de")).toMatch(/newspaper/);
    expect(aggregatorHost("www.visitleipzig.com")).toMatch(/tourism/);
    expect(aggregatorHost("leipzig.travel")).toMatch(/tourism/);
    expect(aggregatorHost("www.ticketshop-sachsen.de")).toMatch(/ticket/);
    expect(aggregatorHost("www.veranstaltungskalender-leipzig.de")).toMatch(/portal/);
    expect(aggregatorHost("www.moritzbastei.de")).toBeNull();
    expect(aggregatorHost("stadtbibliothek.leipzig.de")).toBeNull();
    // "visit" alone in a short label is not the visit<place> pattern.
    expect(aggregatorHost("visits.example.de")).toBeNull();
  });

  it("news and tourism page types", () => {
    expect(aggregatorPageType(["WebSite", "NewsMediaOrganization"])).toBe("NewsMediaOrganization");
    expect(aggregatorPageType(["https://schema.org/TouristInformationCenter"])).toBeTruthy();
    expect(aggregatorPageType(["Event", "MusicVenue", "Organization"])).toBeNull();
  });

  const site = { host: "www.moritzbastei.de", name: "Moritzbastei" };
  const it_ = (location: string, host_org: string | null = null) => ({ location, host_org });

  it("passes a venue's own calendar (its name, rooms, or no place at all)", () => {
    const v = firstPartyVerdict(
      [
        it_("Moritzbastei, Kurt-Masur-Platz 1"),
        it_("Moritzbastei – Fuchsbau"),
        it_(""),
        it_("moritzbastei"),
        it_("Online"),
      ],
      site,
    );
    expect(v.firstParty).toBe(true);
    expect(v.venueShare).toBe(1);
  });

  it("passes one organizer at many venues (a library system, a touring choir)", () => {
    const v = firstPartyVerdict(
      [
        it_("Stadtteilbibliothek Grünau", "Leipziger Städtische Bibliotheken"),
        it_("Stadtteilbibliothek Plagwitz", "Leipziger Städtische Bibliotheken"),
        it_("Stadtteilbibliothek Gohlis", "Leipziger Städtische Bibliotheken"),
        it_("Stadtteilbibliothek Reudnitz", "Leipziger Städtische Bibliotheken"),
        it_("Zentralbibliothek", "Leipziger Städtische Bibliotheken"),
      ],
      { host: "stadtbibliothek.leipzig.de", name: "Stadtbibliothek" },
    );
    expect(v.firstParty).toBe(true);
    expect(v.organizerShare).toBe(1);
  });

  it("rejects a list of many venues and organizers (a portal), under about 80%", () => {
    const v = firstPartyVerdict(
      [
        it_("Moritzbastei", "Moritzbastei"),
        it_("Moritzbastei", "Moritzbastei"),
        it_("Moritzbastei", "Moritzbastei"),
        it_("Gewandhaus", "Gewandhaus"),
        it_("Conne Island", "Conne Island e.V."),
      ],
      site,
    );
    expect(v.venueShare).toBe(0.6);
    expect(v.firstParty).toBe(false);
  });

  it("a portal without organizer data is judged by its venues alone", () => {
    const v = firstPartyVerdict(
      [it_("Gewandhaus"), it_("Oper Leipzig"), it_("Schauspiel Leipzig"), it_("Gewandhaus")],
      { host: "events.example.de", name: "Events" },
    );
    expect(v.organizerShare).toBe(0);
    expect(v.firstParty).toBe(false);
  });

  it("own names: the site label and the seed's name, at least 4 characters", () => {
    expect(isOwnName("Moritzbastei Leipzig", site)).toBe(true);
    expect(isOwnName("MORITZBASTEI", site)).toBe(true);
    expect(isOwnName("Gewandhaus", site)).toBe(false);
    expect(isOwnName("MB", site)).toBe(false);
  });
});

describe("condition 3: EU excerpt", () => {
  const long = "Wort ".repeat(120);
  it("160 characters in the EU, 280 in the US", () => {
    expect(EU_EXCERPT_MAX).toBe(160);
    expect(EXCERPT_MAX).toBe(280);
    const eu = ok(normalize(raw({ description: long }), euCtx)).description;
    const us = ok(normalize(raw({ description: long }), usCtx)).description;
    expect(eu.length).toBeLessThanOrEqual(160);
    expect(eu.length).toBeGreaterThan(140);
    expect(us.length).toBeLessThanOrEqual(280);
    expect(us.length).toBeGreaterThan(250);
  });
  it("nosnippet and max-snippet still win", () => {
    expect(ok(normalize(raw({ description: long }), { ...euCtx, snippetMax: 0 })).description).toBe(
      "",
    );
    expect(
      ok(normalize(raw({ description: long }), { ...euCtx, snippetMax: 100 })).description.length,
    ).toBeLessThanOrEqual(100);
    expect(
      ok(normalize(raw({ description: long }), { ...euCtx, snippetMax: 250 })).description.length,
    ).toBeLessThanOrEqual(160);
  });
});

describe("condition 4: no images from EU sources, nothing hotlinked", () => {
  const img = { imageUrl: "https://cdn.venue.example/poster.jpg" };
  it("an unlicensed source never gets a cover, in any region (pins the current behaviour)", () => {
    expect(ok(normalize(raw(img), usCtx)).cover_url).toBeNull();
    expect(ok(normalize(raw(img), euCtx)).cover_url).toBeNull();
  });
  it("an EU source gets none even when its seed says it licenses images", () => {
    expect(ok(normalize(raw(img), { ...euCtx, imagesLicensed: true })).cover_url).toBeNull();
    // Outside the EU a licensed source keeps its cover, as before.
    expect(ok(normalize(raw(img), { ...usCtx, imagesLicensed: true })).cover_url).toBe(
      img.imageUrl,
    );
  });
});

describe("condition 5: private people", () => {
  const ld = (organizer: unknown) =>
    jsonLdEvents(
      [
        JSON.stringify({
          "@context": "https://schema.org",
          "@type": "Event",
          name: "Yoga im Park",
          startDate: "2026-11-10T18:00:00+01:00",
          location: { "@type": "Place", name: "Clara-Zetkin-Park" },
          organizer,
        }),
      ],
      { pageUrl: "https://verein.example.de/termine" },
    )[0]!;

  it("a schema.org Person organizer is dropped in every region", () => {
    const r = ld({ "@type": "Person", name: "Anna Beispiel" });
    expect(r.hostKind).toBe("person");
    expect(ok(normalize(r, usCtx)).host_org).toBeNull();
    expect(ok(normalize(r, euCtx)).host_org).toBeNull();
  });

  it("an organization stays", () => {
    const r = ld({ "@type": "Organization", name: "Yogaverein Leipzig e.V." });
    expect(r.hostKind).toBe("org");
    expect(ok(normalize(r, euCtx)).host_org).toBe("Yogaverein Leipzig e.V.");
  });

  const ics = (cn: string) =>
    parseIcs(
      [
        "BEGIN:VCALENDAR",
        "BEGIN:VEVENT",
        "UID:a1",
        "DTSTART:20261110T180000Z",
        "SUMMARY:Konzert",
        "URL:https://www.moritzbastei.de/e/1",
        `ORGANIZER;CN="${cn}":mailto:someone@example.de`,
        "END:VEVENT",
        "END:VCALENDAR",
      ].join("\r\n"),
      {
        sourceUrl: "https://www.moritzbastei.de/cal.ics",
        defaultZone: "Europe/Berlin",
        windowStart: NOW,
        windowEnd: new Date(NOW.getTime() + 60 * 86_400_000),
      },
    )[0]!;

  it("an ICS organizer that is not the site's own name is dropped in the EU", () => {
    const r = ics("Max Mustermann");
    expect(ok(normalize(r, euCtx)).host_org).toBeNull();
    // The US keeps it, as before.
    expect(ok(normalize(r, usCtx)).host_org).toBe("Max Mustermann");
  });

  it("an ICS organizer with the site's own name stays", () => {
    expect(ok(normalize(ics("Moritzbastei Leipzig"), euCtx)).host_org).toBe("Moritzbastei Leipzig");
  });

  it("an organizer that is only an address or a number is not a name", () => {
    expect(ok(normalize(ics("events@moritzbastei.de"), usCtx)).host_org).toBeNull();
  });

  it("emails and phone numbers are scrubbed from excerpts, in every region", () => {
    const d =
      "Anmeldung: info@verein-leipzig.de oder Tel. 0341 123 4567. Eintritt 5 €, 04.11.2026, 19:30 Uhr.";
    for (const ctx of [usCtx, euCtx]) {
      const out = ok(normalize(raw({ description: d }), ctx)).description;
      expect(out).not.toMatch(/@|0341|4567/);
      expect(out).toContain("04.11.2026");
      expect(out).toContain("19:30");
    }
  });

  it("scrubs the usual spellings and keeps dates, times, prices and years", () => {
    const cases: [string, RegExp][] = [
      ["Questions? Email jane.doe@gmail.com or call (404) 555-0123.", /jane|555/],
      ["Kontakt: max [at] verein [dot] de, Telefon: +49 (0)341 / 98 76 54", /max|verein|98 76/],
      ["Ruf an: 030/1234567 - WhatsApp +44 7700 900123", /1234567|7700/],
      ["RSVP 404.555.0199 or mailto:events@club.example", /555|events@/],
    ];
    for (const [text, gone] of cases) expect(scrubContacts(text)).not.toMatch(gone);
    const keep =
      "Am 04.11.2026 von 10:00 bis 12:00 Uhr, Eintritt 5 €, 1,000 people, 12345 Leipzig, 2026-11-04";
    expect(scrubContacts(keep)).toBe(keep);
  });

  it("leaves ordinary event texts exactly as they are", () => {
    for (const text of [
      "Jazz @ Eddies. Doors at 8, show at 9.",
      "Yoga @ 7.15 with Anna. Bring a mat.",
      "Trivia night @ The Local. No cover",
      "Meet @ noon by the fountain, or call it a day at 5.",
      "Saxophone 2026 2027 season opener",
      "Mobile 2026/2027 exhibition",
      "Phone 2026-2027 programme",
      "Open 0900-1700, last entry 1630",
      "Season 2026-11-04 to 2027-01-10, rooms 101 and 102",
      "A telephone museum tour. Contact juggling workshop. Mail art for beginners.",
      "$15 / $20 at the door, 1,000 seats, 30305 Atlanta",
    ])
      expect(scrubContacts(text), text).toBe(text);
  });

  it("a date, a time or a price next to a phone number or an address stays whole", () => {
    const contacts = [
      "0151/2345678",
      "030/123 45 67",
      "Tel.: 030 1234567",
      "+49 (0)30 123 45 67",
      "0049 30 1234567",
      "+44 20 7946 0958",
      "+353 1 234 5678",
      "+1 404 555 0123",
      "(678) 555-0199",
      "+33 1.23.45.67.89",
      "01 23 45 67 89",
      "info@example.org",
    ];
    const kept = [
      "12.11.2026",
      "12.11.",
      "12/5/26",
      "2026-12-05",
      "7:30",
      "10:00-12:00",
      "19.30 Uhr",
      "20 Uhr",
      "5-7 pm",
      "8 p.m.",
      "0900-1700",
      "2026/27",
      "24. Dezember",
      "15 €",
      "15,50 €",
      "€15",
      "$15",
      "Room 101",
    ];
    const letters = (s: string) => s.replace(/[^\p{L}\d@]/gu, "");
    for (const c of contacts)
      for (const k of kept)
        for (const text of [`Info ${c} ${k} Doors`, `Info ${k} ${c} Doors`])
          expect(letters(scrubContacts(text)), text).toBe(letters(`Info ${k} Doors`));
  });

  it("the character that stands for a date while numbers are looked for cannot be sent in", () => {
    expect(scrubContacts("Doors \uE000 7:30 030 1234567 \uE000 9 pm")).toBe("Doors 7:30 9 pm");
  });

  it("removes what stands after a label, and the label with it", () => {
    const cases: [string, string][] = [
      ["Tickets at the door. Tel. 0341 1234567", "Tickets at the door."],
      ["Write to anna @ verein-leipzig.de. Free entry.", "Write to. Free entry."],
      ["Info: jo.b(at)club(dot)example. Free entry.", "Info. Free entry."],
      ["Mobile: 404 555 0123. Free entry.", ". Free entry."],
    ];
    for (const [text, gone] of cases) {
      const out = scrubContacts(text);
      expect(out, text).not.toMatch(/@|\(at\)|verein|club|0123|1234567/);
      if (!gone.startsWith(".")) expect(out).toBe(gone);
      if (text.includes("Free entry")) expect(out).toContain("Free entry.");
    }
  });
});

// ---------------------------------------------------------------------------------------------
// collect(): the rules in a run.

const ical = (events: { uid: string; loc: string; org?: string; desc?: string }[]) =>
  [
    "BEGIN:VCALENDAR",
    "VERSION:2.0",
    ...events.flatMap((e, i) => [
      "BEGIN:VEVENT",
      `UID:${e.uid}`,
      `DTSTART:202611${String(10 + i).padStart(2, "0")}T180000Z`,
      `SUMMARY:Abend ${i + 1}`,
      `LOCATION:${e.loc}`,
      `URL:https://www.moritzbastei.de/e/${i}`,
      ...(e.org ? [`ORGANIZER;CN="${e.org}":mailto:info@example.de`] : []),
      ...(e.desc ? [`DESCRIPTION:${e.desc}`] : []),
      "END:VEVENT",
    ]),
    "END:VCALENDAR",
  ].join("\r\n");

const ICS = { "content-type": "text/calendar" };
const OWN = ical([
  { uid: "o1", loc: "Moritzbastei", desc: "Live. Karten: tickets@moritzbastei.de" },
  { uid: "o2", loc: "Moritzbastei\\, Fuchsbau" },
  { uid: "o3", loc: "" },
]);
const PORTAL = ical([
  { uid: "p1", loc: "Gewandhaus" },
  { uid: "p2", loc: "Oper Leipzig" },
  { uid: "p3", loc: "Conne Island" },
  { uid: "p4", loc: "Werk 2" },
]);

function seed(id: string, url: string, kind: Seed["kind"] = "ics"): Seed {
  return {
    id,
    kind,
    url,
    name: "Moritzbastei",
    attribution: "Events from a test calendar (test).",
  };
}

async function run(region: Region, seeds: Seed[], routes: Record<string, FakeResponse>) {
  const c = fakeClock();
  const { transport, log } = fakeTransport(routes, c.clock);
  const fetcher = new PoliteFetcher({
    denylist: Denylist.load(),
    transport,
    now: c.now,
    sleep: c.sleep,
  });
  const city: CityFile = { region, seeds };
  const result = await collect({
    regions: [region],
    cities: [city],
    fetcher,
    now: NOW,
    adapters: [],
  });
  return { result, log };
}

const robots = (host: string, body = "User-agent: *\nAllow: /\n") => ({
  [`https://${host}/robots.txt`]: { body },
});

describe("collect(): EU rules in a run", () => {
  it("keeps a first-party EU calendar, with short scrubbed excerpts and no cover", async () => {
    const { result, log } = await run(
      LEIPZIG,
      [seed("disc-aaaaaaaaaaaa", "https://www.moritzbastei.de/cal.ics")],
      {
        ...robots("www.moritzbastei.de"),
        "https://www.moritzbastei.de/cal.ics": { body: OWN, headers: ICS },
      },
    );
    const b = result.batches[0]!;
    expect(b.items).toHaveLength(3);
    expect(b.items[0]!.description).not.toMatch(/@/);
    expect(b.source.images_licensed).toBe(false);
    // The TDM files were read (EU, lane 2).
    const paths = log.map((l) => new URL(l.url).pathname);
    expect(paths).toContain("/.well-known/tdmrep.json");
    expect(paths).toContain("/ai.txt");
  });

  it("drops a whole EU batch whose items are at many venues (eu_aggregator)", async () => {
    const { result } = await run(
      LEIPZIG,
      [seed("disc-bbbbbbbbbbbb", "https://kultur.example.de/cal.ics")],
      {
        ...robots("kultur.example.de"),
        "https://kultur.example.de/cal.ics": { body: PORTAL, headers: ICS },
      },
    );
    const b = result.batches[0]!;
    expect(b.items).toHaveLength(0);
    expect(b.errors).toMatchObject({ eu_aggregator: 1 });
    expect(b.skipped).toMatchObject({ eu_not_first_party: 4 });
    // Its ids are not sent as seen: what it gave before is cancelled like any unlisted item.
    expect(b.seen).toEqual([]);
  });

  it("the same feed in Atlanta (a .com host) is read as before", async () => {
    const { result, log } = await run(
      ATL,
      [seed("disc-cccccccccccc", "https://kultur.example.com/cal.ics")],
      {
        ...robots("kultur.example.com"),
        "https://kultur.example.com/cal.ics": { body: PORTAL, headers: ICS },
      },
    );
    expect(result.batches[0]!.items).toHaveLength(4);
    expect(log.map((l) => new URL(l.url).pathname)).not.toContain("/ai.txt");
  });

  it("an organizer-connected EU feed is the organizer's own: no first-party or TDM rule", async () => {
    const { result, log } = await run(
      LEIPZIG,
      [seed("org-0123456789ab", "https://kultur.example.de/cal.ics")],
      {
        ...robots("kultur.example.de"),
        "https://kultur.example.de/cal.ics": { body: PORTAL, headers: ICS },
      },
    );
    expect(result.batches[0]!.items).toHaveLength(4);
    expect(log.map((l) => new URL(l.url).pathname)).not.toContain("/ai.txt");
  });

  it("never requests a known aggregator host in the EU", async () => {
    const { result, log } = await run(
      LEIPZIG,
      [seed("disc-dddddddddddd", "https://www.eventim.de/city/leipzig", "page")],
      {},
    );
    expect(log).toHaveLength(0);
    expect(result.batches[0]!.errors).toMatchObject({ eu_aggregator: 1 });
  });

  it("skips a page with the tdm-reservation meta tag, and a news portal's page", async () => {
    const event = JSON.stringify({
      "@context": "https://schema.org",
      "@type": "Event",
      name: "Lesung",
      startDate: "2026-11-10T18:00:00+01:00",
      location: { "@type": "Place", name: "Moritzbastei" },
    });
    const pageWith = (head: string, extra = "") => ({
      body: `<html><head>${head}<script type="application/ld+json">${event}</script>${extra}</head><body></body></html>`,
      headers: { "content-type": "text/html" },
    });
    const tdm = await run(
      LEIPZIG,
      [seed("disc-eeeeeeeeeeee", "https://a.example.de/termine", "page")],
      {
        ...robots("a.example.de"),
        "https://a.example.de/termine": pageWith('<meta name="tdm-reservation" content="1">'),
      },
    );
    expect(tdm.result.batches[0]!.items).toHaveLength(0);
    expect(tdm.result.batches[0]!.errors).toMatchObject({ tdm_reserved: 1 });
    const news = await run(
      LEIPZIG,
      [seed("disc-ffffffffffff", "https://b.example.de/termine", "page")],
      {
        ...robots("b.example.de"),
        "https://b.example.de/termine": pageWith(
          "",
          `<script type="application/ld+json">{"@type":"NewsMediaOrganization","name":"B"}</script>`,
        ),
      },
    );
    expect(news.result.batches[0]!.items).toHaveLength(0);
    expect(news.result.batches[0]!.errors).toMatchObject({ eu_aggregator: 1 });
  });

  it("the lifecycle reads a TDM reservation as robots and an aggregator as blocked", () => {
    const C1 = "aaaaaaaa-1111-4111-8111-111111111111";
    const C2 = "bbbbbbbb-2222-4222-8222-222222222222";
    const lej = { ...LEIPZIG, id: "lej-region", collector: true };
    const batch = (key: string, errors: Record<string, number>) =>
      ({ sourceKey: key, items: [], errors, complete: true }) as unknown as SourceBatch;
    const entry = (c: string, s: string) => ({
      region_id: "lej-region",
      candidate_id: c,
      seed: { id: s },
    });
    const out = sourceResults(
      { sources: [entry(C1, "disc-a"), entry(C2, "disc-b")] },
      [lej],
      [batch("disc-a", { tdm_reserved: 1 }), batch("disc-b", { eu_aggregator: 1 })],
    );
    expect(out.map((r) => r.outcome)).toEqual(["robots", "blocked"]);
  });
});

describe("probe(): EU candidates", () => {
  const ctx = (routes: Record<string, FakeResponse>) => {
    const c = fakeClock();
    const { transport, log } = fakeTransport(routes, c.clock);
    const fetcher = new PoliteFetcher({
      denylist: Denylist.load(),
      transport,
      now: c.now,
      sleep: c.sleep,
    });
    return { ctx: { fetcher, region: LEIPZIG, now: NOW }, log };
  };

  it("answers blocked for a known aggregator without a request", async () => {
    const { ctx: c, log } = ctx({});
    const r = await probe(
      { url: "https://www.reservix.de/", host: "reservix.de", origin: "osm" },
      c,
    );
    expect(r.outcome).toBe("blocked");
    expect(r.notes).toContain("eu_aggregator host");
    expect(log).toHaveLength(0);
  });

  it("answers robots when the homepage reserves TDM", async () => {
    const { ctx: c } = ctx({
      ...robots("www.club.example.de"),
      "https://www.club.example.de/": {
        body: '<html><head><meta name="tdm-reservation" content="1"></head></html>',
        headers: { "content-type": "text/html" },
      },
    });
    const r = await probe(
      { url: "https://www.club.example.de/", host: "club.example.de", origin: "osm" },
      c,
    );
    expect(r.outcome).toBe("robots");
    expect(r.requests).toBeLessThanOrEqual(8);
  });

  it("answers robots when tdmrep.json reserves the site", async () => {
    const { ctx: c } = ctx({
      ...robots("www.club.example.de"),
      "https://www.club.example.de/.well-known/tdmrep.json": {
        body: '[{"location":"/*","tdm-reservation":1}]',
        headers: { "content-type": "application/json" },
      },
    });
    const r = await probe(
      { url: "https://www.club.example.de/", host: "club.example.de", origin: "osm" },
      c,
    );
    expect(r.outcome).toBe("robots");
  });
});
