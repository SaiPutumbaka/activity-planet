import { describe, expect, it, vi } from "vitest";

const rpc = vi.fn();
vi.mock("../supabase", () => ({ supabase: { rpc } }));

const { decodeHubSpots, hubSpotsMapSearch, hubSpotsQuery, spotsLine, HUB_SPOTS_RADIUS_KM } =
  await import("../hub-spots");

const A = "11111111-2222-4333-8444-555555555555";
const B = "21111111-2222-4333-8444-555555555555";
const C = "31111111-2222-4333-8444-555555555555";

describe("hub spots (D-046, migration 82)", () => {
  it("decodes the RPC's rows, most spots first, and drops malformed ones", () => {
    const spots = decodeHubSpots({
      v: 1,
      radius_km: 15,
      hubs: [
        [A, "pickleball", "Pickleball", "🏓", 3, 1180.4, "specific"],
        [B, "climbing", "Climbing", "🧗", 140, 300, "specific"],
        [C, "running", " Running ", null, 3, null, "generic"],
        ["not-a-uuid", "x", "X", "", 5, 10, "specific"],
        [A, "Bad Slug", "Bad", "", 5, 10, "specific"],
        [A, "zero", "Zero", "", 0, 10, "specific"],
        "junk",
      ],
    });
    expect(spots).toEqual([
      { hubId: B, slug: "climbing", name: "Climbing", emoji: "🧗", count: 100, nearestM: 300 },
      { hubId: A, slug: "pickleball", name: "Pickleball", emoji: "🏓", count: 3, nearestM: 1180.4 },
      { hubId: C, slug: "running", name: "Running", emoji: "", count: 3, nearestM: 0 },
    ]);
    expect(decodeHubSpots({ v: 1, hubs: [], no_home: true })).toEqual([]);
    expect(decodeHubSpots(null)).toEqual([]);
    expect(decodeHubSpots({ hubs: "nope" })).toEqual([]);
  });

  it("words the count and the nearest distance in the viewer's unit", () => {
    const one = { hubId: A, slug: "a", name: "A", emoji: "", count: 1, nearestM: 800 };
    expect(spotsLine(one, "km")).toBe("1 spot, 800 m away");
    expect(spotsLine({ ...one, count: 12, nearestM: 1234 }, "km")).toBe(
      "12 spots, nearest 1.2 km away",
    );
    expect(spotsLine({ ...one, count: 100, nearestM: 1609 }, "mi")).toBe(
      "100+ spots, nearest 1.0 mi away",
    );
  });

  it("links to the map by hub slug and layer only, never a position", () => {
    const search = hubSpotsMapSearch({ slug: "climbing" });
    expect(search).toEqual({ hubs: "climbing", layers: "places", view: "list" });
    expect(Object.keys(search)).not.toContain("lat");
    expect(Object.keys(search)).not.toContain("lng");
  });

  it("asks around the home without a point, and sends a device point only to the RPC", async () => {
    rpc.mockResolvedValue({
      data: { v: 1, hubs: [[A, "a", "A", "", 2, 50, "specific"]] },
      error: null,
    });
    const home = hubSpotsQuery({ userId: "u1", point: null });
    expect(home.queryKey).toEqual(["hub-spots", "u1", "home"]);
    await expect(home.queryFn!({} as never)).resolves.toHaveLength(1);
    expect(rpc).toHaveBeenLastCalledWith("hub_spots_near", {
      p_lat: undefined,
      p_lng: undefined,
      p_radius_km: HUB_SPOTS_RADIUS_KM,
    });
    const here = hubSpotsQuery({ userId: "u1", point: { lat: 54.0912, lng: 12.1311 } });
    expect(here.queryKey).toEqual(["hub-spots", "u1", "54.09,12.13"]);
    await here.queryFn!({} as never);
    expect(rpc).toHaveBeenLastCalledWith("hub_spots_near", {
      p_lat: 54.0912,
      p_lng: 12.1311,
      p_radius_km: 15,
    });
    rpc.mockResolvedValue({ data: null, error: { message: "not_signed_in" } });
    await expect(home.queryFn!({} as never)).rejects.toBeTruthy();
  });
});
