import { assert, assertEquals, assertStringIncludes } from "jsr:@std/assert@1.0.19";
import {
  type ClaimedNotification,
  copyFor,
  escapeHtml,
  formatWhen,
  oneLine,
  pathFor,
  render,
} from "./templates.ts";

const links = { appUrl: "https://app.example.com", siteUrl: "https://example.com" };
const EVENT = "11111111-2222-4333-8444-555555555555";

function n(over: Partial<ClaimedNotification>): ClaimedNotification {
  return {
    id: "aaaaaaaa-2222-4333-8444-555555555555",
    kind: "rsvp_confirmed",
    event_id: EVENT,
    payload: {
      title: "Pickup run",
      starts_at: "2026-11-15T00:00:00Z",
      timezone: "America/Chicago",
      location_hint: "Riverside",
    },
    actor_name: null,
    hub: null,
    chapter: null,
    email: { to: "a@example.com", unsubscribe_token: "tok.en" },
    push: null,
    ...over,
  };
}

Deno.test("escapeHtml covers the five characters", () => {
  assertEquals(
    escapeHtml(`<a href="x">'&'</a>`),
    "&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;",
  );
});

Deno.test("a host's message and a plan title are escaped in HTML, plain in text", () => {
  const r = render(
    n({
      kind: "broadcast",
      actor_name: "<b>Sam</b>",
      payload: {
        title: `Run <script>alert(1)</script>`,
        body: `Bring "water" & <img src=x onerror=alert(1)>`,
      },
    }),
    links,
  );
  assert(!r.html.includes("<script>"));
  assert(!r.html.includes("<img"));
  assert(!r.html.includes("<b>Sam"));
  assertStringIncludes(r.html, "&lt;script&gt;");
  assertStringIncludes(r.html, "&quot;water&quot; &amp; &lt;img");
  assertStringIncludes(r.text, `Bring "water" & <img src=x onerror=alert(1)>`);
  assertEquals(r.subject, "<b>Sam</b> about Run <script>alert(1)</script>");
});

Deno.test("subjects are one line (no header injection)", () => {
  const r = render(n({ payload: { title: "Run\r\nBcc: x@example.com" } }), links);
  assert(!/[\r\n]/.test(r.subject));
  assertEquals(oneLine("a\u0000b\n\nc"), "a b c");
});

Deno.test("List-Unsubscribe points at the one-click route; the footer links the page", () => {
  const r = render(n({}), links);
  assertEquals(r.headers["List-Unsubscribe"], "<https://example.com/api/unsubscribe?t=tok.en>");
  assertEquals(r.headers["List-Unsubscribe-Post"], "List-Unsubscribe=One-Click");
  assertStringIncludes(r.text, "https://example.com/unsubscribe?t=tok.en");
  assertStringIncludes(r.html, "https://example.com/unsubscribe?t=tok.en");
  assertStringIncludes(r.text, "https://app.example.com/you/notifications");
});

Deno.test("coarse location only, in the plan's timezone", () => {
  const c = copyFor(n({}));
  assertEquals(c.title, "You're going to Pickup run");
  assertEquals(c.body, "Sat, Nov 14, 6:00 PM · Riverside");
  assertEquals(formatWhen("2026-11-15T00:00:00Z", "Not/AZone"), "Sun, Nov 15, 12:00 AM UTC");
});

Deno.test("links stay inside the app", () => {
  assertEquals(pathFor(n({})), `/events/${EVENT}`);
  assertEquals(pathFor(n({ event_id: "../../x" })), "/inbox");
  assertEquals(
    pathFor(
      n({
        kind: "chapter_claim_update",
        event_id: null,
        payload: { status: "approved", chapter_slug: "run-club" },
      }),
    ),
    "/chapters/run-club",
  );
  assertEquals(render(n({}), links).push.url, `/events/${EVENT}`);
});

Deno.test("copy names no audience or city (D-040)", () => {
  const kinds = [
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
    "message",
    "message_request",
    "booking_requested",
    "booking_confirmed",
    "booking_declined",
    "booking_cancelled",
    "booking_payment_due",
    "booking_reminder_day",
    "booking_reminder_2h",
    "booking_review_prompt",
    "booking_no_show",
    "review_received",
    "review_reply",
    "coach_payout_action",
  ];
  for (const kind of kinds) {
    const r = render(n({ kind, payload: {} }), links);
    assert(!/student|campus|atlanta|georgia|gsu/i.test(r.text), kind);
  }
});

