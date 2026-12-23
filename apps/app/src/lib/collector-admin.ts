import { queryOptions } from "@tanstack/react-query";

import { supabase } from "./supabase";

/**
 * The moderator side of collector completion (migrations 62, 63 and 65; COLLECTOR_COMPLETION
 * Slice 2): listing removal requests (mod_listing_removal_queue, mod_listing_removal_resolve),
 * organizer claims (mod_organizer_claims, mod_organizer_claim_review) and the events section of
 * the health page (mod_collector_health). Moderators only: every RPC refuses anyone else.
 *
 *   parseCollectorHealth(raw)   // tolerant of missing keys, numbers coerced
 *   jobLabel("places_extract")  // "OpenStreetMap extract"
 */

export const collectorAdminKeys = {
  removals: (closed: boolean) => ["admin", "listing-removals", closed] as const,
  organizerClaims: (closed: boolean) => ["admin", "organizer-claims", closed] as const,
  health: ["admin", "collector-health"] as const,
};

// ---------------------------------------------------------------------------
// Listing removals
// ---------------------------------------------------------------------------

export interface ListingRemovalItem {
  id: string;
  reference: string;
  status: "open" | "removed" | "rejected";
  scope: "item" | "source";
  received_at: string;
  due_at: string;
  requester: { name: string; email: string; relationship: string };
  reason: string;
  url: string | null;
  event: {
    id: string;
    title: string;
    starts_at: string;
    external_url: string | null;
    moderation_state: string | null;
  } | null;
  source: {
    id: string;
    slug: string;
    name: string;
    url: string;
    enabled: boolean;
    origin: string;
  } | null;
  resolution_note: string;
  resolved_at: string | null;
}

export type ListingRemovalAction = "removed" | "rejected" | "reopen";

export const RELATIONSHIP_LABELS: Record<string, string> = {
  organizer: "the organizer",
  venue: "the venue",
  rights_holder: "a rights holder",
  other: "someone else",
};

/** What "Remove" does for this request's scope, before the moderator confirms. */
export function removalExplainer(item: Pick<ListingRemovalItem, "scope">): string {
  return item.scope === "source"
    ? "Removes everything the source listed, switches it off and stops the collector reading its site (shared calendar hosts stay readable for others)."
    : "Removes this listing for good, including copies from other sources.";
}

/** Whether the remove button can act: an item needs its event, a source its source. */
export function canRemove(item: Pick<ListingRemovalItem, "scope" | "event" | "source">): boolean {
  return item.scope === "source" ? item.source !== null : item.event !== null;
}

export const listingRemovalQueueQuery = (closed: boolean) =>
  queryOptions({
    queryKey: collectorAdminKeys.removals(closed),
    queryFn: async (): Promise<ListingRemovalItem[]> => {
      const { data, error } = await supabase.rpc("mod_listing_removal_queue", {
        p_limit: 100,
        p_closed: closed,
      });
      if (error) throw error;
      return (data ?? []) as unknown as ListingRemovalItem[];
    },
    staleTime: 15_000,
  });

export async function resolveListingRemoval(
  id: string,
  action: ListingRemovalAction,
  note?: string,
): Promise<void> {
  const { error } = await supabase.rpc("mod_listing_removal_resolve", {
    p_request: id,
    p_action: action,
    ...(note?.trim() ? { p_note: note.trim() } : {}),
  });
  if (error) throw error;
}

// ---------------------------------------------------------------------------
// Organizer claims
// ---------------------------------------------------------------------------

export interface ModOrganizerClaim {
  id: string;
  status: "pending" | "verified" | "failed" | "revoked";
  method: "meta" | "well_known" | "dns_txt" | "feed";
  host: string;
  feed_url: string | null;
  attempts: number;
  failure: string | null;
  created_at: string;
  verified_at: string | null;
  reviewed_at: string | null;
  user: { id: string; handle: string; first_name: string } | null;
  source: {
    id: string;
    slug: string;
    name: string;
    url: string;
    origin: string;
    enabled: boolean;
  } | null;
  connected: number;
  can_act: boolean;
}

