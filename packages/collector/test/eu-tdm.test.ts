// EU findings, condition 2: text and data mining reservations beyond robots.txt (TDMRep header,
// meta and /.well-known/tdmrep.json; ai.txt; robots.txt groups of data-mining crawlers;
// Content-Signal search=no; noai), honoured for EU sources only and failing closed.
import { describe, expect, it } from "vitest";
import { PoliteFetcher } from "../src/net/fetcher.ts";
import { Denylist } from "../src/policy/denylist.ts";
import { BOT_TOKEN, parseRobots } from "../src/policy/robots.ts";
import {
  parseAiTxt,
  parseTdmRep,
  robotsTdm,
  TDM_OWN_TOKEN,
  tdmHeaderReserved,
  tdmMetaReserved,
  tdmRepReserved,
} from "../src/policy/tdm.ts";
import { fakeClock, fakeTransport, type FakeResponse } from "./helpers.ts";

const PAGE = "https://venue.example.de/veranstaltungen/";
const page = (headers: Record<string, string> = {}): FakeResponse => ({
  body: "<html><body>Programm</body></html>",
  headers: { "content-type": "text/html", ...headers },
});

function fetcherFor(routes: Record<string, FakeResponse>) {
  const c = fakeClock();
  const { transport, log } = fakeTransport(routes, c.clock);
  const fetcher = new PoliteFetcher({
    denylist: Denylist.load(),
    transport,
    now: c.now,
    sleep: c.sleep,
  });
  return { fetcher, log };
}

describe("TDMRep", () => {
  it("parses tdmrep.json and matches locations (any matching reservation counts)", () => {
    const rules = parseTdmRep(
      JSON.stringify([
        { location: "/news/*", "tdm-reservation": 1, "tdm-policy": "https://x.example/p" },
        { location: "/*", "tdm-reservation": 0 },
      ]),
    )!;
    expect(rules).toHaveLength(2);
    expect(tdmRepReserved(rules, "https://a.example/news/today")).toBe(true);
    expect(tdmRepReserved(rules, "https://a.example/events/")).toBe(false);
    expect(tdmRepReserved(parseTdmRep('[{"location":"/","tdm-reservation":1}]')!, PAGE)).toBe(true);
  });

  it("reads a body that is not a TDMRep document as no file", () => {
    expect(parseTdmRep("<html>Not found</html>")).toBeNull();
    expect(parseTdmRep('{"location":"/"}')).toBeNull();
  });

  it("the header and the meta tag", () => {
    expect(tdmHeaderReserved({ tdmReservation: "1", xRobotsTag: null })).toBe(true);
    expect(tdmHeaderReserved({ tdmReservation: "0", xRobotsTag: null })).toBe(false);
    expect(tdmMetaReserved([{ name: "tdm-reservation", content: "1" }])).toBe(true);
    expect(tdmMetaReserved([{ name: "TDM-Reservation", content: " 1 " }])).toBe(true);
    expect(tdmMetaReserved([{ name: "tdm-reservation", content: "0" }])).toBe(false);
  });
});

describe("noai", () => {
  it("in X-Robots-Tag, for us or every bot, not for another bot", () => {
    expect(tdmHeaderReserved({ tdmReservation: null, xRobotsTag: "noai, noimageai" })).toBe(true);
    expect(tdmHeaderReserved({ tdmReservation: null, xRobotsTag: "activityplanetbot: noai" })).toBe(
      true,
    );
    expect(tdmHeaderReserved({ tdmReservation: null, xRobotsTag: "otherbot: noai" })).toBe(false);
    expect(tdmHeaderReserved({ tdmReservation: null, xRobotsTag: "noindex" })).toBe(false);
  });
  it("in a robots meta tag", () => {
    expect(tdmMetaReserved([{ name: "robots", content: "index, noai" }])).toBe(true);
    expect(tdmMetaReserved([{ name: "googlebot", content: "noai" }])).toBe(false);
  });
});

describe("ai.txt", () => {
  it("a whole-site or text-file Disallow reserves every page", () => {
    expect(parseAiTxt("User-Agent: *\nDisallow: /\n")(PAGE)).toBe(true);
    expect(parseAiTxt("User-Agent: *\nDisallow: *.html\n")(PAGE)).toBe(true);
    expect(parseAiTxt("User-Agent: *\nDisallow: *.txt\nDisallow: *.ics\n")(PAGE)).toBe(true);
  });
  it("image-only rules and other paths leave the page free", () => {
    const f = parseAiTxt("User-Agent: *\nDisallow: *.jpg\nDisallow: *.png\nAllow: /\n");
    expect(f(PAGE)).toBe(false);
    const g = parseAiTxt("User-Agent: *\nDisallow: /intern/\n");
    expect(g(PAGE)).toBe(false);
    expect(g("https://venue.example.de/intern/x")).toBe(true);
  });
});