Deno.test("chat notices name the sender or room, never the text, and open the chat", () => {
  const conv = "00000000-0000-4000-8000-000000000001";
  const dm = render(
    n({
      kind: "message",
      event_id: null,
      actor_name: "Sam",
      payload: { conversation_id: conv, count: 1, seq: 4 },
    }),
    links,
  );
  assertEquals(dm.subject, "New message from Sam");
  assertEquals(dm.push.url, `/chats/${conv}`);
  assertEquals(dm.push.tag, `message:${conv}`);
  const group = render(
    n({
      kind: "message",
      event_id: null,
      actor_name: "Sam",
      payload: { conversation_id: conv, count: 3, title: "Thursday climbers", body: "secret" },
    }),
    links,
  );
  assertEquals(group.subject, "3 new messages in Thursday climbers");
  assert(!group.text.includes("secret"));
  const req = render(
    n({ kind: "message_request", event_id: null, actor_name: null, payload: {} }),
    links,
  );
  assertEquals(req.push.url, "/chats?tab=requests");
});

Deno.test("booking notices open the booking, review notices the coach page, never the note", () => {
  const booking = "00000000-0000-4000-8000-0000000000b1";
  const base = { event_id: null, actor_name: "Sam" };
  const req = render(
    n({
      ...base,
      kind: "booking_requested",
      payload: {
        booking_id: booking,
        title: "Tennis, one hour",
        starts_at: "2027-01-09T15:00:00Z",
        timezone: "Europe/Berlin",
        client_note: "secret",
      },
    }),
    links,
  );
  assertEquals(req.subject, "Sam asked to book Tennis, one hour");
  assertStringIncludes(req.text, "Sat, Jan 9, 4:00 PM");
  assert(!req.text.includes("secret"));
  assertEquals(req.push.url, `/bookings/${booking}`);
  assertEquals(req.push.tag, `booking_requested:${booking}`);
  const taken = render(
    n({
      ...base,
      kind: "booking_declined",
      payload: { booking_id: booking, title: "Tennis", reason: "slot_taken" },
    }),
    links,
  );
  assertEquals(taken.subject, "That time was just taken");
  const cancelled = render(
    n({
      ...base,
      kind: "booking_cancelled",
      payload: { booking_id: booking, title: "Tennis", reason: "coach", refund_minor: 4000 },
    }),
    links,
  );
  assertEquals(cancelled.subject, "Tennis is cancelled");
  assertStringIncludes(cancelled.text, "The coach cancelled. A refund is on its way.");
  assert(!cancelled.subject.includes("40") && !cancelled.push.body.includes("40"));
  const fallback = render(
    n({
      ...base,
      kind: "booking_payment_due",
      payload: { booking_id: booking, title: "Tennis", fallback: "off_platform" },
    }),
    links,
  );
  assertStringIncludes(fallback.text, "Agree on how you'll pay before you meet.");
  const review = render(
    n({
      ...base,
      kind: "review_received",
      payload: { booking_id: booking, title: "Tennis", coach_handle: "sam_coach" },
    }),
    links,
  );
  assertEquals(review.push.url, "/coaches/sam_coach");
  const bad = render(
    n({ ...base, kind: "review_reply", payload: { coach_handle: "../x" } }),
    links,
  );
  assertEquals(bad.push.url, "/bookings");
  assertEquals(
    pathFor({ kind: "coach_payout_action", event_id: null, payload: {}, hub: null, chapter: null }),
    "/coach/payouts",
  );
  assertEquals(
    pathFor({
      kind: "coach_payout_action",
      event_id: null,
      payload: { reason: "dispute", booking_id: booking },
      hub: null,
      chapter: null,
    }),
    `/bookings/${booking}`,
  );
  assertEquals(
    pathFor({
      kind: "booking_confirmed",
      event_id: null,
      payload: { booking_id: "nope" },
      hub: null,
      chapter: null,
    }),
    "/bookings",
  );
});

