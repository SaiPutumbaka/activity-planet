import { useEffect, useState } from "react";
import { formatDay } from "@ap/core/locale";
import { VIEWER_PREFS } from "./units";
import { queryOptions, useQuery, useQueryClient } from "@tanstack/react-query";
import type { Database } from "@ap/core/types";

import { attendanceWindowOpen } from "./attendance";
import { jobLabel, startLabel } from "./collector-admin";
import { formatEventTime } from "./datetime";
import { supabase } from "./supabase";

/**
 * In-app notifications (PLAN.md 4.9, migration 18). The server writes every row (producers in
 * set_rsvp, cancel_event, broadcast_to_event and friends, plus the reminder job); the client
 * reads its own rows (RLS: owner select), marks them read through an RPC and edits its own
 * notification_prefs row (column grants). Email and push delivery come later (week 7); the prefs
 * already decide whether each row is queued for them.
 *
 *   useQuery(inboxQuery(userId))                 // newest 100, with hub, chapter and actor
 *   useUnreadCount(userId)                       // badge; Realtime on own rows, else 60 s polling
 *   await markNotificationsRead([id])            // or markNotificationsRead() for all
 *   groupNotifications(items, now)               // Today / Earlier
 *   notificationCopy(item)                       // { title, body }
 *   notificationLink(item)                       // where a row goes
 *   opensAttendanceSheet(item)                   // checkin_prompt rows open "Did you go?"
 *   await broadcastToEvent(eventId, body)        // "Message everyone going"
 */

export type NotificationKind = Database["public"]["Enums"]["notification_kind"];
export type NotificationPrefs = Database["public"]["Tables"]["notification_prefs"]["Row"];
type PrefsUpdate = Database["public"]["Tables"]["notification_prefs"]["Update"];

export const notificationKeys = {
  all: ["notifications"] as const,
  inbox: (userId: string) => ["notifications", "inbox", userId] as const,
  unread: (userId: string) => ["notifications", "unread", userId] as const,
  prefs: (userId: string) => ["notifications", "prefs", userId] as const,
};

/* ------------------------------------------------------------------ */
/* Payload                                                              */
/* ------------------------------------------------------------------ */

/** What the producers put in notifications.payload. Every field is optional on read. */
export interface NotificationPayload {
  /** collector_alert (migration 63) and ops_alert (migration 77): which alert; count is how many. */
  alert?: string;
  /**
   * Migration 85: what the alert is about, comma separated: the job ids (jobs_overdue), up to
   * three source names (sources_stale, sources_failing) or pg_cron job names (cron_failures).
   * Migration 86: the jobs whose starts failed (job_start_failed).
   */
  names?: string;
  /** http_errors (migration 85): the calls in the 6-hour window; count of them failed. */
  total?: number;
  /**
   * http_errors (migration 85) and job_start_failed (migration 86): the most common failure:
   * "timeout", "error" or an HTTP status.
   */
  top?: string;
  /** cron_failures (migration 85), job_start_failed (migration 86): the UTC day (YYYY-MM-DD). */
  day?: string;
  /** scorecard_missed (migration 86): the Monday (YYYY-MM-DD) of the week that was not sent. */
  week?: string;
  /** cron_failures (migration 85): how many jobs failed that day; names holds up to three. */
  jobs?: number;
  /** Moderator alerts (migration 77). */
  queue?: string;
  priority?: number;
  due_at?: string;
  minor?: boolean;
  reports_due?: number;
  reports_overdue?: number;
  takedowns_due?: number;
  takedowns_overdue?: number;
  images_waiting?: number;
  deletions_stuck?: number;
  listing_removals_waiting?: number;
  /** organizer_signup_new (migration 84): the sign-up's reference, group, activity and city. */
  reference?: string;
  group?: string;
  activity?: string;
  city?: string;
  /** organizer_signup_new: past 10 a day, the rest of the day shares one notice. */
  more?: boolean;
  title?: string;
  starts_at?: string;
  ends_at?: string;
  timezone?: string;
  location_hint?: string | null;
  status?: string;
  count?: number;
  reason?: string | null;
  occurrences?: number;
  changed?: string[];
  body?: string;
  claim_kind?: string;
  proposed_name?: string;
  hub_name?: string;
  chapter_slug?: string;
  note?: string;
  /** Coaching (migration 60). */
  booking_id?: string;
  coach_handle?: string;
  party?: string;
  fallback?: string;
  refund_minor?: number;
}

function str(v: unknown): string | undefined {
  return typeof v === "string" && v.trim() !== "" ? v : undefined;
}

