import { describe, expect, it, vi } from "vitest";

vi.mock("../supabase", () => ({ supabase: {} }));

const {
  canRemove,
  centroidShare,
  jobLabel,
  parseCollectorHealth,
  removalExplainer,
  startLabel,
  senderHint,
  startsHint,
  startsLines,
} = await import("../collector-admin");
const { queueItemLink, queueItemTab } = await import("../admin");
const { notificationLink } = await import("../notifications");

describe("parseCollectorHealth", () => {
  it("reads the RPC's shape and fills every job", () => {
    const h = parseCollectorHealth({
      generated_at: "2026-11-05T12:00:00Z",
      stale_after_hours: 48,
      sources: [{ lane: "feed", state: "enabled", count: 4 }],
      stale: [{ slug: "a", name: "A", lane: "feed", hours: 30 }],
      failing: [{ slug: "b", name: "B", lane: "page", streak: 3, error: "read_failed" }],
      jobs: {
        ingest: {
          last_run: "2026-11-04T03:00:00Z",
          outcome: "ok",
          overdue: false,
          overdue_after_hours: 36,
        },
        verify: { last_run: null, overdue: false },
      },
      regions: { total: 5, behind: 1 },
      gate: { passed: true, at: "2026-11-01T00:00:00Z", age_days: 4, expired: false },
      discovery_7d: { good: 2, no_events_in_region: 9 },
      geocoding: { upcoming: 10, on_centroid: 4, geocoded: 6, cache_ok: 3, cache_miss: 1 },
      budgets: {
        geoapify_geocode: { used: 300, cap: 300 },
        ticketmaster_calls: { used: 2, cap: null },
      },
      removals_open: 2,
      claims: { pending: 1, verified_unreviewed: 0 },
    });
    expect(h.jobs.map((j) => j.job)).toEqual([
      "ingest",
      "discovery",
      "verify",
      "places_extract",
      "places_files",
    ]);
    expect(h.jobs[0]).toMatchObject({
      lastRun: "2026-11-04T03:00:00Z",
      outcome: "ok",
      overdueAfterHours: 36,
    });
    expect(h.jobs[2]!.lastRun).toBeNull();
    // Migration 85: the limits come from the database; an older answer has none.
    expect(h.staleAfterHours).toBe(48);
    expect(h.jobs[2]!.overdueAfterHours).toBeNull();
    expect(h.discovery7d[0]).toEqual({ outcome: "no_events_in_region", count: 9 });
    expect(h.budgets).toEqual([
      { source: "geoapify_geocode", used: 300, cap: 300 },
      { source: "ticketmaster_calls", used: 2, cap: null },
    ]);
    expect(centroidShare(h.geocoding)).toBe(40);
    expect(h.gate?.ageDays).toBe(4);
  });
  // Migration 85: a limit is shown only when it is a positive number; anything else reads as
  // "no limit known" and the panel falls back to its general words.
  it("takes a limit only when it is a positive number", () => {
    const withLimit = (stale: unknown, overdue: unknown) =>
      parseCollectorHealth({
        stale_after_hours: stale,
        jobs: { ingest: { last_run: null, overdue: false, overdue_after_hours: overdue } },
      });
    for (const bad of [0, -5, "48", null, Number.NaN, Number.POSITIVE_INFINITY]) {
      const h = withLimit(bad, bad);
      expect(h.staleAfterHours).toBeNull();
      expect(h.jobs[0]!.overdueAfterHours).toBeNull();
    }
    const h = withLimit(48, 24);
    expect(h.staleAfterHours).toBe(48);
    expect(h.jobs[0]!.overdueAfterHours).toBe(24);
  });
  it("survives an empty answer", () => {
    const h = parseCollectorHealth(null);
    expect(h.stale).toEqual([]);
    expect(h.staleAfterHours).toBeNull();
    expect(h.gate).toBeNull();
    expect(centroidShare(h.geocoding)).toBe(0);
    expect(h.geocoding.nominatim).toBe("on");
    // Migration 86: an older database sends no starts.
    expect(h.starts).toBeNull();
  });
});

