import { queryOptions } from "@tanstack/react-query";
import { formatMeters, type DistanceUnit } from "@ap/core/locale";

import { supabase } from "./supabase";

/**
 * "Spots near you" for the home screen when there are no plans nearby (D-046): for each of the
 * viewer's hubs, how many public places are within 15 km of their home (or of the device point
 * after "Use my location"), from `hub_spots_near` (migration 82). Sensitive hubs never come back
 * (the server leaves them out), so nothing here can put one on the home screen or in a link.
 * Nothing is stored; the point goes only to the RPC, never into a URL.
 *
 *   useQuery(hubSpotsQuery({ userId, point }))   // HubSpot[] (most spots first), [] when none
 *   spotsLine(spot, unit)                        // "12 spots, nearest 1.2 km away"
 *   hubSpotsMapSearch(spot)                      // /map search: that hub's places, as a list
 */
export interface HubSpot {
  hubId: string;
  slug: string;
  name: string;
  emoji: string;
  /** Places within the radius, at most 100 (the server stops counting there). */
  count: number;
  /** Metres to the nearest one. */
  nearestM: number;
}

/** The server's count cap: 100 means "100 or more". */
export const HUB_SPOTS_CAP = 100;
/** The radius the home screen asks for, in km. */
export const HUB_SPOTS_RADIUS_KM = 15;
/** At most this many hubs on the card. */
export const HUB_SPOTS_SHOWN = 4;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * The RPC's jsonb to HubSpot[]. Defensive: a malformed row is dropped, never thrown, so the
 * card simply shows fewer hubs (or none) instead of breaking Home.
 */
export function decodeHubSpots(raw: unknown): HubSpot[] {
  const hubs = (raw as { hubs?: unknown } | null)?.hubs;
  if (!Array.isArray(hubs)) return [];
  const out: HubSpot[] = [];
  for (const row of hubs) {
    if (!Array.isArray(row)) continue;
    const [id, slug, name, emoji, count, nearest] = row as unknown[];
    if (typeof id !== "string" || !UUID.test(id)) continue;
    if (typeof slug !== "string" || !/^[a-z0-9-]{1,80}$/.test(slug)) continue;
    if (typeof name !== "string" || name.trim() === "") continue;
    if (typeof count !== "number" || !Number.isInteger(count) || count < 1) continue;
    out.push({
      hubId: id,
      slug,
      name: name.trim(),
      emoji: typeof emoji === "string" ? emoji : "",
      count: Math.min(count, HUB_SPOTS_CAP),
      nearestM:
        typeof nearest === "number" && Number.isFinite(nearest) && nearest >= 0 ? nearest : 0,
    });
  }
  return out.sort((a, b) => b.count - a.count || a.name.localeCompare(b.name));
}

export interface HubSpotsParams {
  userId: string;
  /** The device point after "Use my location"; null asks around the saved home. */
  point: { lat: number; lng: number } | null;
}

export function hubSpotsQuery({ userId, point }: HubSpotsParams) {
  // A ~1 km key, so walking around does not refetch; the request itself sends the point.
  const key = point ? `${point.lat.toFixed(2)},${point.lng.toFixed(2)}` : "home";
  return queryOptions({
    queryKey: ["hub-spots", userId, key] as const,
    queryFn: async (): Promise<HubSpot[]> => {
      const { data, error } = await supabase.rpc("hub_spots_near", {
        p_lat: point?.lat,
        p_lng: point?.lng,
        p_radius_km: HUB_SPOTS_RADIUS_KM,
      });
      if (error) throw error;
      return decodeHubSpots(data);
    },
    staleTime: 10 * 60_000,
    // A project without migration 82 answers an error: the card stays hidden.
    retry: false,
  });
}

/** "1 spot, 800 m away" / "12 spots, nearest 1.2 km away" / "100+ spots, nearest 300 m away". */
export function spotsLine(spot: HubSpot, unit: DistanceUnit): string {
  const n = spot.count >= HUB_SPOTS_CAP ? `${HUB_SPOTS_CAP}+` : String(spot.count);
  const away = formatMeters(spot.nearestM, unit);
  return spot.count === 1 ? `1 spot, ${away} away` : `${n} spots, nearest ${away} away`;
}

/**
 * The Map tab's search for one hub's places, as a list. Only the hub's slug (never a sensitive
 * one: the server leaves those out) and the layer; no position, so the link reveals nothing about
 * where the viewer is (the map starts from the device, the saved camera, or the home).
 */
export function hubSpotsMapSearch(spot: Pick<HubSpot, "slug">): {
  hubs: string;
  layers: "places";
  view: "list";
} {
  return { hubs: spot.slug, layers: "places", view: "list" };
}
