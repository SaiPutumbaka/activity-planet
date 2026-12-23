import { describe, expect, it, vi } from "vitest";

vi.mock("../supabase", () => ({ supabase: {} }));

const {
  badgeLabel,
  broadcastErrorMessage,
  broadcastOpen,
  broadcastSentMessage,
  fromTimeInput,
  groupNotifications,
  notificationCopy,
  notificationLink,
  parsePayload,
  shortAgo,
  toTimeInput,
} = await import("../notifications");
type InboxItem = import("../notifications").InboxItem;
type NotificationKind = import("../notifications").NotificationKind;

const NOW = new Date("2026-11-14T17:00:00Z"); // 12:00 PM in New York

function item(kind: NotificationKind, over: Partial<InboxItem> = {}): InboxItem {
  return {
    id: "n1",
    kind,
    created_at: NOW.toISOString(),
    read_at: null,
    event_id: "ev-1",
    hub_id: "hub-1",
    chapter_id: null,
    payload: parsePayload({
      title: "Pickup soccer",
      starts_at: "2026-11-15T21:00:00Z",
      ends_at: "2026-11-15T23:00:00Z",
      timezone: "America/New_York",
      location_hint: "Piedmont Park",
    }),
    hub: { slug: "soccer", name: "Soccer" },
    chapter: null,
    actorName: null,
    ...over,
  };
}

describe("groupNotifications", () => {
  it("splits into Today and Earlier by the local day, keeping order", () => {
    const rows = [
      { id: "a", created_at: "2026-11-14T16:00:00Z" },
      { id: "b", created_at: "2026-11-14T05:30:00Z" }, // 12:30 AM local, still today
      { id: "c", created_at: "2026-11-14T04:30:00Z" }, // 11:30 PM local yesterday
      { id: "d", created_at: "2026-11-01T12:00:00Z" },
    ];
    const groups = groupNotifications(rows, NOW, "America/New_York");
    expect(groups.map((g) => g.title)).toEqual(["Today", "Earlier"]);
    expect(groups[0]!.items.map((r) => r.id)).toEqual(["a", "b"]);
    expect(groups[1]!.items.map((r) => r.id)).toEqual(["c", "d"]);
  });

  it("leaves out empty groups", () => {
    expect(groupNotifications([], NOW, "UTC")).toEqual([]);
    const only = groupNotifications([{ created_at: "2026-11-10T00:00:00Z" }], NOW, "UTC");
    expect(only.map((g) => g.key)).toEqual(["earlier"]);
  });

  it("puts unparseable dates in Earlier", () => {
    const groups = groupNotifications([{ created_at: "nope" }], NOW, "UTC");
    expect(groups.map((g) => g.key)).toEqual(["earlier"]);
  });
});