function num(v: unknown): number | undefined {
  return typeof v === "number" && Number.isFinite(v) ? v : undefined;
}

/** Reads the jsonb payload defensively: anything of the wrong type is dropped. */
export function parsePayload(raw: unknown): NotificationPayload {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
  const r = raw as Record<string, unknown>;
  return {
    title: str(r.title),
    starts_at: str(r.starts_at),
    ends_at: str(r.ends_at),
    timezone: str(r.timezone),
    location_hint: str(r.location_hint) ?? null,
    status: str(r.status),
    count: num(r.count),
    reason: str(r.reason) ?? null,
    occurrences: num(r.occurrences),
    changed: Array.isArray(r.changed)
      ? r.changed.filter((c): c is string => typeof c === "string")
      : undefined,
    body: str(r.body),
    claim_kind: str(r.claim_kind),
    proposed_name: str(r.proposed_name),
    hub_name: str(r.hub_name),
    chapter_slug: str(r.chapter_slug),
    note: str(r.note),
    booking_id: str(r.booking_id),
    coach_handle: str(r.coach_handle),
    party: str(r.party),
    fallback: str(r.fallback),
    refund_minor: num(r.refund_minor),
    alert: str(r.alert),
    names: str(r.names),
    total: num(r.total),
    top: str(r.top),
    day: str(r.day),
    week: str(r.week),
    jobs: num(r.jobs),
    queue: str(r.queue),
    priority: num(r.priority),
    due_at: str(r.due_at),
    minor: typeof r.minor === "boolean" ? r.minor : undefined,
    reports_due: num(r.reports_due),
    reports_overdue: num(r.reports_overdue),
    takedowns_due: num(r.takedowns_due),
    takedowns_overdue: num(r.takedowns_overdue),
    images_waiting: num(r.images_waiting),
    deletions_stuck: num(r.deletions_stuck),
    listing_removals_waiting: num(r.listing_removals_waiting),
    reference: str(r.reference),
    group: str(r.group),
    activity: str(r.activity),
    city: str(r.city),
    more: typeof r.more === "boolean" ? r.more : undefined,
  };
}

/* ------------------------------------------------------------------ */
/* Queries                                                              */
/* ------------------------------------------------------------------ */

export interface InboxItem {
  id: string;
  kind: NotificationKind;
  created_at: string;
  read_at: string | null;
  event_id: string | null;
  hub_id: string | null;
  chapter_id: string | null;
  payload: NotificationPayload;
  hub: { slug: string; name: string } | null;
  chapter: { slug: string; name: string } | null;
  actorName: string | null;
}

const INBOX_SELECT =
  "id,kind,created_at,read_at,event_id,hub_id,chapter_id,payload,hubs(slug,name),hub_chapters(slug,name),actor:profiles!notifications_actor_id_fkey(first_name)" as const;

/** The viewer's newest 100 notifications, newest first. */
export const inboxQuery = (userId: string) =>
  queryOptions({
    queryKey: notificationKeys.inbox(userId),
    queryFn: async (): Promise<InboxItem[]> => {
      const { data, error } = await supabase
        .from("notifications")
        .select(INBOX_SELECT)
        .eq("user_id", userId)
        // Chat notices live in Chats (migration 58), not in the inbox.
        .not("kind", "in", "(message,message_request)")
        .order("created_at", { ascending: false })
        .limit(100);
      if (error) throw error;
      return data.map((r) => ({
        id: r.id,
        kind: r.kind,
        created_at: r.created_at,
        read_at: r.read_at,
        event_id: r.event_id,
        hub_id: r.hub_id,
        chapter_id: r.chapter_id,
        payload: parsePayload(r.payload),
        hub: r.hubs ? { slug: r.hubs.slug, name: r.hubs.name } : null,
        chapter: r.hub_chapters ? { slug: r.hub_chapters.slug, name: r.hub_chapters.name } : null,
        actorName: r.actor?.first_name ?? null,
      }));
    },
    staleTime: 15_000,
  });

export const unreadCountQuery = (userId: string) =>
  queryOptions({
    queryKey: notificationKeys.unread(userId),
    queryFn: async (): Promise<number> => {
      const { data, error } = await supabase.rpc("unread_notification_count");
      if (error) throw error;
      return data ?? 0;
    },
    staleTime: 15_000,
  });

/**
 * Keeps the inbox and the badge fresh. Subscribes to Realtime changes on the viewer's own rows
 * (notifications is in the supabase_realtime publication; RLS limits delivery to the owner).
 * Returns whether the channel is live; callers poll every 60 s while it is not.
 */