// Migration 77 (launch audit H2, M13).
Deno.test("moderator alerts name the queue and open it", () => {
  const cs = n({
    kind: "report_new",
    event_id: null,
    payload: { priority: 0, due_at: "2026-11-15T04:00:00Z" },
  });
  assertEquals(copyFor(cs).title, "New child-safety report");
  assertStringIncludes(copyFor(cs).body ?? "", "4 hours");
  assertEquals(pathFor(cs), "/admin/reports");
  const td = n({ kind: "takedown_new", event_id: null, payload: { queue: "ncii", minor: true } });
  assertStringIncludes(copyFor(td).title, "may show a minor");
  assertEquals(pathFor(td), "/admin/takedowns");
  const due = n({
    kind: "moderation_due",
    event_id: null,
    payload: { reports_overdue: 2, takedowns_due: 1, images_waiting: 0 },
  });
  assertEquals(copyFor(due).body, "2 reports overdue. 1 takedowns due within 4 hours");
  assertEquals(pathFor(due), "/admin");
  const ops = n({ kind: "ops_alert", event_id: null, payload: { alert: "no_upcoming_events" } });
  assertStringIncludes(copyFor(ops).body ?? "", "no upcoming plans");
  const down = n({ kind: "ops_alert", event_id: null, payload: { alert: "site_down", count: 2 } });
  assertStringIncludes(copyFor(down).body ?? "", "uptime check");
  const cap = n({
    kind: "ops_alert",
    event_id: null,
    payload: { alert: "geo_search_cap", count: 1100 },
  });
  assertStringIncludes(copyFor(cap).body ?? "", "Address search");
  assertEquals(pathFor(ops), "/admin/health");
});

// Migration 85.
Deno.test("a health alert says how many calls failed and how, and which jobs", () => {
  const body = (payload: Record<string, unknown>) =>
    copyFor(n({ kind: "ops_alert", event_id: null, payload })).body;
  assertEquals(
    body({ alert: "http_errors", count: 11, total: 22, top: "timeout" }),
    "11 of 22 server calls failed in the last 6 hours (mostly timeouts). Check the function logs.",
  );
  assertEquals(
    body({ alert: "http_errors", count: 4, total: 5, top: "503" }),
    "4 of 5 server calls failed in the last 6 hours (mostly HTTP 503). Check the function logs.",
  );
  assertEquals(
    body({ alert: "http_errors", count: 3, total: 3, top: "see https://example.org" }),
    "3 of 3 server calls failed in the last 6 hours. Check the function logs.",
  );
  // The day the runs failed on, how many jobs, and up to three of their names.
  assertEquals(
    body({
      alert: "cron_failures",
      day: "2026-12-23",
      count: 9,
      jobs: 2,
      names: "recs-embed,\nimport-feed-7",
    }),
    "2 scheduled jobs failed on Dec 23 (UTC): recs-embed, import-feed-7. Check cron.job_run_details.",
  );
  assertEquals(
    body({ alert: "cron_failures", day: "2026-12-23", count: 9, jobs: 5, names: "a, b, c" }),
    "5 scheduled jobs failed on Dec 23 (UTC): a, b, c and 2 more. Check cron.job_run_details.",
  );
  assertEquals(
    body({ alert: "cron_failures", day: "2026-01-01", count: 1, jobs: 1, names: "recs-embed" }),
    "1 scheduled job failed on Jan 1 (UTC): recs-embed. Check cron.job_run_details.",
  );
  assertEquals(
    body({ alert: "cron_failures", day: "see https://example.org", jobs: 3, names: "a, b, c" }),
    "3 scheduled jobs failed in the last day: a, b, c. Check cron.job_run_details.",
  );
  // Names without a day and a job count (the first draft of migration 85).
  assertEquals(
    body({ alert: "cron_failures", count: 2, names: "recs-embed,\nimport-feed-7" }),
    "Scheduled jobs failed in the last day: recs-embed, import-feed-7. Check cron.job_run_details.",
  );
  // Queued before migration 85: a count only.
  assertEquals(
    body({ alert: "http_errors", count: 2 }),
    "Server calls failed in the last day. Check the function logs.",
  );
  assertEquals(
    body({ alert: "cron_failures", count: 1 }),
    "Scheduled jobs failed in the last day. Check cron.job_run_details.",
  );
});