describe("notificationCopy", () => {
  it("confirms going with when and where", () => {
    const c = notificationCopy(
      item("rsvp_confirmed", { payload: { ...item("rsvp_confirmed").payload, status: "going" } }),
      NOW,
    );
    expect(c.title).toBe("You're going to Pickup soccer");
    expect(c.body).toBe("Sun, Nov 15 · 4:00 to 6:00 PM · Piedmont Park");
  });

  it("confirms the waitlist differently", () => {
    const c = notificationCopy(
      item("rsvp_confirmed", { payload: { title: "Run club", status: "waitlisted" } }),
      NOW,
    );
    expect(c).toEqual({
      title: "You're on the waitlist for Run club",
      body: "We'll tell you if a spot opens.",
    });
  });

  it("counts batched joins", () => {
    const one = notificationCopy(
      item("attendee_joined", { actorName: "Maya", payload: { title: "Run club", count: 1 } }),
      NOW,
    );
    expect(one.title).toBe("Maya joined Run club");
    const two = notificationCopy(
      item("attendee_joined", { actorName: "Maya", payload: { title: "Run club", count: 2 } }),
      NOW,
    );
    expect(two.title).toBe("Maya and 1 other joined Run club");
    const many = notificationCopy(
      item("attendee_joined", { payload: { title: "Run club", count: 4 } }),
      NOW,
    );
    expect(many.title).toBe("Someone and 3 others joined Run club");
  });

  it("names what changed on an update", () => {
    const base = item("event_updated").payload;
    const kinds: [string[], string][] = [
      [["time"], "Pickup soccer has a new time"],
      [["place"], "Pickup soccer has a new place"],
      [["time", "place"], "Pickup soccer has a new time and place"],
    ];
    for (const [changed, title] of kinds) {
      expect(
        notificationCopy(item("event_updated", { payload: { ...base, changed } }), NOW).title,
      ).toBe(title);
    }
  });

  it("shows the cancel reason, the series size and the deleted-host case", () => {
    const base = item("event_cancelled").payload;
    expect(
      notificationCopy(item("event_cancelled", { payload: { ...base, reason: "Rain" } }), NOW),
    ).toEqual({ title: "Pickup soccer is cancelled", body: "Rain" });
    expect(
      notificationCopy(
        item("event_cancelled", { payload: { ...base, reason: null, occurrences: 4 } }),
        NOW,
      ).title,
    ).toBe("Pickup soccer is cancelled (4 dates)");
    expect(
      notificationCopy(
        item("event_cancelled", { payload: { ...base, reason: "host_deleted" } }),
        NOW,
      ).body,
    ).toBe("The host closed their account.");
  });

  it("covers every kind with a title and no student-only wording", () => {
    const kinds: NotificationKind[] = [
      "rsvp_confirmed",
      "attendee_joined",
      "waitlist_promoted",
      "rsvp_approved",
      "event_reminder_day",
      "event_reminder_2h",
      "event_cancelled",
      "event_updated",
      "checkin_prompt",
      "hub_new_event",
      "broadcast",
      "chapter_claim_update",
      "blocked_attendee",
    ];
    for (const k of kinds) {
      const c = notificationCopy(item(k), NOW);
      expect(c.title.length).toBeGreaterThan(0);
      expect(`${c.title} ${c.body ?? ""}`).not.toMatch(/student|campus|GSU|Georgia State/i);
    }
  });

  it("explains a plan our moderators took down", () => {
    expect(
      notificationCopy(
        item("event_cancelled", { payload: { title: "Run club", reason: "moderator_removed" } }),
        NOW,
      ).body,
    ).toBe("Our moderators took this plan down.");
  });

  it("shows the broadcast body and sender", () => {
    const c = notificationCopy(
      item("broadcast", {
        actorName: "Sam",
        payload: { title: "Run club", body: "Meet at the gate" },
      }),
      NOW,
    );
    expect(c).toEqual({ title: "Sam about Run club", body: "Meet at the gate" });
  });

  it("words claim reviews for both outcomes", () => {
    const ok = notificationCopy(
      item("chapter_claim_update", {
        event_id: null,
        chapter: { slug: "soccer-o4w", name: "Soccer · Old Fourth Ward" },
        payload: { status: "approved" },
      }),
      NOW,
    );
    expect(ok).toEqual({
      title: "Your chapter claim was approved",
      body: "You now organize Soccer · Old Fourth Ward.",
    });
    const no = notificationCopy(
      item("chapter_claim_update", {
        event_id: null,
        payload: { status: "rejected", proposed_name: "Run club East", hub_name: "Running" },
      }),
      NOW,
    );
    expect(no).toEqual({
      title: "Your chapter claim wasn't approved",
      body: "About Run club East in Running.",
    });
  });
});

describe("notificationLink", () => {
  it("opens the plan for event kinds", () => {
    expect(notificationLink(item("event_reminder_2h"))).toEqual({
      to: "/events/$id",
      params: { id: "ev-1" },
    });
  });

  it("opens the chapter for an approved claim and the hub otherwise", () => {
    const approved = item("chapter_claim_update", {
      event_id: null,
      chapter: { slug: "soccer-o4w", name: "x" },
      payload: { status: "approved" },
    });
    expect(notificationLink(approved)).toEqual({
      to: "/chapters/$slug",
      params: { slug: "soccer-o4w" },
    });
    const slugOnly = item("chapter_claim_update", {
      event_id: null,
      payload: { status: "approved", chapter_slug: "from-payload" },
    });
    expect(notificationLink(slugOnly)).toEqual({
      to: "/chapters/$slug",
      params: { slug: "from-payload" },
    });
    const rejected = item("chapter_claim_update", {
      event_id: null,
      payload: { status: "rejected" },
    });
    expect(notificationLink(rejected)).toEqual({ to: "/hubs/$slug", params: { slug: "soccer" } });
    expect(notificationLink({ ...rejected, hub: null })).toBeNull();
  });

  it("falls back to the chapter, then the hub, when there is no event", () => {
    expect(
      notificationLink(
        item("hub_new_event", { event_id: null, chapter: { slug: "c1", name: "C" } }),
      ),
    ).toEqual({ to: "/chapters/$slug", params: { slug: "c1" } });
    expect(notificationLink(item("hub_new_event", { event_id: null }))).toEqual({
      to: "/hubs/$slug",
      params: { slug: "soccer" },
    });
  });
});