export function useNotificationsLive(userId: string): boolean {
  const queryClient = useQueryClient();
  const [live, setLive] = useState(false);

  useEffect(() => {
    const channel = supabase
      .channel(`notifications:${userId}:${Math.random().toString(36).slice(2)}`)
      .on(
        "postgres_changes",
        { event: "*", schema: "public", table: "notifications", filter: `user_id=eq.${userId}` },
        () => {
          void queryClient.invalidateQueries({ queryKey: notificationKeys.unread(userId) });
          void queryClient.invalidateQueries({ queryKey: notificationKeys.inbox(userId) });
        },
      )
      .subscribe((status) => setLive(status === "SUBSCRIBED"));
    return () => {
      setLive(false);
      void supabase.removeChannel(channel);
    };
  }, [queryClient, userId]);

  return live;
}

/** Fallback poll interval when Realtime is not connected. Paused while the tab is hidden. */
export const POLL_MS = 60_000;

/** The unread count for the bell, live when Realtime is up and polled every 60 s when not. */
export function useUnreadCount(userId: string): number {
  const live = useNotificationsLive(userId);
  const q = useQuery({
    ...unreadCountQuery(userId),
    refetchInterval: live ? false : POLL_MS,
    refetchIntervalInBackground: false,
  });
  return q.data ?? 0;
}

/** Marks the given notifications read, or every unread one when ids is omitted. */
export async function markNotificationsRead(ids?: string[]): Promise<number> {
  const { data, error } = await supabase.rpc("mark_notifications_read", ids ? { p_ids: ids } : {});
  if (error) throw error;
  return data ?? 0;
}

/** Badge text: nothing at 0, the number up to 9, then "9+". */
export function badgeLabel(count: number): string | null {
  if (!Number.isFinite(count) || count <= 0) return null;
  return count > 9 ? "9+" : String(Math.floor(count));
}

/* ------------------------------------------------------------------ */
/* Grouping                                                             */
/* ------------------------------------------------------------------ */

export interface NotificationGroup<T> {
  key: "today" | "earlier";
  title: string;
  items: T[];
}

function localDayKey(date: Date, timeZone?: string): string {
  return new Intl.DateTimeFormat("en-CA", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).format(date);
}

/**
 * Splits newest-first rows into Today (same calendar day as `now` in `timeZone`, the device's
 * when omitted) and Earlier. Empty groups are left out; order within a group is kept.
 */
export function groupNotifications<T extends { created_at: string }>(
  items: T[],
  now: Date = new Date(),
  timeZone?: string,
): NotificationGroup<T>[] {
  const today = localDayKey(now, timeZone);
  const t: T[] = [];
  const e: T[] = [];
  for (const item of items) {
    const d = new Date(item.created_at);
    if (!Number.isNaN(d.getTime()) && localDayKey(d, timeZone) === today) t.push(item);
    else e.push(item);
  }
  const groups: NotificationGroup<T>[] = [];
  if (t.length > 0) groups.push({ key: "today", title: "Today", items: t });
  if (e.length > 0) groups.push({ key: "earlier", title: "Earlier", items: e });
  return groups;
}

/** "Just now", "5m", "3h", "Yesterday", "Nov 2". */
export function shortAgo(value: string, now: Date = new Date()): string {
  const d = new Date(value);
  if (Number.isNaN(d.getTime())) return "";
  const mins = Math.floor((now.getTime() - d.getTime()) / 60_000);
  if (mins < 1) return "Just now";
  if (mins < 60) return `${mins}m`;
  const hours = Math.floor(mins / 60);
  if (hours < 24) return `${hours}h`;
  if (hours < 48) return "Yesterday";
  return formatDay(d, undefined, VIEWER_PREFS, { weekday: false, year: false });
}

/* ------------------------------------------------------------------ */
/* Copy and links                                                       */
/* ------------------------------------------------------------------ */

export interface NotificationCopy {
  title: string;
  body: string | null;
}

type CopyInput = Pick<InboxItem, "kind" | "payload" | "actorName" | "hub" | "chapter">;

function when(p: NotificationPayload, now: Date): string | null {
  if (!p.starts_at) return null;
  const t = formatEventTime(p.starts_at, p.ends_at, p.timezone, now);
  return t || null;
}

function whenWhere(p: NotificationPayload, now: Date): string | null {
  const parts = [when(p, now), p.location_hint].filter(Boolean);
  return parts.length > 0 ? parts.join(" · ") : null;
}

