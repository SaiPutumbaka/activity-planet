import { Link } from "@tanstack/react-router";
import { useQuery } from "@tanstack/react-query";
import { ChevronRight } from "lucide-react";

import {
  HUB_SPOTS_SHOWN,
  hubSpotsMapSearch,
  hubSpotsQuery,
  spotsLine,
  type HubSpotsParams,
} from "@/lib/hub-spots";
import { DISTANCE_UNIT } from "@/lib/units";

/**
 * "Spots for your hubs" (D-046): on Home when there are no plans nearby, the places near the
 * viewer for each of their hubs (courts, gyms, parks, ...), each a link to the Map tab's list of
 * that hub's places. It sits above Home's empty state, whose "Post a plan" is the next step:
 * bring people to one of those places. Hidden while
 * loading, on an error, and when none of the viewer's hubs has a place nearby (the usual empty
 * state then shows alone). Sensitive hubs never appear (the server leaves them out).
 */
export function HubSpotsCard(props: HubSpotsParams) {
  const spots = useQuery(hubSpotsQuery(props));
  const rows = (spots.data ?? []).slice(0, HUB_SPOTS_SHOWN);
  if (rows.length === 0) return null;
  return (
    <section
      aria-labelledby="hub-spots"
      className="flex flex-col gap-3 rounded-card border border-border bg-surface px-4 py-4"
    >
      <div>
        <h3 id="hub-spots" className="text-[17px] font-bold tracking-[-0.01em]">
          Spots near you
        </h3>
        <p className="text-[13px] text-text-2">
          No plans close by yet, but there are places for your hubs. Pick one and post a plan there.
        </p>
      </div>
      <ul className="flex flex-col divide-y divide-border">
        {rows.map((s) => (
          <li key={s.hubId}>
            <Link
              to="/map"
              search={hubSpotsMapSearch(s)}
              data-testid="hub-spots-row"
              className="flex items-center gap-3 py-2.5 hover:bg-surface-2"
            >
              <span
                aria-hidden="true"
                className="flex size-10 shrink-0 items-center justify-center rounded-tile bg-surface-2 text-[20px]"
              >
                {s.emoji || "•"}
              </span>
              <span className="flex min-w-0 flex-1 flex-col">
                <span className="truncate text-[15px] font-semibold">{s.name}</span>
                <span className="text-[13px] text-text-2 tabular">
                  {spotsLine(s, DISTANCE_UNIT)}
                </span>
              </span>
              <ChevronRight className="size-4 shrink-0 text-text-3" aria-hidden="true" />
            </Link>
          </li>
        ))}
      </ul>
    </section>
  );
}