describe("parsePayload", () => {
  it("drops wrong types and non-objects", () => {
    expect(parsePayload(null)).toEqual({});
    expect(parsePayload([1])).toEqual({});
    const p = parsePayload({ title: 3, count: "2", changed: ["time", 4], body: "hi" });
    expect(p.title).toBeUndefined();
    expect(p.count).toBeUndefined();
    expect(p.changed).toEqual(["time"]);
    expect(p.body).toBe("hi");
  });
});

describe("small helpers", () => {
  it("badgeLabel caps at 9+", () => {
    expect(badgeLabel(0)).toBeNull();
    expect(badgeLabel(-1)).toBeNull();
    expect(badgeLabel(3)).toBe("3");
    expect(badgeLabel(10)).toBe("9+");
  });

  it("shortAgo", () => {
    expect(shortAgo("2026-11-14T16:59:40Z", NOW)).toBe("Just now");
    expect(shortAgo("2026-11-14T16:55:00Z", NOW)).toBe("5m");
    expect(shortAgo("2026-11-14T14:00:00Z", NOW)).toBe("3h");
    expect(shortAgo("2026-11-13T12:00:00Z", NOW)).toBe("Yesterday");
    expect(shortAgo("bad", NOW)).toBe("");
  });

  it("time inputs round-trip", () => {
    expect(toTimeInput("22:00:00")).toBe("22:00");
    expect(toTimeInput(null)).toBe("");
    expect(fromTimeInput("07:30")).toBe("07:30:00");
    expect(fromTimeInput("25:00")).toBeNull();
    expect(fromTimeInput("")).toBeNull();
  });

  it("broadcastOpen until a day after the end", () => {
    expect(broadcastOpen({ status: "published", ends_at: "2026-11-13T18:00:00Z" }, NOW)).toBe(true);
    expect(broadcastOpen({ status: "published", ends_at: "2026-11-13T16:00:00Z" }, NOW)).toBe(
      false,
    );
    expect(broadcastOpen({ status: "cancelled", ends_at: "2026-11-20T16:00:00Z" }, NOW)).toBe(
      false,
    );
  });

  it("broadcast copy", () => {
    expect(broadcastErrorMessage({ message: "broadcast_limit" })).toMatch(/3 messages/);
    expect(broadcastErrorMessage({ message: "body_length" })).toBe(
      "Messages are 1 to 500 characters.",
    );
    expect(broadcastErrorMessage(new Error("weird"))).toBe("Couldn't send that. Try again.");
    expect(broadcastSentMessage(0)).toBe("Sent. No one else is on this plan yet.");
    expect(broadcastSentMessage(1)).toBe("Sent to 1 person.");
    expect(broadcastSentMessage(5)).toBe("Sent to 5 people.");
  });
});

describe("coaching notifications (migration 60)", () => {
  const BOOKING = "0b9a5f3e-1c2d-4e5f-8a9b-0c1d2e3f4a5b";
  it("booking kinds link to the booking, reviews to the coach page", () => {
    const b = item("booking_confirmed", {
      event_id: null,
      hub: null,
      chapter: null,
      payload: parsePayload({ booking_id: BOOKING, title: "Tennis" }),
    });
    expect(notificationLink(b)).toEqual({ to: "/bookings/$id", params: { id: BOOKING } });
    expect(
      notificationLink({
        ...b,
        kind: "booking_requested",
        payload: parsePayload({ booking_id: "x" }),
      }),
    ).toEqual({ to: "/bookings" });
    expect(
      notificationLink({
        ...b,
        kind: "review_received",
        payload: parsePayload({ coach_handle: "sam_c" }),
      }),
    ).toEqual({ to: "/coaches/$handle", params: { handle: "sam_c" } });
    expect(notificationLink({ ...b, kind: "coach_payout_action", payload: {} })).toEqual({
      to: "/coach/payouts",
    });
  });
  it("copy names the session, never a note or an amount", () => {
    const base = item("booking_declined", {
      payload: parsePayload({ title: "Tennis", reason: "slot_taken" }),
    });
    expect(notificationCopy(base, NOW).title).toBe("That time was just taken");
    const c = notificationCopy(
      {
        ...base,
        kind: "booking_cancelled",
        payload: parsePayload({ title: "Tennis", reason: "coach", refund_minor: 4000 }),
      },
      NOW,
    );
    expect(c.title).toBe("Tennis is cancelled");
    expect(c.body).toBe("The coach cancelled. A refund is on its way.");
    expect(c.body).not.toMatch(/\$|40/);
    expect(
      notificationCopy(
        {
          ...base,
          kind: "booking_requested",
          actorName: "Ana",
          payload: parsePayload({ title: "Tennis" }),
        },
        NOW,
      ).title,
    ).toBe("Ana asked to book Tennis");
  });
});