/** Title and one line of detail for a row. Everyone-first copy (D-035): no audience assumed. */
export function notificationCopy(item: CopyInput, now: Date = new Date()): NotificationCopy {
  const p = item.payload;
  const plan = p.title ?? "a plan";
  const session = p.title ?? "your session";
  switch (item.kind) {
    case "rsvp_confirmed":
      return p.status === "waitlisted"
        ? { title: `You're on the waitlist for ${plan}`, body: "We'll tell you if a spot opens." }
        : { title: `You're going to ${plan}`, body: whenWhere(p, now) };
    case "attendee_joined": {
      const n = p.count ?? 1;
      const who = item.actorName ?? "Someone";
      const title =
        n <= 1
          ? `${who} joined ${plan}`
          : `${who} and ${n - 1} ${n - 1 === 1 ? "other" : "others"} joined ${plan}`;
      return { title, body: when(p, now) };
    }
    case "waitlist_promoted":
      return { title: `A spot opened. You're going to ${plan}`, body: whenWhere(p, now) };
    case "rsvp_approved":
      return { title: `You're approved for ${plan}`, body: "The address is on the plan now." };
    case "event_reminder_day":
      return { title: `Coming up: ${plan}`, body: whenWhere(p, now) };
    case "event_reminder_2h":
      return { title: `${plan} starts soon`, body: whenWhere(p, now) };
    case "event_cancelled": {
      const dates = p.occurrences && p.occurrences > 1 ? ` (${p.occurrences} dates)` : "";
      const reason =
        p.reason === "host_deleted"
          ? "The host closed their account."
          : p.reason === "moderator_removed"
            ? "Our moderators took this plan down."
            : (p.reason ?? null);
      return { title: `${plan} is cancelled${dates}`, body: reason ?? when(p, now) };
    }
    case "event_updated": {
      const time = p.changed?.includes("time") ?? false;
      const place = p.changed?.includes("place") ?? false;
      const what = time && place ? "a new time and place" : place ? "a new place" : "a new time";
      return { title: `${plan} has ${what}`, body: whenWhere(p, now) };
    }
    case "checkin_prompt":
      return { title: `Did you go to ${plan}?`, body: "Tell us, and pick who you met there." };
    case "hub_new_event": {
      const hub = item.hub?.name;
      return { title: hub ? `New in ${hub}: ${plan}` : `New plan: ${plan}`, body: when(p, now) };
    }
    case "broadcast":
      return {
        title: item.actorName ? `${item.actorName} about ${plan}` : `Message about ${plan}`,
        body: p.body ?? null,
      };
    case "chapter_claim_update": {
      const name = item.chapter?.name ?? p.proposed_name ?? "your chapter";
      if (p.status === "approved") {
        return { title: "Your chapter claim was approved", body: `You now organize ${name}.` };
      }
      return {
        title: "Your chapter claim wasn't approved",
        body: p.note ?? (p.hub_name ? `About ${name} in ${p.hub_name}.` : `About ${name}.`),
      };
    }
    case "blocked_attendee":
      return {
        title: `Someone you blocked is on ${plan}`,
        body: "You won't see each other in the attendee list. Meet in a public place.",
      };
    // Coaching (migration 60), the same copy as the send-notifications templates.
    case "booking_requested":
      return {
        title: `${item.actorName ?? "Someone"} asked to book ${session}`,
        body: when(p, now) ? `${when(p, now)}. Confirm or decline it.` : "Confirm or decline it.",
      };
    case "booking_confirmed":
      return { title: `${session} is confirmed`, body: when(p, now) };
    case "booking_declined":
      if (p.reason === "expired")
        return {
          title: `Your request for ${session} expired`,
          body: "The coach didn't answer in time. Nothing was charged.",
        };
      if (p.reason === "slot_taken")
        return { title: "That time was just taken", body: `Pick another time for ${session}.` };
      return { title: `Your request for ${session} wasn't accepted`, body: "Nothing was charged." };
    case "booking_cancelled": {
      const refund = (p.refund_minor ?? 0) > 0 ? " A refund is on its way." : "";
      const why =
        p.reason === "coach"
          ? "The coach cancelled."
          : p.reason === "client"
            ? `${item.actorName ?? "The client"} cancelled.`
            : p.reason === "account_deleted"
              ? "The other person closed their account."
              : p.reason === "unpaid"
                ? "It wasn't paid in time."
                : p.reason === "moderator" ||
                    p.reason === "banned" ||
                    p.reason === "listing_removed"
                  ? "Our moderators cancelled it."
                  : "It was cancelled.";
      return { title: `${session} is cancelled`, body: `${why}${refund}` };
    }
    case "booking_payment_due":
      return p.fallback === "off_platform"
        ? {
            title: `Arrange payment for ${session} directly`,
            body: "In-app payment isn't available for this booking. Agree on how you'll pay before you meet.",
          }
        : { title: `Pay for ${session}`, body: "Pay in the app to keep your booking." };
    case "booking_reminder_day":
      return { title: `Coming up: ${session}`, body: when(p, now) };
    case "booking_reminder_2h":
      return { title: `${session} starts soon`, body: when(p, now) };
    case "booking_review_prompt":
      return { title: `How was ${session}?`, body: "Leave a review for your coach." };
    case "booking_no_show":
      return p.party === "coach"
        ? {
            title: `${item.actorName ?? "Your client"} reported that you missed ${session}`,
            body: "If you were there, you can contest it within 48 hours.",
          }
        : {
            title: `You were marked absent from ${session}`,
            body: "If you were there, you can contest it within 48 hours.",
          };
    case "review_received":
      return { title: "You have a new review", body: p.title ?? null };
    case "review_reply":
      return { title: "Your coach replied to your review", body: p.title ?? null };
    case "coach_payout_action":
      return p.reason === "dispute"
        ? {
            title: `A payment for ${session} is disputed`,
            body: "Our team reviews it. Open the booking for details.",
          }
        : { title: "Stripe needs a few details to pay you", body: "Open your payout settings." };
    // Migration 63: moderators only, in-app only. The admin health page has the details.
    case "collector_alert":
      return {
        title: "Event collector needs a look",
        body: collectorAlertBody(p),
      };
    // Migration 77: moderators only. Counts and queue names, never who or what.
    case "report_new":
      return p.priority === 0
        ? {
            title: "New child-safety report",
            body: "Due within 4 hours. Follow the NCMEC runbook.",
          }
        : { title: "New report to review", body: null };
    case "takedown_new":
      if (p.queue === "listing_removal")
        return { title: "New listing removal request", body: null };
      return p.minor
        ? {
            title: "New intimate-image takedown (may show a minor)",
            body: "Due within 4 hours. Remove first, then review.",
          }
        : { title: "New intimate-image takedown", body: "Due within 48 hours." };
    case "moderation_due":
      return { title: "Moderation queue needs a look", body: dueSummary(p) };
    case "ops_alert":
      return { title: "Activity Planet health alert", body: opsAlertBody(p) };
    // Migration 84: a new organizer sign-up from the site.
    case "organizer_signup_new": {
      if (p.more)
        return {
          title: "More organizer sign-ups came in",
          body: "Over 10 today, so the rest of today is one notice.",
        };
      const what = [p.activity, p.city].filter(Boolean).join(" in ");
      return {
        title: p.group ? `New organizer sign-up: ${p.group}` : "New organizer sign-up",
        body: what || null,
      };
    }
    default:
      return { title: "Update", body: null };
  }
}