// Migration 86.
describe("job starts and uptime on the health page", () => {
  const when = (iso: string) => `at ${iso.slice(11, 16)}`;
  const starts = (raw: unknown) => parseCollectorHealth({ starts: raw }).starts!;

  it("reads the database's answer", () => {
    expect(
      starts({
        state: "on",
        last: { job: "verify", at: "2026-12-23T18:07:00Z", outcome: "ok", status: 204 },
        uptime: {
          state: "on",
          at: "2026-12-23T18:16:00Z",
          ok: 1,
          failed: 0,
          lost: 1,
          waiting: 0,
          stuck: true,
        },
      }),
    ).toEqual({
      state: "on",
      last: { job: "verify", at: "2026-12-23T18:07:00Z", outcome: "ok", status: 204 },
      uptime: {
        state: "on",
        at: "2026-12-23T18:16:00Z",
        ok: 1,
        failed: 0,
        lost: 1,
        waiting: 0,
        stuck: true,
      },
    });
    // No start yet, no round yet, and values of the wrong type. A database that does not send
    // lost and stuck yet reads as none lost and not stuck.
    expect(starts({ state: "no_token", last: null, uptime: { state: "on", at: null } })).toEqual({
      state: "no_token",
      last: null,
      uptime: { state: "on", at: null, ok: 0, failed: 0, lost: 0, waiting: 0, stuck: false },
    });
    expect(starts({ state: 7, last: { job: "verify" }, uptime: "x" })).toEqual({
      state: "",
      last: null,
      uptime: { state: "", at: null, ok: 0, failed: 0, lost: 0, waiting: 0, stuck: false },
    });
    // Only a real true means stuck.
    for (const notTrue of ["true", 1, null, undefined, {}]) {
      expect(starts({ state: "on", uptime: { state: "on", stuck: notTrue } }).uptime.stuck).toBe(
        false,
      );
    }
    expect(
      starts({ state: "on", last: { job: "verify", at: "2026-12-23T18:07:00Z", status: "204" } })
        .last,
    ).toEqual({ job: "verify", at: "2026-12-23T18:07:00Z", outcome: null, status: null });
    for (const none of [null, undefined, "on", 3, []]) {
      expect(parseCollectorHealth({ starts: none }).starts).toBeNull();
    }
  });

  it("names the starts as the jobs are named", () => {
    expect(startLabel("verify")).toBe("Organizer checks");
    expect(startLabel("ingest_new")).toBe("Hourly read of new regions");
    expect(startLabel("first_night")).toBe("First read of a new region");
    expect(startLabel("later_job")).toBe("later_job");
  });

  it("says whether the database starts the jobs, the last start and the last round", () => {
    const on = startsLines(
      starts({
        state: "on",
        last: { job: "ingest_new", at: "2026-12-23T18:23:00Z", outcome: "ok", status: 204 },
        uptime: { state: "on", at: "2026-12-23T18:31:00Z", ok: 2, failed: 0, waiting: 0 },
      }),
      when,
    );
    expect(on).toEqual([
      { label: "Jobs started by the database", value: "on", warn: false },
      {
        label: "Last start",
        value: "Hourly read of new regions · at 18:23 · accepted",
        warn: false,
      },
      { label: "Uptime check, every 15 minutes", value: "at 18:31 · 2 up", warn: false },
    ]);

    // Before the token is saved: the normal state, not a warning; the uptime check runs anyway.
    const waiting = startsLines(
      starts({
        state: "no_token",
        last: null,
        uptime: { state: "on", at: "2026-12-23T18:31:00Z", ok: 1, failed: 0, waiting: 1 },
      }),
      when,
    );
    expect(waiting).toEqual([
      { label: "Jobs started by the database", value: "waiting for the GitHub token", warn: false },
      {
        label: "Uptime check, every 15 minutes",
        value: "at 18:31 · 1 up · 1 waiting",
        warn: false,
      },
    ]);
    expect(startsHint("no_token")).toContain("GitHub's own schedules");

    // A refused token, a start GitHub answered with an error, a target that is down.
    const bad = startsLines(
      starts({
        state: "refused",
        last: { job: "verify", at: "2026-12-23T18:07:00Z", outcome: "failed", status: 401 },
        uptime: { state: "on", at: "2026-12-23T18:31:00Z", ok: 1, failed: 1, waiting: 0 },
      }),
      when,
    );
    expect(bad).toEqual([
      { label: "Jobs started by the database", value: "GitHub refused the token", warn: true },
      { label: "Last start", value: "Organizer checks · at 18:07 · failed (HTTP 401)", warn: true },
      { label: "Uptime check, every 15 minutes", value: "at 18:31 · 1 up · 1 down", warn: true },
    ]);
    expect(startsHint("refused")).toContain("new token");

    // A token is saved, but it is not one the database can send: a warning, and what to do.
    expect(
      startsLines(starts({ state: "bad_token", last: null, uptime: { state: "on" } }), when)[0],
    ).toEqual({
      label: "Jobs started by the database",
      value: "the saved token cannot be used",
      warn: true,
    });
    expect(startsHint("bad_token")).toContain("paste the token again");

    // A round nobody answered says nothing about the site: shown, and a warning.
    expect(
      startsLines(
        starts({
          state: "on",
          last: null,
          uptime: { state: "on", at: "2026-12-23T18:31:00Z", ok: 1, lost: 1 },
        }),
        when,
      )[2],
    ).toEqual({
      label: "Uptime check, every 15 minutes",
      value: "at 18:31 · 1 up · 1 no answer",
      warn: true,
    });

    // No call gets an answer, and no token is saved: the starter's line cannot say it (nothing
    // is started anyway), so the uptime line warns and one sentence says what it means.
    const silent = starts({
      state: "no_token",
      last: null,
      uptime: { state: "on", at: "2026-12-23T18:31:00Z", waiting: 2, stuck: true },
    });
    expect(startsLines(silent, when)).toEqual([
      { label: "Jobs started by the database", value: "waiting for the GitHub token", warn: false },
      { label: "Uptime check, every 15 minutes", value: "at 18:31 · 2 waiting", warn: true },
    ]);
    expect(senderHint(silent)).toContain("got an answer");
    expect(senderHint(silent)).toContain("section 10");
    // With a token the starter's own state says it, once.
    const paused = starts({
      state: "stuck",
      last: null,
      uptime: { state: "on", at: "2026-12-23T18:31:00Z", lost: 2, stuck: true },
    });
    expect(senderHint(paused)).toBeNull();
    expect(startsLines(paused, when).map((l) => l.warn)).toEqual([true, true]);
    // Answers are coming: nothing to say.
    expect(
      senderHint(starts({ state: "no_token", last: null, uptime: { state: "on", ok: 2 } })),
    ).toBeNull();

    // The database's calls get no answer: starts are paused so that nothing piles up.
    expect(
      startsLines(
        starts({ state: "stuck", last: null, uptime: { state: "on", at: null } }),
        when,
      )[0],
    ).toEqual({
      label: "Jobs started by the database",
      value: "paused, the database's calls get no answer",
      warn: true,
    });
    expect(startsHint("stuck")).toContain("resume by themselves");
    expect(startsHint("on")).toBeNull();
    expect(startsHint("off")).toBeNull();

    const last = (outcome: string | null, status: number | null) =>
      startsLines(
        starts({
          state: "on",
          last: { job: "verify", at: "2026-12-23T18:07:00Z", outcome, status },
          uptime: { state: "on", at: null },
        }),
        when,
      );
    expect(last(null, null)[1]).toEqual({
      label: "Last start",
      value: "Organizer checks · at 18:07 · waiting for the answer",
      warn: false,
    });
    expect(last("lost", null)[1]).toMatchObject({
      value: "Organizer checks · at 18:07 · no answer",
      warn: true,
    });
    expect(last("failed", null)[1]).toMatchObject({
      value: "Organizer checks · at 18:07 · failed",
      warn: true,
    });
    expect(last("ok", 204)[2]).toEqual({
      label: "Uptime check, every 15 minutes",
      value: "no round yet",
      warn: false,
    });

    // On, and nothing started yet; switched off; staging; a state this app does not know.
    expect(
      startsLines(starts({ state: "on", last: null, uptime: { state: "off" } }), when),
    ).toEqual([
      { label: "Jobs started by the database", value: "on", warn: false },
      { label: "Last start", value: "none yet", warn: false },
      { label: "Uptime check, every 15 minutes", value: "switched off", warn: false },
    ]);
    expect(
      startsLines(
        starts({ state: "not_production", last: null, uptime: { state: "not_production" } }),
        when,
      ),
    ).toEqual([
      { label: "Jobs started by the database", value: "production only", warn: false },
      { label: "Uptime check, every 15 minutes", value: "production only", warn: false },
    ]);
    expect(
      startsLines(starts({ state: "off", last: null, uptime: { state: "later" } }), when),
    ).toEqual([
      { label: "Jobs started by the database", value: "switched off", warn: false },
      { label: "Uptime check, every 15 minutes", value: "unknown", warn: false },
    ]);
    // A round that failed or got no answer while the check is off is not a warning.
    expect(
      startsLines(
        starts({
          state: "off",
          last: null,
          uptime: { state: "off", at: "2026-12-23T18:31:00Z", failed: 1, lost: 1, stuck: true },
        }),
        when,
      )[1]!.warn,
    ).toBe(false);
  });
});