// Migration 86.
Deno.test(
  "a health alert names the job starts that failed, calls unanswered and a missing scorecard",
  () => {
    const body = (payload: Record<string, unknown>) =>
      copyFor(n({ kind: "ops_alert", event_id: null, payload })).body;
    assertEquals(
      body({
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 3,
        top: "401",
        names: "discovery, first_night,\ningest_new, verify",
      }),
      "3 job starts failed on Dec 23 (UTC), mostly HTTP 401 (token refused): Source discovery, First read of a new region, Hourly read of new regions, Organizer checks. See runbook section 10.",
    );
    assertEquals(
      body({ alert: "job_start_failed", day: "2026-12-23", count: 1, top: "422", names: "ingest" }),
      "1 job start failed on Dec 23 (UTC), mostly HTTP 422 (inputs not accepted): Nightly events read. See runbook section 10.",
    );
    assertEquals(
      body({ alert: "job_start_failed", day: "2026-12-23", count: 1, top: "403", names: "verify" }),
      "1 job start failed on Dec 23 (UTC), mostly HTTP 403 (token not allowed): Organizer checks. See runbook section 10.",
    );
    assertEquals(
      body({
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 2,
        top: "404",
        names: "places_files, places_extract",
      }),
      "2 job starts failed on Dec 23 (UTC), mostly HTTP 404 (not found): Place files, OpenStreetMap extract. See runbook section 10.",
    );
    assertEquals(
      body({ alert: "job_start_failed", day: "2026-12-23", count: 4, top: "502", names: "verify" }),
      "4 job starts failed on Dec 23 (UTC), mostly HTTP 502: Organizer checks. See runbook section 10.",
    );
    assertEquals(
      body({
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 3,
        top: "timeout",
        names: "verify",
      }),
      "3 job starts failed on Dec 23 (UTC), mostly timeouts: Organizer checks. See runbook section 10.",
    );
    assertEquals(
      body({
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 3,
        top: "error",
        names: "verify",
      }),
      "3 job starts failed on Dec 23 (UTC), mostly connection errors: Organizer checks. See runbook section 10.",
    );
    // Anything unexpected in top, day or count is left out; an unknown job keeps its name.
    assertEquals(
      body({
        alert: "job_start_failed",
        day: "see https://example.org",
        count: 0,
        top: "see https://example.org",
        names: "later_job",
      }),
      "Job starts failed in the last day: later_job. See runbook section 10.",
    );
    assertEquals(
      body({ alert: "job_start_failed" }),
      "The database could not start a job on GitHub. See runbook section 10.",
    );

    assertEquals(
      body({ alert: "calls_unanswered", count: 5 }),
      "5 calls from the database got no answer in the last 3 hours, so its sender (pg_net) was stuck or slow. If email or push is late, see runbook section 10.",
    );
    assertEquals(
      body({ alert: "calls_unanswered" }),
      "Calls from the database got no answer in the last 3 hours, so its sender (pg_net) was stuck or slow. If email or push is late, see runbook section 10.",
    );

    assertEquals(
      body({ alert: "scorecard_missed", week: "2026-12-14", status: "skipped_no_key" }),
      "Last week's scorecard (week of Dec 14) was not sent: the email key or address is not set. See runbook section 10.",
    );
    assertEquals(
      body({ alert: "scorecard_missed", week: "2026-12-14", status: "failed" }),
      "Last week's scorecard (week of Dec 14) was not sent: sending failed. See runbook section 10.",
    );
    assertEquals(
      body({ alert: "scorecard_missed", week: "2026-12-14", status: "none" }),
      "Last week's scorecard (week of Dec 14) was not sent: it did not run. See runbook section 10.",
    );
    assertEquals(
      body({ alert: "scorecard_missed", week: "soon", status: "see https://example.org" }),
      "Last week's scorecard was not sent. See runbook section 10.",
    );

    // The usual notices fit a push whole (180 characters).
    for (const payload of [
      {
        alert: "job_start_failed",
        day: "2026-12-23",
        count: 3,
        top: "401",
        names: "discovery, verify",
      },
      { alert: "calls_unanswered", count: 12 },
      { alert: "scorecard_missed", week: "2026-12-14", status: "skipped_no_key" },
    ]) {
      const r = render(n({ kind: "ops_alert", event_id: null, payload }), links);
      assert(r.push.body.length < 180);
      assertEquals(r.push.body, body(payload));
      assertStringIncludes(r.text, body(payload) ?? "");
    }
  },
);