/**
 * The health snapshot lists at most this many stale or failing sources, and the alert counts that
 * list, so a count that reaches it means "this many or more".
 */
const SOURCE_LIST_CAP = 100;

/** "A, B and 2 more": names holds at most three of the count. */
function namedList(names: string, count: number | undefined, atLeast = false): string {
  const more = typeof count === "number" ? count - 3 : 0;
  return more > 0 ? `${names} and ${atLeast ? "at least " : ""}${more} more` : names;
}

/** " (5)" after the subject, so the size of the problem is read before a long list is cut off. */
function howMany(count: number | undefined, atLeast = false): string {
  if (typeof count !== "number" || count <= 0) return "";
  return atLeast ? ` (${count} or more)` : ` (${count})`;
}

/** "Dec 23" for a UTC day written YYYY-MM-DD; null for anything else. */
function shortDay(day: string | undefined): string | null {
  if (!day || !/^\d{4}-\d{2}-\d{2}$/.test(day)) return null;
  const d = new Date(`${day}T00:00:00Z`);
  if (Number.isNaN(d.getTime())) return null;
  return d.toLocaleDateString("en-US", { month: "short", day: "numeric", timeZone: "UTC" });
}

/**
 * Migration 85: an ops alert says how many of how many calls failed and how, or which jobs failed
 * on which day. A notice from before it carries a count only and keeps the general sentence.
 * Migration 86: job starts that failed, calls that got no answer, a scorecard that was not sent.
 */
