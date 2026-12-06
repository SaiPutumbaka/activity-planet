import { cn } from "@/lib/cn";

/**
 * ODbL and tile attribution (§8, D-038): "© OpenStreetMap contributors" linking to the copyright
 * page, plus OpenMapTiles and OpenFreeMap. Always visible, never behind a tap (OSMF attribution
 * guideline), on the map and under the list alike, since the places themselves are OSM data.
 * "Powered by Geoapify" joins them while any place in view came through Geoapify (§8).
 */
export function MapAttribution({
  className,
  geoapify = false,
}: {
  className?: string;
  geoapify?: boolean;
}) {
  const link = "underline decoration-text-3/50 underline-offset-2 hover:text-text";
  return (
    <p className={cn("text-[11px] leading-[14px] text-text-2", className)}>
      <a
        href="https://www.openstreetmap.org/copyright"
        target="_blank"
        rel="noopener noreferrer"
        className={link}
      >
        © OpenStreetMap contributors
      </a>
      {" · "}
      <a
        href="https://openmaptiles.org/"
        target="_blank"
        rel="noopener noreferrer"
        className={link}
      >
        OpenMapTiles
      </a>
      {" · "}
      <a href="https://openfreemap.org/" target="_blank" rel="noopener noreferrer" className={link}>
        OpenFreeMap
      </a>
      {geoapify ? (
        <>
          {" · "}
          <a
            href="https://www.geoapify.com/"
            target="_blank"
            rel="noopener noreferrer"
            className={link}
          >
            Powered by Geoapify
          </a>
        </>
      ) : null}
    </p>
  );
}

/**
 * "Powered by Geoapify" under address and city suggestions that came from Geoapify's autocomplete
 * (through the geo-search Edge Function). Its free plan asks for this credit wherever its results
 * are shown, so the pickers show it while such suggestions are on screen.
 */
export function GeoapifyCredit({ className }: { className?: string }) {
  return (
    <p className={cn("text-[11px] leading-[14px] text-text-2", className)}>
      <a
        href="https://www.geoapify.com/"
        target="_blank"
        rel="noopener noreferrer"
        className="underline decoration-text-3/50 underline-offset-2 hover:text-text"
      >
        Powered by Geoapify
      </a>
    </p>
  );
}