describe("moderator alerts (migration 77)", () => {
  it("names the queue and opens it", () => {
    const cs = item("report_new", { event_id: null, payload: parsePayload({ priority: 0 }) });
    expect(notificationCopy(cs, NOW).title).toBe("New child-safety report");
    expect(notificationLink(cs)).toEqual({ to: "/admin/reports" });
    const td = item("takedown_new", {
      event_id: null,
      payload: parsePayload({ queue: "ncii", minor: true }),
    });
    expect(notificationCopy(td, NOW).title).toContain("may show a minor");
    expect(notificationLink(td)).toEqual({ to: "/admin/takedowns" });
    const due = item("moderation_due", {
      event_id: null,
      payload: parsePayload({ reports_overdue: 2, takedowns_due: 1, images_waiting: 0 }),
    });
    expect(notificationCopy(due, NOW).body).toBe(
      "2 reports overdue. 1 takedowns due within 4 hours",
    );
    expect(notificationLink(due)).toEqual({ to: "/admin" });
  });

  it("reads the alert name, so collector and ops alerts have a body", () => {
    const ops = item("ops_alert", {
      event_id: null,
      payload: parsePayload({ alert: "no_upcoming_events" }),
    });
    expect(notificationCopy(ops, NOW).body).toContain("no upcoming plans");
    const down = item("ops_alert", {
      event_id: null,
      payload: parsePayload({ alert: "site_down", count: 2 }),
    });
    expect(notificationCopy(down, NOW).body).toContain("uptime check");
    const cap = item("ops_alert", {
      event_id: null,
      payload: parsePayload({ alert: "geo_search_cap", count: 1100 }),
    });
    expect(notificationCopy(cap, NOW).body).toContain("Address search");
    const col = item("collector_alert", {
      event_id: null,
      payload: parsePayload({ alert: "sources_stale" }),
    });
    expect(notificationCopy(col, NOW).body).toContain("not read");
  });

  // Migration 85. How many comes first: the inbox row shows two lines of the body.
  it("says which jobs or sources a collector alert is about", () => {
    const body = (payload: Record<string, unknown>) =>
      notificationCopy(
        item("collector_alert", { event_id: null, payload: parsePayload(payload) }),
        NOW,
      ).body;
    expect(body({ alert: "jobs_overdue", count: 2, names: "ingest, verify" })).toBe(
      "Jobs not run on time (2): Nightly events read, Organizer checks.",
    );
    expect(body({ alert: "jobs_overdue", count: 1, names: "a_new_job" })).toBe(
      "Jobs not run on time (1): a_new_job.",
    );
    expect(body({ alert: "sources_stale", count: 1, names: "Piedmont Park" })).toBe(
      "Sources not read on time (1): Piedmont Park.",
    );
    // names holds at most three: exactly three has no "more", four has one more.
    expect(body({ alert: "sources_stale", count: 3, names: "A, B, C" })).toBe(
      "Sources not read on time (3): A, B, C.",
    );
    expect(body({ alert: "sources_stale", count: 4, names: "A, B, C" })).toBe(
      "Sources not read on time (4): A, B, C and 1 more.",
    );
    expect(body({ alert: "sources_stale", count: 40, names: "A, B, C" })).toBe(
      "Sources not read on time (40): A, B, C and 37 more.",
    );
    // The database counts a list it cuts at 100, so 100 is "100 or more" and 99 is exact.
    expect(body({ alert: "sources_stale", count: 99, names: "A, B, C" })).toBe(
      "Sources not read on time (99): A, B, C and 96 more.",
    );
    expect(body({ alert: "sources_stale", count: 100, names: "A, B, C" })).toBe(
      "Sources not read on time (100 or more): A, B, C and at least 97 more.",
    );
    expect(body({ alert: "sources_failing", count: 100, names: "A, B, C" })).toBe(
      "Failing sources (100 or more): A, B, C and at least 97 more. Each read nothing 7 runs in a row or had an event that could not be saved.",
    );
    // The alert is sent for a streak of 7 and for a single event that could not be saved, so
    // the sentence claims neither on its own.
    expect(
      body({ alert: "sources_failing", count: 5, names: "Piedmont Park, Park Pride, BeltLine" }),
    ).toBe(
      "Failing sources (5): Piedmont Park, Park Pride, BeltLine and 2 more. Each read nothing 7 runs in a row or had an event that could not be saved.",
    );
    expect(body({ alert: "sources_failing", count: 1, names: "Piedmont Park" })).toBe(
      "Failing sources (1): Piedmont Park. Each read nothing 7 runs in a row or had an event that could not be saved.",
    );
    // A notice from before migration 85 has a count only.
    expect(body({ alert: "sources_failing", count: 2 })).toBe("Some event sources keep failing.");
    expect(body({ alert: "jobs_overdue", count: 3 })).toBe("A collector job has not run on time.");
    expect(body({ alert: "gate_expired", count: 1 })).toContain("quality gate");
  });

  it("says how many server calls failed and how, and which scheduled jobs", () => {
    const body = (payload: Record<string, unknown>) =>
      notificationCopy(item("ops_alert", { event_id: null, payload: parsePayload(payload) }), NOW)
        .body;
    expect(body({ alert: "http_errors", count: 11, total: 22, top: "timeout" })).toBe(
      "11 of 22 server calls failed in the last 6 hours (mostly timeouts).",
    );
    expect(body({ alert: "http_errors", count: 4, total: 5, top: "503" })).toBe(
      "4 of 5 server calls failed in the last 6 hours (mostly HTTP 503).",
    );
    expect(body({ alert: "http_errors", count: 3, total: 3, top: "error" })).toBe(
      "3 of 3 server calls failed in the last 6 hours (mostly connection errors).",
    );
    // Anything else in top is left out, never shown as it came.
    expect(body({ alert: "http_errors", count: 3, total: 3, top: "<b>x</b>" })).toBe(
      "3 of 3 server calls failed in the last 6 hours.",
    );
    // The day the runs failed on, how many jobs, and up to three of their names. count is the
    // failed runs and is not shown.
    expect(
      body({
        alert: "cron_failures",
        day: "2026-12-23",
        count: 9,
        jobs: 2,
        names: "recs-embed, import-feed-7",
      }),
    ).toBe("2 scheduled jobs failed on Dec 23 (UTC): recs-embed, import-feed-7.");
    expect(
      body({ alert: "cron_failures", day: "2026-12-23", count: 9, jobs: 5, names: "a, b, c" }),
    ).toBe("5 scheduled jobs failed on Dec 23 (UTC): a, b, c and 2 more.");
    // The day is a UTC day and is shown as that day whatever the reader's own time zone.
    expect(
      body({ alert: "cron_failures", day: "2026-01-01", count: 1, jobs: 1, names: "recs-embed" }),
    ).toBe("1 scheduled job failed on Jan 1 (UTC): recs-embed.");
    // A day that is not a date is left out, never shown as it came.
    expect(body({ alert: "cron_failures", day: "<b>today</b>", jobs: 1, names: "a" })).toBe(
      "1 scheduled job failed in the last day: a.",
    );
    expect(body({ alert: "cron_failures", day: "2026-13-45", jobs: 2, names: "a, b" })).toBe(
      "2 scheduled jobs failed in the last day: a, b.",
    );
    // Notices from before migration 85, or its first draft (names without day and jobs).
    expect(body({ alert: "cron_failures", count: 2, names: "recs-embed, import-feed-7" })).toBe(
      "Scheduled jobs failed in the last day: recs-embed, import-feed-7.",
    );
    expect(body({ alert: "http_errors", count: 2 })).toBe("Server calls failed in the last day.");
    expect(body({ alert: "cron_failures", count: 1 })).toBe(
      "Scheduled jobs failed in the last day.",
    );
  });

  // Migration 86.
  it("says which job starts failed and how, what got no answer, and which scorecard", () => {
    const body = (payload: Record<string, unknown>) =>
      notificationCopy(item("ops_alert", { event_id: null, payload: parsePayload(payload) }), NOW)
        .body;
    // The jobs are named as on the health page; the most common answer says what to look at.
    expect(
      body({
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 3,
        top: "401",
        names: "discovery, first_night, ingest_new, verify",
      }),
    ).toBe(
      "3 job starts failed on Dec 23 (UTC), mostly HTTP 401 (token refused): Source discovery, First read of a new region, Hourly read of new regions, Organizer checks.",
    );
    expect(
      body({ alert: "job_start_failed", day: "2026-12-23", count: 1, top: "422", names: "ingest" }),
    ).toBe(
      "1 job start failed on Dec 23 (UTC), mostly HTTP 422 (inputs not accepted): Nightly events read.",
    );
    expect(
      body({ alert: "job_start_failed", day: "2026-12-23", count: 1, top: "403", names: "verify" }),
    ).toBe(
      "1 job start failed on Dec 23 (UTC), mostly HTTP 403 (token not allowed): Organizer checks.",
    );
    expect(
      body({ alert: "job_start_failed", day: "2026-12-23", count: 1, top: "404", names: "verify" }),
    ).toBe("1 job start failed on Dec 23 (UTC), mostly HTTP 404 (not found): Organizer checks.");
    expect(
      body({ alert: "job_start_failed", day: "2026-12-23", count: 4, top: "502", names: "verify" }),
    ).toBe("4 job starts failed on Dec 23 (UTC), mostly HTTP 502: Organizer checks.");
    expect(
      body({
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 3,
        top: "timeout",
        names: "verify",
      }),
    ).toBe("3 job starts failed on Dec 23 (UTC), mostly timeouts: Organizer checks.");
    expect(
      body({
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 3,
        top: "error",
        names: "verify",
      }),
    ).toBe("3 job starts failed on Dec 23 (UTC), mostly connection errors: Organizer checks.");
    // Anything unexpected in top, day or count is left out, never shown as it came; a job the
    // app does not know keeps its name.
    expect(
      body({
        alert: "job_start_failed",
        day: "<b>x</b>",
        count: 0,
        top: "<b>x</b>",
        names: "later_job",
      }),
    ).toBe("Job starts failed in the last day: later_job.");
    expect(body({ alert: "job_start_failed" })).toBe(
      "The database could not start a job on GitHub.",
    );

    expect(body({ alert: "calls_unanswered", count: 5 })).toBe(
      "5 calls from the database got no answer in the last 3 hours. Its sender may be stuck, which also holds email and push.",
    );
    expect(body({ alert: "calls_unanswered" })).toBe(
      "Calls from the database got no answer in the last 3 hours. Its sender may be stuck, which also holds email and push.",
    );

    expect(body({ alert: "scorecard_missed", week: "2026-12-14", status: "skipped_no_key" })).toBe(
      "Last week's scorecard (week of Dec 14) was not sent: the email key or address is not set.",
    );
    expect(body({ alert: "scorecard_missed", week: "2026-12-14", status: "failed" })).toBe(
      "Last week's scorecard (week of Dec 14) was not sent: sending failed.",
    );
    expect(body({ alert: "scorecard_missed", week: "2026-12-14", status: "none" })).toBe(
      "Last week's scorecard (week of Dec 14) was not sent: it did not run.",
    );
    expect(body({ alert: "scorecard_missed", week: "soon", status: "<b>x</b>" })).toBe(
      "Last week's scorecard was not sent.",
    );
  });

  // Migration 84.
  it("names a new organizer sign-up and opens the Organizers list", () => {
    const one = item("organizer_signup_new", {
      event_id: null,
      payload: parsePayload({
        reference: "OS-1A2B3C4D",
        group: "Tempe Run Club",
        activity: "Social 5K",
        city: "Tempe",
        more: false,
      }),
    });
    expect(notificationCopy(one, NOW)).toEqual({
      title: "New organizer sign-up: Tempe Run Club",
      body: "Social 5K in Tempe",
    });
    expect(notificationLink(one)).toEqual({ to: "/admin/organizers" });
    const more = item("organizer_signup_new", {
      event_id: null,
      payload: parsePayload({ more: true }),
    });
    expect(notificationCopy(more, NOW).title).toBe("More organizer sign-ups came in");
  });
});