export function opsAlertBody(p: NotificationPayload): string | null {
  if (p.alert === "http_errors" && typeof p.count === "number" && typeof p.total === "number") {
    const top =
      p.top === "timeout"
        ? "timeouts"
        : p.top === "error"
          ? "connection errors"
          : p.top && /^[1-5][0-9]{2}$/.test(p.top)
            ? `HTTP ${p.top}`
            : null;
    return `${p.count} of ${p.total} server calls failed in the last 6 hours${top ? ` (mostly ${top})` : ""}.`;
  }
  if (p.alert === "cron_failures" && p.names) {
    // The day is the UTC day the runs started on, so the sentence says so: for a reader west of
    // Greenwich it can be tomorrow's date.
    const day = shortDay(p.day);
    const jobs = typeof p.jobs === "number" && p.jobs > 0 ? p.jobs : undefined;
    const subject =
      jobs === undefined
        ? "Scheduled jobs"
        : jobs === 1
          ? "1 scheduled job"
          : `${jobs} scheduled jobs`;
    return `${subject} failed ${day ? `on ${day} (UTC)` : "in the last day"}: ${namedList(p.names, jobs)}.`;
  }
  // Migration 86: the database asked GitHub to start a job and GitHub refused, or the call never
  // got there. How many starts, the day, the most common answer and the jobs.
  if (p.alert === "job_start_failed" && p.names) {
    const day = shortDay(p.day);
    const n = typeof p.count === "number" && p.count > 0 ? p.count : undefined;
    const subject = n === undefined ? "Job starts" : n === 1 ? "1 job start" : `${n} job starts`;
    const why = startFailure(p.top);
    const jobs = p.names
      .split(",")
      .map((j) => startLabel(j.trim()))
      .filter(Boolean);
    return `${subject} failed ${day ? `on ${day} (UTC)` : "in the last day"}${why ? `, mostly ${why}` : ""}: ${jobs.join(", ")}.`;
  }
  if (p.alert === "calls_unanswered") {
    const n = typeof p.count === "number" && p.count > 0 ? `${p.count} calls` : "Calls";
    return `${n} from the database got no answer in the last 3 hours. Its sender may be stuck, which also holds email and push.`;
  }
  if (p.alert === "scorecard_missed") {
    const week = shortDay(p.week);
    const why =
      p.status === "skipped_no_key"
        ? ": the email key or address is not set"
        : p.status === "failed"
          ? ": sending failed"
          : p.status === "none"
            ? ": it did not run"
            : "";
    return `Last week's scorecard${week ? ` (week of ${week})` : ""} was not sent${why}.`;
  }
  return OPS_ALERTS[p.alert ?? ""] ?? null;
}

/** Migration 86: how a failed job start was answered; null for anything unexpected. */
function startFailure(top: string | undefined): string | null {
  if (top === "timeout") return "timeouts";
  if (top === "error") return "connection errors";
  if (!top || !/^[1-5][0-9]{2}$/.test(top)) return null;
  const why = START_FAILURES[top];
  return why ? `HTTP ${top} (${why})` : `HTTP ${top}`;
}

const START_FAILURES: Record<string, string> = {
  "401": "token refused",
  "403": "token not allowed",
  "404": "not found",
  "422": "inputs not accepted",
};

const OPS_ALERTS: Record<string, string> = {
  http_errors: "Server calls failed in the last day.",
  cron_failures: "Scheduled jobs failed in the last day.",
  no_upcoming_events: "There are no upcoming plans in the feed.",
  site_down: "The site or the app did not answer the uptime check.",
  geo_search_cap: "Address search used up today's lookups. Members type addresses until tomorrow.",
  job_start_failed: "The database could not start a job on GitHub.",
};

/** "2 reports overdue. 1 takedowns due within 4 hours" (zero counts left out). */
export function dueSummary(p: NotificationPayload): string | null {
  const parts: [number | undefined, string][] = [
    [p.reports_overdue, "reports overdue"],
    [p.reports_due, "reports due within 4 hours"],
    [p.takedowns_overdue, "takedowns overdue"],
    [p.takedowns_due, "takedowns due within 4 hours"],
    [p.images_waiting, "chat photos waiting over 12 hours"],
    [p.deletions_stuck, "account deletions unfinished"],
    [p.listing_removals_waiting, "listing removals waiting over 3 days"],
  ];
  const out = parts.filter(([n]) => typeof n === "number" && n > 0).map(([n, l]) => `${n} ${l}`);
  return out.length ? out.join(". ") : null;
}

/**
 * Migration 85: a collector alert names the jobs or sources it is about, with how many first
 * (the inbox row shows two lines). A notice from before it carries a count only and keeps the
 * general sentence.
 */