export const modOrganizerClaimsQuery = (closed: boolean) =>
  queryOptions({
    queryKey: collectorAdminKeys.organizerClaims(closed),
    queryFn: async (): Promise<ModOrganizerClaim[]> => {
      const { data, error } = await supabase.rpc("mod_organizer_claims", {
        p_closed: closed,
        p_limit: 100,
      });
      if (error) throw error;
      return (data ?? []) as unknown as ModOrganizerClaim[];
    },
    staleTime: 15_000,
  });

export async function reviewOrganizerClaim(
  id: string,
  action: "ok" | "revoke",
  note?: string,
): Promise<void> {
  const { error } = await supabase.rpc("mod_organizer_claim_review", {
    p_claim: id,
    p_action: action,
    ...(note?.trim() ? { p_note: note.trim() } : {}),
  });
  if (error) throw error;
}

// ---------------------------------------------------------------------------
// Collector health
// ---------------------------------------------------------------------------

export const COLLECTOR_JOBS = [
  "ingest",
  "discovery",
  "verify",
  "places_extract",
  "places_files",
] as const;
export type CollectorJob = (typeof COLLECTOR_JOBS)[number];

const JOB_LABELS: Record<CollectorJob, string> = {
  ingest: "Nightly events read",
  discovery: "Source discovery",
  verify: "Organizer checks",
  places_extract: "OpenStreetMap extract",
  places_files: "Place files",
};

export function jobLabel(job: string): string {
  return JOB_LABELS[job as CollectorJob] ?? job;
}

/**
 * Migration 86: the names the database's job starter records a start under. Five are the jobs
 * above; ingest_new is the hourly read of new members' regions, first_night the read asked for
 * the moment a member's region is created.
 */
const START_LABELS: Record<string, string> = {
  ingest_new: "Hourly read of new regions",
  first_night: "First read of a new region",
};

export function startLabel(job: string): string {
  return START_LABELS[job] ?? jobLabel(job);
}

export interface CollectorHealth {
  generatedAt: string;
  /** Migration 85: the hours without a read after which a source is stale; null from an older database. */
  staleAfterHours: number | null;
  sources: { lane: string; state: string; count: number }[];
  stale: { slug: string; name: string; lane: string; hours: number }[];
  failing: { slug: string; name: string; lane: string; streak: number; error: string }[];
  jobs: {
    job: string;
    lastRun: string | null;
    outcome: string | null;
    overdue: boolean;
    /** Migration 85: the hours after which the job's last run is overdue; null when not sent. */
    overdueAfterHours: number | null;
  }[];
  regions: { total: number; behind: number };
  gate: { passed: boolean; at: string; ageDays: number; expired: boolean } | null;
  discovery7d: { outcome: string; count: number }[];
  geocoding: {
    upcoming: number;
    onCentroid: number;
    geocoded: number;
    cacheOk: number;
    cacheMiss: number;
    checked7d: number;
    nominatim: string;
  };
  budgets: { source: string; used: number; cap: number | null }[];
  removalsOpen: number;
  claims: { pending: number; verifiedUnreviewed: number };
  /**
   * Migration 86: the database's own job starter and uptime check (private.ops_starts_status);
   * null from an older database.
   */
  starts: {
    /**
     * on, no_token, bad_token (what is saved cannot be used as a token), refused, stuck (the
     * database's calls get no answer), off or not_production.
     */
    state: string;
    /** The latest start: outcome is ok, failed, lost, or null while GitHub's answer is awaited. */
    last: { job: string; at: string; outcome: string | null; status: number | null } | null;
    uptime: {
      /** on, off or not_production. */
      state: string;
      /** The latest round; the counts are its targets (the site, the app) by their latest answer. */
      at: string | null;
      ok: number;
      failed: number;
      /** Asked, and no answer came at all, not even an error. */
      lost: number;
      waiting: number;
      /**
       * None of the database's tracked calls of the last half hour got an answer: its sender
       * (pg_net) is not working. Said here whatever the starter's state, because before a token
       * is saved this is the only place the page can show it.
       */
      stuck: boolean;
    };
  } | null;
}

type Obj = Record<string, unknown>;
const obj = (v: unknown): Obj =>
  v && typeof v === "object" && !Array.isArray(v) ? (v as Obj) : {};