describe("robots.txt groups of data-mining crawlers", () => {
  it("a Disallow for GPTBot or CCBot reserves TDM though our group allows us", () => {
    const text = "User-agent: *\nAllow: /\n\nUser-agent: GPTBot\nUser-agent: CCBot\nDisallow: /\n";
    const r = parseRobots(text);
    expect(r.isAllowed(PAGE)).toBe(true);
    expect(r.tdmReserved?.(PAGE)).toBe("gptbot");
    expect(robotsTdm("User-agent: Google-Extended\nDisallow: /veranstaltungen/\n")(PAGE)).toBe(
      "google-extended",
    );
  });
  it("search crawlers and narrow rules do not", () => {
    expect(robotsTdm("User-agent: Googlebot\nDisallow: /\n")(PAGE)).toBeNull();
    expect(robotsTdm("User-agent: GPTBot\nDisallow: /intern/\n")(PAGE)).toBeNull();
    expect(
      robotsTdm("User-agent: GPTBot\nDisallow: /\nAllow: /veranstaltungen/\n")(PAGE),
    ).toBeNull();
  });
  it("Content-Signal search=no reserves; ai-train=no alone does not", () => {
    expect(
      robotsTdm("User-agent: *\nContent-Signal: search=no, ai-train=no\nAllow: /\n")(PAGE),
    ).toBe("content-signal");
    expect(
      robotsTdm("User-agent: *\nContent-Signal: search=yes, ai-train=no\nAllow: /\n")(PAGE),
    ).toBeNull();
  });
  it("our own token is the robots.txt one", () => {
    expect(TDM_OWN_TOKEN).toBe(BOT_TOKEN);
  });
});

describe("fetcher: tdm option", () => {
  const ROBOTS = { "https://venue.example.de/robots.txt": { body: "User-agent: *\nAllow: /\n" } };

  it("refuses a page whose header reserves TDM, only for EU sources", async () => {
    const routes = { ...ROBOTS, [PAGE]: page({ "tdm-reservation": "1" }) };
    const { fetcher } = fetcherFor(routes);
    const eu = await fetcher.get(PAGE, { tdm: true });
    expect(eu.ok).toBe(false);
    expect(!eu.ok && eu.reason).toBe("tdm_reserved");
    const us = await fetcherFor(routes).fetcher.get(PAGE);
    expect(us.ok).toBe(true);
  });

  it("reads tdmrep.json and ai.txt once per host and obeys them", async () => {
    const { fetcher, log } = fetcherFor({
      ...ROBOTS,
      "https://venue.example.de/.well-known/tdmrep.json": {
        body: '[{"location":"/presse/*","tdm-reservation":1}]',
        headers: { "content-type": "application/json" },
      },
      "https://venue.example.de/ai.txt": { status: 404 },
      [PAGE]: page(),
      "https://venue.example.de/presse/a": page(),
    });
    expect((await fetcher.get(PAGE, { tdm: true })).ok).toBe(true);
    const r = await fetcher.get("https://venue.example.de/presse/a", { tdm: true });
    expect(!r.ok && r.reason).toBe("tdm_reserved");
    const paths = log.map((l) => new URL(l.url).pathname);
    expect(paths.filter((p) => p === "/.well-known/tdmrep.json")).toHaveLength(1);
    expect(paths.filter((p) => p === "/ai.txt")).toHaveLength(1);
    // The reserved page itself was never requested.
    expect(paths).not.toContain("/presse/a");
  });

  it("an ai.txt that disallows everything reserves the host", async () => {
    const { fetcher } = fetcherFor({
      ...ROBOTS,
      "https://venue.example.de/ai.txt": { body: "User-Agent: *\nDisallow: /\n" },
      [PAGE]: page(),
    });
    const r = await fetcher.get(PAGE, { tdm: true });
    expect(!r.ok && r.reason).toBe("tdm_reserved");
  });

  it("a robots.txt group for a data-mining crawler reserves the host", async () => {
    const { fetcher } = fetcherFor({
      "https://venue.example.de/robots.txt": {
        body: "User-agent: *\nAllow: /\n\nUser-agent: ClaudeBot\nDisallow: /\n",
      },
      [PAGE]: page(),
    });
    const r = await fetcher.get(PAGE, { tdm: true });
    expect(!r.ok && r.reason).toBe("tdm_reserved");
  });

  it("noai in X-Robots-Tag reserves the response", async () => {
    const { fetcher } = fetcherFor({ ...ROBOTS, [PAGE]: page({ "x-robots-tag": "noai" }) });
    const r = await fetcher.get(PAGE, { tdm: true });
    expect(!r.ok && r.reason).toBe("tdm_reserved");
  });

  it("fails closed when tdmrep.json or ai.txt cannot be read (5xx), like robots.txt", async () => {
    const a = fetcherFor({
      ...ROBOTS,
      "https://venue.example.de/.well-known/tdmrep.json": { status: 503 },
      [PAGE]: page(),
    });
    const r = await a.fetcher.get(PAGE, { tdm: true });
    expect(!r.ok && r.reason).toBe("tdm_unavailable");
    expect(a.log.map((l) => new URL(l.url).pathname)).not.toContain("/veranstaltungen/");
    const b = fetcherFor({
      ...ROBOTS,
      "https://venue.example.de/ai.txt": { status: 500 },
      [PAGE]: page(),
    });
    const s = await b.fetcher.get(PAGE, { tdm: true });
    expect(!s.ok && s.reason).toBe("tdm_unavailable");
  });

  it("a soft 404 (HTML with 200) at tdmrep.json and ai.txt is no reservation", async () => {
    const { fetcher } = fetcherFor({
      ...ROBOTS,
      "https://venue.example.de/.well-known/tdmrep.json": page(),
      "https://venue.example.de/ai.txt": page(),
      [PAGE]: page(),
    });
    expect((await fetcher.get(PAGE, { tdm: true })).ok).toBe(true);
  });

  it("US sources never read the TDM files", async () => {
    const { fetcher, log } = fetcherFor({ ...ROBOTS, [PAGE]: page() });
    expect((await fetcher.get(PAGE)).ok).toBe(true);
    expect(log.map((l) => new URL(l.url).pathname)).toEqual(["/robots.txt", "/veranstaltungen/"]);
  });
});