export function collectorAlertBody(p: NotificationPayload): string | null {
  if (p.names) {
    if (p.alert === "jobs_overdue") {
      const jobs = p.names
        .split(",")
        .map((j) => jobLabel(j.trim()))
        .filter(Boolean);
      return `Jobs not run on time${howMany(jobs.length)}: ${jobs.join(", ")}.`;
    }
    const atLeast = typeof p.count === "number" && p.count >= SOURCE_LIST_CAP;
    if (p.alert === "sources_stale")
      return `Sources not read on time${howMany(p.count, atLeast)}: ${namedList(p.names, p.count, atLeast)}.`;
    // Says only what the database knows: the alert is sent for a streak of 7 and for one event
    // that could not be saved, and the notice does not say which.
    if (p.alert === "sources_failing")
      return `Failing sources${howMany(p.count, atLeast)}: ${namedList(p.names, p.count, atLeast)}. Each read nothing 7 runs in a row or had an event that could not be saved.`;
  }
  return COLLECTOR_ALERTS[p.alert ?? ""] ?? null;
}

const COLLECTOR_ALERTS: Record<string, string> = {
  jobs_overdue: "A collector job has not run on time.",
  sources_stale: "Some event sources were not read in the last day.",
  sources_failing: "Some event sources keep failing.",
  gate_expired: "The discovery quality gate needs a new run.",
  budget_spent: "A daily API budget ran out before noon UTC.",
};

export type NotificationLink =
  | { to: "/events/$id"; params: { id: string } }
  | { to: "/chapters/$slug"; params: { slug: string } }
  | { to: "/hubs/$slug"; params: { slug: string } }
  | { to: "/bookings/$id"; params: { id: string } }
  | { to: "/bookings" }
  | { to: "/coaches/$handle"; params: { handle: string } }
  | { to: "/coach/payouts" }
  | { to: "/admin/health"; search: { tab: "events" } }
  | { to: "/admin/reports" }
  | { to: "/admin/takedowns" }
  | { to: "/admin/organizers" }
  | { to: "/admin" };

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const HANDLE_RE = /^[A-Za-z0-9_]{3,24}$/;

type LinkInput = Pick<InboxItem, "kind" | "event_id" | "payload" | "hub" | "chapter">;

/** Where tapping a row goes: the plan, the chapter or the hub (for a claim). Null when nowhere. */
export function notificationLink(item: LinkInput): NotificationLink | null {
  // Migration 60: bookings and reviews (the same rules as pathFor in send-notifications).
  if (
    item.kind.startsWith("booking_") ||
    (item.kind === "coach_payout_action" && item.payload.reason === "dispute")
  ) {
    const id = item.payload.booking_id;
    return id && UUID_RE.test(id) ? { to: "/bookings/$id", params: { id } } : { to: "/bookings" };
  }
  if (item.kind === "review_received" || item.kind === "review_reply") {
    const handle = item.payload.coach_handle;
    return handle && HANDLE_RE.test(handle)
      ? { to: "/coaches/$handle", params: { handle } }
      : { to: "/bookings" };
  }
  if (item.kind === "coach_payout_action") return { to: "/coach/payouts" };
  if (item.kind === "collector_alert") return { to: "/admin/health", search: { tab: "events" } };
  // Migration 77: moderator alerts open their queue.
  if (item.kind === "report_new") return { to: "/admin/reports" };
  if (item.kind === "takedown_new") return { to: "/admin/takedowns" };
  if (item.kind === "moderation_due") return { to: "/admin" };
  if (item.kind === "ops_alert") return { to: "/admin/health", search: { tab: "events" } };
  if (item.kind === "organizer_signup_new") return { to: "/admin/organizers" }; // Migration 84
  if (item.kind === "chapter_claim_update") {
    const chapterSlug = item.chapter?.slug ?? item.payload.chapter_slug;
    if (item.payload.status === "approved" && chapterSlug) {
      return { to: "/chapters/$slug", params: { slug: chapterSlug } };
    }
    return item.hub ? { to: "/hubs/$slug", params: { slug: item.hub.slug } } : null;
  }
  if (item.event_id) return { to: "/events/$id", params: { id: item.event_id } };
  if (item.chapter) return { to: "/chapters/$slug", params: { slug: item.chapter.slug } };
  if (item.hub) return { to: "/hubs/$slug", params: { slug: item.hub.slug } };
  return null;
}

/**
 * Whether tapping a row opens the morning-after sheet instead of the plan: a checkin_prompt
 * whose plan ended less than 7 days ago (submit_attendance's window).
 */
export function opensAttendanceSheet(
  item: Pick<InboxItem, "kind" | "event_id" | "payload">,
  now: Date = new Date(),
): boolean {
  return (
    item.kind === "checkin_prompt" &&
    Boolean(item.event_id) &&
    Boolean(item.payload.ends_at) &&
    attendanceWindowOpen({ status: "published", ends_at: item.payload.ends_at ?? "" }, now)
  );
}