Deno.test("a health alert's new body reaches the email and the push as plain text", () => {
  const r = render(
    n({
      kind: "ops_alert",
      event_id: null,
      payload: {
        alert: "cron_failures",
        day: "2026-12-23",
        count: 4,
        jobs: 2,
        names: "send-notifications, <b>places-fill</b>",
      },
    }),
    links,
  );
  const body =
    "2 scheduled jobs failed on Dec 23 (UTC): send-notifications, <b>places-fill</b>. Check cron.job_run_details.";
  assertStringIncludes(r.text, body);
  // In HTML the job name is text, not markup.
  assert(!r.html.includes("<b>places-fill"));
  assertStringIncludes(r.html, "&lt;b&gt;places-fill&lt;/b&gt;");
  // The push carries the whole sentence (it is under the 180-character limit).
  assert(body.length < 180);
  assertEquals(r.push.body, body);

  // A sentence over the limit is cut for the push, not dropped.
  const long = render(
    n({
      kind: "ops_alert",
      event_id: null,
      payload: {
        alert: "cron_failures",
        day: "2026-12-23",
        count: 30,
        jobs: 12,
        names: `${"a".repeat(60)}, ${"b".repeat(60)}, ${"c".repeat(60)}`,
      },
    }),
    links,
  );
  assertStringIncludes(long.text, " and 9 more. Check cron.job_run_details.");
  assert(long.push.body.length <= 180);
  assert(long.push.body.startsWith("12 scheduled jobs failed on Dec 23 (UTC): aaaa"));
});

// Migration 84.
Deno.test("an organizer sign-up names the group and opens the Organizers list", () => {
  const one = n({
    kind: "organizer_signup_new",
    event_id: null,
    payload: {
      reference: "OS-1A2B3C4D",
      group: "Tempe Run Club",
      activity: "Social 5K",
      city: "Tempe",
      more: false,
    },
  });
  assertEquals(copyFor(one).title, "New organizer sign-up: Tempe Run Club");
  assertEquals(copyFor(one).body, "Social 5K in Tempe. Reference OS-1A2B3C4D");
  assertEquals(pathFor(one), "/admin/organizers");
  const more = n({ kind: "organizer_signup_new", event_id: null, payload: { more: true } });
  assertEquals(copyFor(more).title, "More organizer sign-ups came in");
  assertStringIncludes(copyFor(more).body ?? "", "rest of today");
  // The form is public: line breaks typed into a field must not lay out the email body.
  const broken = render(
    n({
      kind: "organizer_signup_new",
      event_id: null,
      payload: {
        reference: "OS-1A2B3C4D",
        group: "Club\nBcc: x@example.com",
        activity: "Yoga\n\nACTION REQUIRED: sign in again\r\nhttps://example.org/a",
        city: "Tempe\u2028Phoenix",
      },
    }),
    links,
  );
  assertEquals(
    copyFor(
      n({
        kind: "organizer_signup_new",
        event_id: null,
        payload: { activity: "Yoga\n\nB", city: "Tempe\tAZ" },
      }),
    ).body,
    "Yoga B in Tempe AZ",
  );
  assert(!broken.subject.includes("\n"));
  assert(!/Yoga\s*\n/.test(broken.text), "the text part keeps a typed line break");
  assert(!/Yoga\s*\n/.test(broken.html), "the HTML part keeps a typed line break");
  assertStringIncludes(
    broken.text,
    "Yoga ACTION REQUIRED: sign in again https://example.org/a in Tempe Phoenix",
  );
  const bare = n({ kind: "organizer_signup_new", event_id: null, payload: {} });
  assertEquals(copyFor(bare).title, "New organizer sign-up");
  assertEquals(copyFor(bare).body, "Open the Organizers list.");
  const html = render(
    n({ kind: "organizer_signup_new", event_id: null, payload: { group: "<b>Club</b>" } }),
    links,
  ).html;
  assert(!html.includes("<b>Club</b>"));
});

Deno.test("the postal address joins the footer only when set", () => {
  const plain = render(n({}), links);
  assert(!plain.text.includes("Activity Planet, "));
  const withAddr = render(n({}), { ...links, postalAddress: "PO Box 1 <Atlanta>" });
  assertStringIncludes(withAddr.text, "Activity Planet, PO Box 1 <Atlanta>");
  assertStringIncludes(withAddr.html, "PO Box 1 &lt;Atlanta&gt;");
});