describe("listing removals", () => {
  it("needs the event for an item and the source for a source", () => {
    expect(canRemove({ scope: "item", event: null, source: null })).toBe(false);
    expect(
      canRemove({
        scope: "source",
        event: null,
        source: {
          id: "s",
          slug: "s",
          name: "S",
          url: "https://x",
          enabled: true,
          origin: "collector",
        },
      }),
    ).toBe(true);
    expect(removalExplainer({ scope: "source" })).toContain("switches it off");
  });
});

describe("links into the new tabs", () => {
  it("opens listing removals and organizer claims on their tabs", () => {
    expect(queueItemLink({ source: "listing_removal" })).toBe("/admin/takedowns");
    expect(queueItemTab({ source: "listing_removal" })).toBe("listings");
    expect(queueItemLink({ source: "organizer_claim" })).toBe("/admin/claims");
    expect(queueItemTab({ source: "organizer_claim" })).toBe("organizers");
    expect(queueItemTab({ source: "report" })).toBeNull();
  });
  it("sends collector alerts to the Events health tab", () => {
    expect(
      notificationLink({
        kind: "collector_alert",
        event_id: null,
        payload: {},
        hub: null,
        chapter: null,
      }),
    ).toEqual({ to: "/admin/health", search: { tab: "events" } });
    expect(jobLabel("verify")).toBe("Organizer checks");
  });
});