/* ------------------------------------------------------------------ */
/* Preferences                                                          */
/* ------------------------------------------------------------------ */

export const notificationPrefsQuery = (userId: string) =>
  queryOptions({
    queryKey: notificationKeys.prefs(userId),
    queryFn: async (): Promise<NotificationPrefs | null> => {
      const { data, error } = await supabase
        .from("notification_prefs")
        .select("*")
        .eq("user_id", userId)
        .maybeSingle();
      if (error) throw error;
      return data;
    },
    staleTime: 60_000,
  });

/** The columns a person may change (the column grant on notification_prefs). */
export type PrefsPatch = Pick<
  PrefsUpdate,
  | "timezone"
  | "email_enabled"
  | "push_enabled"
  | "event_reminders"
  | "event_updates"
  | "hub_activity"
  | "messages"
  | "checkin_prompts"
  | "weekly_digest"
  | "quiet_start"
  | "quiet_end"
  | "unsubscribed_all_at"
>;

export async function updateNotificationPrefs(
  userId: string,
  patch: PrefsPatch,
): Promise<NotificationPrefs> {
  const { data, error } = await supabase
    .from("notification_prefs")
    .update(patch)
    .eq("user_id", userId)
    .select("*")
    .single();
  if (error) throw error;
  return data;
}

/** "22:00:00" (Postgres time) to "22:00" for <input type="time">; "" when unset. */
export function toTimeInput(value: string | null | undefined): string {
  const m = /^(\d{2}):(\d{2})/.exec(value ?? "");
  return m ? `${m[1]}:${m[2]}` : "";
}

/** "22:00" from <input type="time"> to "22:00:00"; null when empty or malformed. */
export function fromTimeInput(value: string): string | null {
  const m = /^([01]\d|2[0-3]):([0-5]\d)$/.exec(value.trim());
  return m ? `${m[1]}:${m[2]}:00` : null;
}

/** The device's IANA timezone, or null when the browser does not say. */
export function deviceTimeZone(): string | null {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || null;
  } catch {
    return null;
  }
}

/* ------------------------------------------------------------------ */
/* Broadcast                                                            */
/* ------------------------------------------------------------------ */

export const BROADCAST_MAX = 500;
export const BROADCAST_DAILY_CAP = 3;

export async function broadcastToEvent(
  eventId: string,
  body: string,
): Promise<{ recipients: number }> {
  const { data, error } = await supabase.rpc("broadcast_to_event", {
    p_event_id: eventId,
    p_body: body,
  });
  if (error) throw error;
  const recipients =
    data && typeof data === "object" && !Array.isArray(data) && typeof data.recipients === "number"
      ? data.recipients
      : 0;
  return { recipients };
}

function errorCode(err: unknown): string {
  return typeof err === "object" && err && "message" in err && typeof err.message === "string"
    ? err.message.trim()
    : "";
}

const BROADCAST_MESSAGES: Record<string, string> = {
  broadcast_limit: `You've sent ${BROADCAST_DAILY_CAP} messages for this plan in the last day. Try again tomorrow.`,
  body_length: `Messages are 1 to ${BROADCAST_MAX} characters.`,
  forbidden: "Only the host or the chapter's captains can message everyone.",
  event_cancelled: "This plan is cancelled.",
  event_over: "This plan ended more than a day ago.",
  event_not_found: "This plan isn't available anymore.",
  not_authenticated: "Your session ended. Sign in again.",
};

export function broadcastErrorMessage(err: unknown): string {
  const code = errorCode(err);
  const known = BROADCAST_MESSAGES[code];
  if (known) return known;
  if (/Failed to fetch|NetworkError|Load failed/i.test(code))
    return "Couldn't reach the server. Check your connection and try again.";
  return "Couldn't send that. Try again.";
}

/** Whether broadcast_to_event accepts a message: not cancelled, and until a day after the end. */
export function broadcastOpen(
  event: { status: string; ends_at: string },
  now: Date = new Date(),
): boolean {
  if (event.status === "cancelled") return false;
  const end = new Date(event.ends_at).getTime();
  return Number.isFinite(end) && end >= now.getTime() - 24 * 60 * 60 * 1000;
}

/** Success line after a broadcast. */
export function broadcastSentMessage(recipients: number): string {
  if (recipients <= 0) return "Sent. No one else is on this plan yet.";
  return recipients === 1 ? "Sent to 1 person." : `Sent to ${recipients} people.`;
}
