import { supabase } from "./supabase";

/**
 * Address and city autocomplete through the geo-search Edge Function (migration 80). The
 * Geoapify key lives only on the server; the function needs the signed-in member's session,
 * caps searches per member and per day, caches answers and returns only the fields the app reads.
 * When the project has no Geoapify key the function answers { enabled: false }: from then on this
 * tab stops asking and callers fall back (the starter city list, typed addresses).
 *
 * A 429 (over a daily limit) and any other failure throw an Error whose message a caller can show
 * (GEO_SEARCH_CAPPED, GEO_SEARCH_FAILED); after a 429 the tab stops asking for ten minutes.
 *
 *   const { enabled, results } = await geoSearch("city", "lisb", { lang: "pt" })
 *   geoSearchAvailable()   // false once the server said it has no key
 */
export type GeoSearchKind = "address" | "city";

/** The Geoapify fields geo-search returns (supabase/functions/geo-search/search.ts FIELDS). */
export interface GeoSearchResult {
  formatted?: string;
  name?: string;
  address_line1?: string;
  housenumber?: string;
  result_type?: string;
  suburb?: string;
  district?: string;
  city?: string;
  county?: string;
  state_code?: string;
  state?: string;
  postcode?: string;
  country_code?: string;
  country?: string;
  lat?: number;
  lon?: number;
  place_id?: string;
}

export interface GeoSearchAnswer {
  enabled: boolean;
  results: GeoSearchResult[];
}

let serverOff = false;

/** What a caller shows when the member (or the project) is over today's limit. */
export const GEO_SEARCH_CAPPED = "Address lookup reached today's limit. Type the address instead.";
/** What a caller shows when the lookup failed for any other reason. */
export const GEO_SEARCH_FAILED =
  "Address lookup isn't answering right now. Type the address instead.";

/** After a 429 this tab stops asking for a while: every further call would be refused too. */
const CAP_PAUSE_MS = 10 * 60_000;
let cappedUntil = 0;

/** False once geo-search said this project has no Geoapify key (for this tab). */
export function geoSearchAvailable(): boolean {
  return !serverOff;
}

/** Test hook: forget what the server said. */
export function resetGeoSearchAvailability(): void {
  serverOff = false;
  cappedUntil = 0;
}

/** Reads the function's answer; anything unexpected is treated as no results. */
export function parseGeoSearchAnswer(data: unknown): GeoSearchAnswer {
  if (!data || typeof data !== "object") return { enabled: true, results: [] };
  const d = data as { enabled?: unknown; results?: unknown };
  const enabled = d.enabled !== false;
  const results = Array.isArray(d.results)
    ? (d.results.filter((r) => r && typeof r === "object") as GeoSearchResult[])
    : [];
  return { enabled, results };
}

export async function geoSearch(
  kind: GeoSearchKind,
  text: string,
  opts: {
    bias?: { lat: number; lng: number } | null;
    lang?: string | null;
    signal?: AbortSignal;
  } = {},
): Promise<GeoSearchAnswer> {
  if (serverOff) return { enabled: false, results: [] };
  if (Date.now() < cappedUntil) throw new Error(GEO_SEARCH_CAPPED);
  const body: Record<string, unknown> = { kind, text };
  if (opts.bias) body.bias = { lat: opts.bias.lat, lng: opts.bias.lng };
  if (opts.lang) body.lang = opts.lang;
  const { data, error } = await supabase.functions.invoke("geo-search", {
    body,
    ...(opts.signal ? { signal: opts.signal } : {}),
  });
  if (error) {
    const status = (error as { context?: { status?: number } }).context?.status;
    if (status === 429) {
      cappedUntil = Date.now() + CAP_PAUSE_MS;
      throw new Error(GEO_SEARCH_CAPPED);
    }
    throw new Error(GEO_SEARCH_FAILED);
  }
  const answer = parseGeoSearchAnswer(data);
  if (!answer.enabled) serverOff = true;
  return answer;
}