const arr = (v: unknown): unknown[] => (Array.isArray(v) ? v : []);
const num = (v: unknown): number =>
  typeof v === "number" && Number.isFinite(v) ? v : Number(v) || 0;
const str = (v: unknown): string => (typeof v === "string" ? v : "");
const strOrNull = (v: unknown): string | null => (typeof v === "string" && v ? v : null);
const hoursOrNull = (v: unknown): number | null =>
  typeof v === "number" && Number.isFinite(v) && v > 0 ? v : null;

function parseStarts(raw: unknown): CollectorHealth["starts"] {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const s = obj(raw);
  const last = obj(s.last);
  const up = obj(s.uptime);
  return {
    state: str(s.state),
    last:
      str(last.job) && str(last.at)
        ? {
            job: str(last.job),
            at: str(last.at),
            outcome: strOrNull(last.outcome),
            status:
              typeof last.status === "number" && Number.isFinite(last.status) ? last.status : null,
          }
        : null,
    uptime: {
      state: str(up.state),
      at: strOrNull(up.at),
      ok: num(up.ok),
      failed: num(up.failed),
      lost: num(up.lost),
      waiting: num(up.waiting),
      stuck: up.stuck === true,
    },
  };
}

export function parseCollectorHealth(raw: unknown): CollectorHealth {
  const h = obj(raw);
  const jobs = obj(h.jobs);
  const gate = h.gate && typeof h.gate === "object" ? obj(h.gate) : null;
  const geo = obj(h.geocoding);
  const claims = obj(h.claims);
  return {
    generatedAt: str(h.generated_at),
    staleAfterHours: hoursOrNull(h.stale_after_hours),
    sources: arr(h.sources).map((s) => {
      const o = obj(s);
      return { lane: str(o.lane), state: str(o.state), count: num(o.count) };
    }),
    stale: arr(h.stale).map((s) => {
      const o = obj(s);
      return { slug: str(o.slug), name: str(o.name), lane: str(o.lane), hours: num(o.hours) };
    }),
    failing: arr(h.failing).map((s) => {
      const o = obj(s);
      return {
        slug: str(o.slug),
        name: str(o.name),
        lane: str(o.lane),
        streak: num(o.streak),
        error: str(o.error),
      };
    }),
    jobs: [...new Set([...COLLECTOR_JOBS, ...Object.keys(jobs)])].map((job) => {
      const o = obj(jobs[job]);
      return {
        job,
        lastRun: strOrNull(o.last_run),
        outcome: strOrNull(o.outcome),
        overdue: o.overdue === true,
        overdueAfterHours: hoursOrNull(o.overdue_after_hours),
      };
    }),
    regions: { total: num(obj(h.regions).total), behind: num(obj(h.regions).behind) },
    gate: gate
      ? {
          passed: gate.passed === true,
          at: str(gate.at),
          ageDays: num(gate.age_days),
          expired: gate.expired === true,
        }
      : null,
    discovery7d: Object.entries(obj(h.discovery_7d))
      .map(([outcome, count]) => ({ outcome, count: num(count) }))
      .sort((a, b) => b.count - a.count || a.outcome.localeCompare(b.outcome)),
    geocoding: {
      upcoming: num(geo.upcoming),
      onCentroid: num(geo.on_centroid),
      geocoded: num(geo.geocoded),
      cacheOk: num(geo.cache_ok),
      cacheMiss: num(geo.cache_miss),
      checked7d: num(geo.checked_7d),
      nominatim: str(geo.nominatim) || "on",
    },
    budgets: Object.entries(obj(h.budgets))
      .map(([source, v]) => {
        const o = obj(v);
        return {
          source,
          used: num(o.used),
          cap: o.cap === null || o.cap === undefined ? null : num(o.cap),
        };
      })
      .sort((a, b) => a.source.localeCompare(b.source)),
    removalsOpen: num(h.removals_open),
    claims: { pending: num(claims.pending), verifiedUnreviewed: num(claims.verified_unreviewed) },
    starts: parseStarts(h.starts),
  };
}

export interface HealthLine {
  label: string;
  value: string;
  warn: boolean;
}

const STARTER_STATES: Record<string, string> = {
  on: "on",
  no_token: "waiting for the GitHub token",
  bad_token: "the saved token cannot be used",
  refused: "GitHub refused the token",
  stuck: "paused, the database's calls get no answer",
  off: "switched off",
  not_production: "production only",
};

/**
 * Migration 86: what the health page says about the job starter and the uptime check, one line
 * each plus the latest start. `when` writes a time for the reader.
 */
export function startsLines(
  s: NonNullable<CollectorHealth["starts"]>,
  when: (iso: string) => string,
): HealthLine[] {
  const lines: HealthLine[] = [
    {
      label: "Jobs started by the database",
      value: STARTER_STATES[s.state] ?? "unknown",
      warn: s.state === "refused" || s.state === "stuck" || s.state === "bad_token",
    },
  ];
  if (s.last) {
    const o = s.last.outcome;
    const answer =
      o === "ok"
        ? "accepted"
        : o === "failed"
          ? s.last.status
            ? `failed (HTTP ${s.last.status})`
            : "failed"
          : o === "lost"
            ? "no answer"
            : "waiting for the answer";
    lines.push({
      label: "Last start",
      value: `${startLabel(s.last.job)} · ${when(s.last.at)} · ${answer}`,
      warn: o === "failed" || o === "lost",
    });
  } else if (s.state === "on") {
    lines.push({ label: "Last start", value: "none yet", warn: false });
  }
  const u = s.uptime;
  const round = [
    u.ok > 0 ? `${u.ok} up` : "",
    u.failed > 0 ? `${u.failed} down` : "",
    u.lost > 0 ? `${u.lost} no answer` : "",
    u.waiting > 0 ? `${u.waiting} waiting` : "",
  ].filter(Boolean);
  lines.push({
    label: "Uptime check, every 15 minutes",
    value:
      u.state !== "on"
        ? (STARTER_STATES[u.state] ?? "unknown")
        : u.at
          ? [when(u.at), ...round].join(" · ")
          : "no round yet",
    // No answer at all is a warning too: the check then says nothing about the site.
    warn: u.state === "on" && (u.failed > 0 || u.lost > 0 || u.stuck),
  });
  return lines;
}

/** One sentence under those lines when the starter needs something from the founder. */
export function startsHint(state: string): string | null {
  if (state === "no_token")
    return "Until the token is saved, GitHub's own schedules run every job, usually hours late.";
  if (state === "bad_token")
    return "A token is saved but cannot be used, so nothing is sent: it has a space or another character a token cannot have, or the saved secret cannot be read. Open the github_actions_token secret in the production vault and paste the token again, with nothing before or after it.";
  if (state === "refused")
    return "No start is sent for 6 hours after a refusal, or until a new token is saved. GitHub's own schedules still run every job.";
  if (state === "stuck")
    return "Starts resume by themselves once a call is answered. Email and push wait on the same sender; the runbook's section 10 says how to restart it.";
  return null;
}

/**
 * One sentence when none of the database's calls gets an answer and the starter's own state does
 * not already say so (stuck does): before a token is saved, or with the starts off or refused,
 * the uptime line would otherwise only read "waiting".
 */
export function senderHint(s: NonNullable<CollectorHealth["starts"]>): string | null {
  if (!s.uptime.stuck || s.state === "stuck") return null;
  return "None of the database's calls of the last half hour got an answer. Email and push wait on the same sender; the runbook's section 10 says how to restart it.";
}

/** How many upcoming imported events still sit on an area centroid, as a whole percentage. */
export function centroidShare(
  g: Pick<CollectorHealth["geocoding"], "upcoming" | "onCentroid">,
): number {
  return g.upcoming > 0 ? Math.round((g.onCentroid / g.upcoming) * 100) : 0;
}

export const collectorHealthQuery = () =>
  queryOptions({
    queryKey: collectorAdminKeys.health,
    queryFn: async (): Promise<CollectorHealth> => {
      const { data, error } = await supabase.rpc("mod_collector_health");
      if (error) throw error;
      return parseCollectorHealth(data);
    },
    staleTime: 60_000,
  });
