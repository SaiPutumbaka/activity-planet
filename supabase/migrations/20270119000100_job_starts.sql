-- ============================================================================
-- Migration 86: jobs that start on time, an uptime check inside the database,
-- and alerts for what neither could see (schema_version 2.82).
--
-- GitHub starts this repository's scheduled workflows late and skips many of
-- them. On Dec 23, 2026 the four daily jobs each recorded their run about 7
-- hours after their time, and the half-hourly organizer checks had recorded 4
-- runs in 24 hours instead of 48. pg_cron in this database is punctual, so the
-- database now does the timing.
--
--   1. private.ops_requests: one row per outbound call this migration makes
--      (kind job_start or uptime, the pg_net request id, when, and once the
--      answer is in: the HTTP status and ok, failed or lost). No client
--      access, kept 7 days. It is what lets the health alerts tell these calls
--      from the Edge Function calls they already watch.
--   2. Job starts. private.ops_job_start(job), from pg_cron at each job's own
--      time, asks GitHub (workflow_dispatch on main, with the inputs that make
--      the run the same as the scheduled one) to run: discovery at 02:19 UTC,
--      places_extract 03:17, ingest 05:41, places_files 09:43, ingest_new
--      hourly at :23 only while a member-made region was never collected, and
--      verify at :07 and :37 only when an organizer check or a "refresh now"
--      waits (or no verify run was recorded for 12 hours). The two places
--      workflows read their production switch only on a schedule, so they get
--      an input for this, scheduled (places-extract.yml and places-files.yml
--      in this change): a run started with it decides exactly as the schedule
--      does. Production only,
--      and only while the vault holds github_actions_token (FOUNDER-TODO
--      List 2 item 3); until then nothing is sent. GitHub's own schedules stay
--      as the fallback, so on most days a job runs twice. The second run
--      finds the work done or takes what the first left (ingest 20 regions a
--      run, discovery 10): a region is still collected once a UTC day, and
--      the API and probe budgets are counted by the day in the database. Two
--      jobs needed more. Places extract has a budget per run (12 tiles, 6
--      Geofabrik files, 6 GB) that is meant for the night, so GitHub's own
--      scheduled run first asks private.ops_job_ran_since('places_extract',
--      its own scheduled time) and stands down when a run the database
--      started since then ended well (places-extract.yml).
--      And discovery is not started while its last run of the past 24 hours
--      failed: a probe code that fails the gate then costs one gate run a day
--      (GitHub's own late run) as before, not two. Backups, the monthly
--      places dump and the six-hourly database ping keep GitHub's timing:
--      late does them no harm, and a second backup a day would halve the 14
--      backups kept.
--      Guards: a token GitHub refuses (401 or 403) is not tried again for 6
--      hours or until it is saved again; a job GitHub does not accept (404 or
--      422) waits 24 hours; a job whose last 3 accepted starts recorded no
--      good run waits 6 hours between starts (a broken workflow is not started
--      48 times a day); at most one start per job in 5 minutes; and no start
--      is queued while none of the tracked calls of the last half hour got an
--      answer (a stalled pg_net would send them all at once later).
--      meta.ops_job_starts = 'off' stops every start and
--      meta.ops_job_start_<job> = 'off' one job, without a migration.
--      collector_first_night_dispatch (migration 82 body) goes through the
--      same dispatcher (recorded as the job first_night), so its calls are
--      tracked and follow the same rules; it now asks for at most 5 regions
--      as the hourly run does (the workflow's default of 20 applied before).
--   3. Uptime. private.ops_uptime_check(), four minutes of every quarter hour:
--      asks for the site's /api/health and the app's root page (pg_net, 20
--      seconds), asks a target that did not answer 200 once more a minute
--      later, and when it fails twice tells the moderators through
--      ops_uptime_alert (migration 80: one site_down notice per six hours,
--      shared with the GitHub check). Production only; meta.ops_uptime_check =
--      'off' stops it. It cannot see an outage of the database itself:
--      keepalive.yml still checks from outside, late.
--   4. ops_health_alerts (migration 85 body): the tracked calls are left out
--      of http_errors (48 good uptime probes in 6 hours would hide a failing
--      Edge Function behind the "half of the calls" rule); new alerts
--      job_start_failed (GitHub refused a start or could not be reached: any
--      4xx but 429, or 3 a UTC day), calls_unanswered (4 tracked calls of the
--      last 3 hours got no answer at all: the pg_net worker is stuck, which
--      also holds every email and push) and scorecard_missed (last week's
--      scorecard is not marked sent by Monday 14:00 UTC; this closes the gap
--      migration 85 named). Rows older than 7 days are removed here.
--      weekly-scorecard runs a second time an hour later (scorecard_dispatch
--      does nothing once the week is sent).
--   5. mod_collector_health (migration 63 body) adds "starts": whether on-time
--      starts are on (or why not: no token, a saved token that cannot be used,
--      refused, stuck, off), the last start, the last uptime round, and
--      whether the database's calls get no answer at all, for /admin/health.
--   6. meta.schema_version 2.82.
-- ============================================================================

create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 1. Tracked outbound calls
-- ---------------------------------------------------------------------------
create table if not exists private.ops_requests (
  id           bigint generated always as identity primary key,
  kind         text not null,
  target       text not null,
  request_id   bigint not null,
  attempt      smallint not null default 1,
  round_at     timestamptz,
  requested_at timestamptz not null default now(),
  status_code  integer,
  outcome      text,
  detail       text,
  checked_at   timestamptz,
  constraint ops_requests_kind check (kind in ('job_start', 'uptime')),
  constraint ops_requests_target check (target ~ '^[a-z][a-z0-9_]{0,39}$'),
  constraint ops_requests_attempt check (attempt in (1, 2)),
  constraint ops_requests_round check ((kind = 'uptime') = (round_at is not null)),
  constraint ops_requests_outcome check (outcome is null or outcome in ('ok', 'failed', 'lost')),
  constraint ops_requests_detail check (detail is null or detail in ('timeout', 'error'))
);
create index if not exists ops_requests_request_idx on private.ops_requests (request_id);
create index if not exists ops_requests_kind_idx on private.ops_requests (kind, requested_at desc);
comment on table private.ops_requests is
  'Migration 86: one row per outbound call made by the job starter (kind job_start, target the job) or the uptime check (kind uptime, target site or app, attempt 1 or 2 of the round round_at). request_id is the pg_net request; status_code, outcome (ok, failed, lost: no answer within 10 minutes) and detail (timeout, error) are filled by private.ops_requests_settle from net._http_response. Never holds a URL, a header, a body or a token. Kept 7 days (ops_health_alerts). No client access.';
alter table private.ops_requests enable row level security;
revoke all on private.ops_requests from public, anon, authenticated, service_role;

-- Fills in the answers. pg_net writes a response row seconds after the request's transaction
-- commits and keeps it about 6 hours; every caller below runs at least every 15 minutes on
-- production. A row is matched by the request id and by time (pg_net's ids restart when the
-- extension is reinstalled). SKIP LOCKED: two callers in the same minute never wait on each
-- other; the second leaves the rows the first holds, which are settled when it commits.
create or replace function private.ops_requests_settle()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_n integer := 0;
  v_m integer := 0;
begin
  if to_regclass('net._http_response') is not null then
    execute $q$with pend as (select t.id from private.ops_requests t
                              where t.outcome is null order by t.id for update skip locked)
               update private.ops_requests t
                  set status_code = r.status_code,
                      outcome = case when r.status_code is null then 'failed'
                                     when t.kind = 'uptime' and r.status_code = 200 then 'ok'
                                     when t.kind <> 'uptime' and r.status_code between 200 and 299 then 'ok'
                                     else 'failed' end,
                      detail = case when r.timed_out then 'timeout' when r.status_code is null then 'error' end,
                      checked_at = now()
                 from pend o, net._http_response r
                where t.id = o.id
                  and r.id = t.request_id
                  and r.created >= t.requested_at - interval '1 minute'
                  and r.created < t.requested_at + interval '10 minutes'$q$;
    get diagnostics v_n = row_count;
  end if;
  -- No answer after 10 minutes: the worker never sent it, or the answer is gone.
  with pend as (select t.id from private.ops_requests t
                 where t.outcome is null and t.requested_at < now() - interval '10 minutes'
                 order by t.id for update skip locked)
  update private.ops_requests t
     set outcome = 'lost', checked_at = now()
    from pend o
   where t.id = o.id;
  get diagnostics v_m = row_count;
  return v_n + v_m;
end $$;
comment on function private.ops_requests_settle() is
  'Migration 86, internal: writes the answer of each open private.ops_requests row from net._http_response (same request id, created within 10 minutes of the request): the HTTP status, outcome ok (uptime: exactly 200; job_start: 200 to 299) or failed, detail timeout or error when there was no status; a row with no answer after 10 minutes becomes lost. Returns the rows settled.';

-- ---------------------------------------------------------------------------
-- 2. Job starts
-- ---------------------------------------------------------------------------
create or replace function private.ops_github_refused(p_saved timestamptz)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.ops_requests t
                  where t.kind = 'job_start' and t.status_code in (401, 403)
                    and t.requested_at > greatest(coalesce(p_saved, '-infinity'::timestamptz), now() - interval '6 hours'));
$$;
comment on function private.ops_github_refused(timestamptz) is
  'Migration 86, internal: whether GitHub answered a job start with 401 or 403 in the last 6 hours and after p_saved (when the token was last saved). While true no start is sent: a refused token is tried at most four times a day, and saving a new one lifts the stop at once.';

-- Whether pg_net is delivering at all, judged on the tracked calls asked 2 to 30 minutes ago
-- (the uptime check asks twice every 15 minutes): none of them has an answer. A failed answer
-- is an answer. While this holds no job start is queued, so a stalled sender does not pile up
-- starts that would all go out at once when it runs again; the uptime check keeps asking, and
-- its first answered call lifts this.
create or replace function private.ops_sender_stuck()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(bool_and(t.outcome is null or t.outcome = 'lost'), false)
    from private.ops_requests t
   where t.requested_at > now() - interval '30 minutes'
     and t.requested_at <= now() - interval '2 minutes';
$$;
comment on function private.ops_sender_stuck() is
  'Migration 86, internal: true when tracked calls were asked 2 to 30 minutes ago and not one of them has an answer (pg_net is not sending). False when there were none. No job start is queued while true.';

create or replace function private.ops_job_held(p_job text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.ops_requests t
                  where t.kind = 'job_start' and t.target = p_job
                    and (t.requested_at > now() - interval '5 minutes'
                         or (t.status_code in (404, 422) and t.requested_at > now() - interval '24 hours')));
$$;
comment on function private.ops_job_held(text) is
  'Migration 86, internal: whether a start of p_job must wait: one was asked for in the last 5 minutes, or GitHub answered one with 404 (no such workflow) or 422 (inputs not accepted) in the last 24 hours.';

-- A pasted token, cleaned. Whatever stands before the first or after the last plain printable
-- character is dropped: spaces, line ends, and the invisible characters a copy from a web page
-- can carry (a no-break space, a zero-width space, a byte order mark). Null when what is left is
-- not 1 to 255 plain printable characters: a space or anything else inside it would end the
-- header, so there is no usable token. One function, so the sender and the health page cannot
-- disagree about what a usable token is.
create or replace function private.ops_token_clean(p_token text)
returns text language sql immutable set search_path = '' as $$
  select case when x.t ~ '^[!-~]{1,255}$' then x.t end
    from (select regexp_replace(coalesce(p_token, ''), '^[^!-~]+|[^!-~]+$', '', 'g') as t) x;
$$;
comment on function private.ops_token_clean(text) is
  'Migration 86, internal: a pasted token without whatever stands around it that is not a printable ASCII character (spaces, line ends, a no-break or zero-width space, a byte order mark), or null when the rest is not 1 to 255 printable ASCII characters. ops_github_dispatch sends only what this returns; ops_starts_status says bad_token when it returns null for the saved token.';

-- The one place that talks to GitHub. Fixed host and path shape, ref main, a workflow file name
-- and inputs chosen by the callers below (never by a client). The token goes into the request's
-- Authorization header only: it is not logged, stored in a table or returned. Its two callers
-- settle the answers (ops_requests_settle) first, so the stops below see the latest ones.
create or replace function private.ops_github_dispatch(p_job text, p_workflow text, p_inputs jsonb default '{}'::jsonb)
returns bigint language plpgsql security definer set search_path = '' as $$
declare
  v_token text;
  v_saved timestamptz;
  v_repo  text;
  v_id    bigint;
begin
  -- Production only: on staging a run of main would act on production.
  if coalesce(public.project_url(), '') not like '%gtesfiqxqontescqpllo%' then
    return null;
  end if;
  if p_job is null or p_job !~ '^[a-z][a-z0-9_]{0,39}$'
     or p_workflow is null or p_workflow !~ '^[a-z0-9][a-z0-9-]{0,60}\.yml$'
     or jsonb_typeof(coalesce(p_inputs, '{}'::jsonb)) <> 'object' then
    raise exception 'ops_github_dispatch: bad job, workflow or inputs' using errcode = '22023';
  end if;
  if to_regclass('vault.decrypted_secrets') is null
     or to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null then
    return null;
  end if;
  select ds.decrypted_secret, ds.updated_at into v_token, v_saved
    from vault.decrypted_secrets ds where ds.name = 'github_actions_token' limit 1;
  -- Spaces, line ends and invisible characters around a pasted token are dropped; anything
  -- inside it that is not a plain printable character means there is no usable token
  -- (ops_token_clean; the health page then says bad_token).
  v_token := private.ops_token_clean(v_token);
  if v_token is null then
    return null;
  end if;
  if private.ops_github_refused(v_saved) then
    return null;
  end if;
  -- Nothing is queued while pg_net answers nothing: it would only go out late, all at once.
  if private.ops_sender_stuck() then
    return null;
  end if;
  v_repo := coalesce((select m.value from public.meta m where m.key = 'github_repo'), 'SaiPutumbaka/activity-planet');
  if v_repo !~ '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' then
    return null;
  end if;
  v_id := net.http_post(
    url := 'https://api.github.com/repos/' || v_repo || '/actions/workflows/' || p_workflow || '/dispatches',
    body := jsonb_build_object('ref', 'main', 'inputs', coalesce(p_inputs, '{}'::jsonb)),
    headers := jsonb_build_object(
      'Accept', 'application/vnd.github+json',
      'Authorization', 'Bearer ' || v_token,
      'X-GitHub-Api-Version', '2022-11-28',
      'User-Agent', 'activity-planet-database',
      'Content-Type', 'application/json'),
    timeout_milliseconds := 10000);
  insert into private.ops_requests (kind, target, request_id) values ('job_start', p_job, v_id);
  return v_id;
end $$;
comment on function private.ops_github_dispatch(text, text, jsonb) is
  'Migration 86, internal: on production only, when the vault holds github_actions_token, GitHub has not refused it (ops_github_refused) and pg_net is answering (ops_sender_stuck), asks GitHub (pg_net, 10 seconds) to run p_workflow on main with p_inputs (POST /repos/<meta.github_repo or the default>/actions/workflows/<file>/dispatches) and records the call in private.ops_requests as a job_start of p_job. Returns the pg_net request id, or null when nothing was sent. The token is only ever in the request header.';

-- What each job is: the workflow file, the inputs that make a dispatched run the same as the
-- scheduled one (.github/workflows/*.yml, the "Decide" step of each), and whether there is work.
-- discovery, collector-ingest and collector-verify read their production switch (a repository
-- variable) on a dispatch as on a schedule. The two places workflows read theirs only on a
-- schedule, so they have an input for this, scheduled, which makes the run decide as one.
create or replace function private.ops_job_plan(p_job text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  case p_job
    when 'discovery' then
      -- Not while its last run of the past 24 hours failed. With a probe code that fails the
      -- gate, this start and GitHub's own late run would each run the gate (about 150 Atlanta
      -- hosts read) until production's 2 recorded gate runs in 24 hours are spent, and one
      -- start in three would end red without reading anything. GitHub's own schedule makes the
      -- one try a day instead, as before this migration; a good run brings the start back.
      return jsonb_build_object('workflow', 'discovery.yml', 'runs_as', 'discovery',
                                'inputs', jsonb_build_object('mode', 'nightly'),
                                'due', coalesce((select j.outcome <> 'failed'
                                                   from public.collector_job_runs j
                                                  where j.job = 'discovery'
                                                    and j.finished_at > now() - interval '24 hours'
                                                  order by j.finished_at desc, j.id desc
                                                  limit 1), true));
    when 'places_extract' then
      -- scheduled: the run decides as its schedule does (the repository's
      -- PLACES_EXTRACT_SCHEDULE switch, the queue, the budget, refreshes on Sundays).
      return jsonb_build_object('workflow', 'places-extract.yml', 'runs_as', 'places_extract', 'due', true,
                                'inputs', jsonb_build_object('scheduled', 'true'));
    when 'ingest' then
      return jsonb_build_object('workflow', 'collector-ingest.yml', 'runs_as', 'ingest', 'due', true,
                                'inputs', jsonb_build_object('region', 'due'));
    when 'ingest_new' then
      -- The same regions collector_regions_new lists (migration 82).
      return jsonb_build_object('workflow', 'collector-ingest.yml', 'runs_as', 'ingest',
                                'inputs', jsonb_build_object('region', 'new', 'region_limit', '5'),
                                'due', exists (select 1 from public.collector_regions r
                                                where r.first_user_at is not null and r.last_collected_at is null
                                                  and r.created_at >= date_trunc('day', now(), 'UTC') - interval '14 days'));
    when 'places_files' then
      return jsonb_build_object('workflow', 'places-files.yml', 'runs_as', 'places_files', 'due', true,
                                'inputs', jsonb_build_object('scheduled', 'true'));
    when 'verify' then
      -- The claims collector_claims_due would list (read only: that function also fails expired
      -- claims, so it is not called here), a connected feed whose owner pressed Refresh now, or
      -- no recorded run for 12 hours (so that expired claims are closed and an idle job is not
      -- reported as overdue).
      return jsonb_build_object('workflow', 'collector-verify.yml', 'runs_as', 'verify', 'inputs', '{}'::jsonb,
                                'due', exists (select 1 from public.organizer_claims c
                                                where c.status = 'pending' and c.method <> 'dns_txt'
                                                  and (c.check_requested_at is not null or c.last_checked_at is null
                                                       or c.last_checked_at < now() - interval '6 hours'))
                                       or exists (select 1 from public.feed_sources f
                                                   where f.origin = 'organizer' and f.kind = 'ics'
                                                     and f.organizer_refresh_requested_at is not null
                                                     and f.organizer_stopped_at is null and f.organizer_id is not null)
                                       or not exists (select 1 from public.collector_job_runs j
                                                       where j.job = 'verify' and j.finished_at > now() - interval '12 hours'));
    else
      return null;
  end case;
end $$;
comment on function private.ops_job_plan(text) is
  'Migration 86, internal: for a job the database can start (discovery, places_extract, ingest, ingest_new, places_files, verify): {workflow: the file under .github/workflows, inputs: the workflow_dispatch inputs that make the run the same as the scheduled one (values are strings), runs_as: the job name its runs are recorded under in collector_job_runs, due: whether there is work now (discovery: not while its last run of the past 24 hours failed, so that a failing gate is tried once a day by GitHub''s own schedule and not twice)}. Null for any other name. Reads only.';

create or replace function private.ops_job_start(p_job text)
returns bigint language plpgsql security definer set search_path = '' as $$
declare
  v_plan    jsonb;
  v_good    timestamptz;
  v_since   integer;
  v_latest  timestamptz;
begin
  -- pg_cron and the SQL editor only. Never a member.
  if (select auth.uid()) is not null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_plan := private.ops_job_plan(p_job);
  if v_plan is null then
    raise exception 'ops_job_start: unknown job' using errcode = '22023';
  end if;
  if coalesce(public.project_url(), '') not like '%gtesfiqxqontescqpllo%' then
    return null;
  end if;
  if coalesce((select m.value from public.meta m where m.key = 'ops_job_starts'), 'on') = 'off'
     or coalesce((select m.value from public.meta m where m.key = 'ops_job_start_' || p_job), 'on') = 'off' then
    return null;
  end if;
  perform private.ops_requests_settle();
  if not coalesce((v_plan ->> 'due')::boolean, false) then
    return null;
  end if;
  -- One start per job in 5 minutes; a job GitHub did not accept (no such workflow, bad inputs)
  -- waits 24 hours.
  if private.ops_job_held(p_job) then
    return null;
  end if;
  -- Starts that change nothing are spaced out: when the job's 3 latest accepted starts all came
  -- after its last good recorded run, the next waits 6 hours. A daily job is never held back by
  -- this; a broken half-hourly one is not started 48 times a day.
  select max(j.finished_at) into v_good
    from public.collector_job_runs j
   where j.job = (v_plan ->> 'runs_as') and j.outcome in ('ok', 'partial');
  select count(*)::integer, max(t.requested_at) into v_since, v_latest
    from private.ops_requests t
   where t.kind = 'job_start' and t.target = p_job and t.outcome = 'ok'
     and t.requested_at > coalesce(v_good, '-infinity'::timestamptz);
  if v_since >= 3 and v_latest > now() - interval '6 hours' then
    return null;
  end if;
  return private.ops_github_dispatch(p_job, v_plan ->> 'workflow', v_plan -> 'inputs');
end $$;
comment on function private.ops_job_start(text) is
  'Migration 86, pg_cron job-start-<job> (and by hand: select private.ops_job_start(''verify'')): on production, unless meta.ops_job_starts or meta.ops_job_start_<job> is off, starts the job on GitHub through ops_github_dispatch when ops_job_plan says there is work, at most once per job in 5 minutes, not for 24 hours after GitHub answered 404 or 422 for it, and only every 6 hours once its 3 latest accepted starts recorded no good run. Returns the pg_net request id, or null when nothing was sent. An unknown job raises.';

-- GitHub's own schedule still fires, hours late, after the database started a job at its time.
-- For most jobs the second run finds the work done or takes what the first left (see the
-- header). Places extract spends a budget per run (12 tiles, 6 Geofabrik files, 6 GB) that is
-- meant for the night, so GitHub's own scheduled run asks this before it reads the queue and
-- stands down on true (places-extract.yml, "Tiles queue"). It passes its own scheduled time
-- (the latest 03:17 UTC), and the answer is true when the latest run of the job that the
-- database started at or after that time ended ok or partial. A run says in its record who
-- started it and when it began (stats.starter and started_at, posted by the workflow's last
-- step); "the database" there is every run started with the input scheduled, which is how
-- private.ops_job_start starts one. So only the fallback run can stand down, and only for a run
-- that began after the fallback's own time and read the queue as it would have. A run by hand
-- for a named region, last night's run, a failed run and a run that never recorded all leave it
-- false, and the fallback is then the retry. The run the database starts never asks.
-- An earlier form of this file (staging only) had private.ops_job_ran_on_time(text), which went
-- by the database's record of its start and by any good run after it: a run by hand that ended
-- after the start made both scheduled runs stand down. Dropped.
drop function if exists private.ops_job_ran_on_time(text);
create or replace function private.ops_job_ran_since(p_job text, p_since timestamptz)
returns boolean language sql stable set search_path = '' as $$
  select coalesce((
    select j.outcome in ('ok', 'partial')
      from public.collector_job_runs j
     where j.job = p_job
       and j.stats ->> 'starter' = 'database'
       and j.started_at >= p_since
       -- A daily time is never further back than a day (an hour more for the clocks); an
       -- older one is a mistake of the asker and gets no for an answer.
       and p_since > now() - interval '25 hours'
     order by j.started_at desc, j.id desc
     limit 1), false);
$$;
comment on function private.ops_job_ran_since(text, timestamptz) is
  'Migration 86, internal (places-extract.yml: GitHub''s own scheduled run asks it through the linked database, with its own scheduled time, before it reads the tiles queue): true when the latest run of this job that the database started (stats.starter = database: a run started with the input scheduled) at or after p_since ended ok or partial. The asking run then stands down, so a night spends one budget. False when no such run began since then, when the latest one failed, for a time that is null or over 25 hours back, and for any other name. Needs runs that record started_at and stats.starter (places_extract does, from its last step). Reads only.';

-- collector_first_night_dispatch (migration 82 body, 20270114000100_any_city_day_one.sql).
-- Migration 86: the token, repository and request moved into ops_github_dispatch, which also
-- records the call (as the job first_night) and stops while GitHub refuses the token; the
-- 5-minute limit is unchanged and is written only when a request was sent (as before: nothing
-- was written without a token). It also sends region_limit 5, as the hourly run of region new
-- does: without it the workflow's default of 20 applied to this run alone.
create or replace function public.collector_first_night_dispatch()
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_last  timestamptz;
  v_id    bigint;   -- Migration 86
begin
  -- Production only: on staging a run of main would collect production's regions.
  if coalesce(public.project_url(), '') not like '%gtesfiqxqontescqpllo%' then
    return null;
  end if;
  -- Migration 86: the same switches as the timed starts, and the same wait after GitHub did
  -- not accept a start (404 or 422), judged on the answers that are in by now.
  if coalesce((select m.value from public.meta m where m.key = 'ops_job_starts'), 'on') = 'off'
     or coalesce((select m.value from public.meta m where m.key = 'ops_job_start_first_night'), 'on') = 'off' then
    return null;
  end if;
  perform private.ops_requests_settle();
  if private.ops_job_held('first_night') then
    return null;
  end if;
  -- At most one dispatch every 5 minutes: one run collects every new region.
  select nullif(m.value, '')::timestamptz into v_last from public.meta m where m.key = 'first_night_dispatched_at';
  if v_last is not null and v_last > now() - interval '5 minutes' then
    return null;
  end if;
  v_id := private.ops_github_dispatch('first_night', 'collector-ingest.yml',
                                      jsonb_build_object('region', 'new', 'region_limit', '5'));
  if v_id is not null then
    insert into public.meta (key, value) values ('first_night_dispatched_at', now()::text)
      on conflict (key) do update set value = excluded.value, updated_at = now();
  end if;
  return v_id;
end $$;

comment on function public.collector_first_night_dispatch() is
  'Migration 82 (D-046), 86: on production only, when the vault holds github_actions_token, asks GitHub (private.ops_github_dispatch, recorded as the job first_night) to run collector-ingest.yml on main with region new and region_limit 5 (the hourly run''s), so a new member''s region gets shows and events within minutes; at most once in 5 minutes; off with meta.ops_job_starts or meta.ops_job_start_first_night = off. Called by the collector_regions trigger. Returns the pg_net request id, or null when nothing was sent (not production, no token, GitHub refused the token or did not accept the last start, pg_net is not answering, or one was sent in the last 5 minutes); the hourly start and GitHub''s own hourly run are the fallback.';

-- ---------------------------------------------------------------------------
-- 3. Uptime check
-- ---------------------------------------------------------------------------
create or replace function private.ops_uptime_targets()
returns table (target text, url text) language sql immutable set search_path = '' as $$
  -- The same two addresses keepalive.yml checks (its DEFAULT_HEALTH_URL and DEFAULT_APP_URL).
  values ('site', 'https://activityplanet.app/api/health'),
         ('app', 'https://app.activityplanet.app/');
$$;
comment on function private.ops_uptime_targets() is
  'Migration 86, internal: the addresses the uptime check asks for: site (the site''s /api/health, which also reads the schema version) and app (the app''s root page).';

create or replace function private.ops_uptime_check()
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_round   timestamptz;
  v_t       record;
  v_o1      text;
  v_o2      text;
  v_has1    boolean;
  v_has2    boolean;
  v_failed  integer := 0;
  v_waiting integer := 0;
  v_asked   integer := 0;
  v_id      bigint;
begin
  if (select auth.uid()) is not null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Production only: one database watching the site is enough.
  if coalesce(public.project_url(), '') not like '%gtesfiqxqontescqpllo%' then
    return 'not_production';
  end if;
  if coalesce((select m.value from public.meta m where m.key = 'ops_uptime_check'), 'on') = 'off' then
    return 'off';
  end if;
  if to_regprocedure('net.http_get(text,jsonb,jsonb,integer)') is null then
    return 'no_pg_net';
  end if;
  perform private.ops_requests_settle();
  -- A round lasts 10 minutes at most; the schedule gives it four calls a minute apart.
  select max(t.round_at) into v_round
    from private.ops_requests t
   where t.kind = 'uptime' and t.round_at > now() - interval '10 minutes';
  if v_round is null then
    v_round := now();
    for v_t in select g.target, g.url from private.ops_uptime_targets() g loop
      v_id := net.http_get(url := v_t.url,
                           headers := jsonb_build_object('User-Agent', 'activity-planet-uptime/1'),
                           timeout_milliseconds := 20000);
      insert into private.ops_requests (kind, target, request_id, attempt, round_at)
      values ('uptime', v_t.target, v_id, 1, v_round);
    end loop;
    return 'asked';
  end if;
  for v_t in select g.target, g.url from private.ops_uptime_targets() g loop
    select true, t.outcome into v_has1, v_o1 from private.ops_requests t
     where t.kind = 'uptime' and t.round_at = v_round and t.target = v_t.target and t.attempt = 1
     order by t.id limit 1;
    select true, t.outcome into v_has2, v_o2 from private.ops_requests t
     where t.kind = 'uptime' and t.round_at = v_round and t.target = v_t.target and t.attempt = 2
     order by t.id limit 1;
    if v_has1 is not true then
      null;                               -- not asked in this round: nothing to say about it
    elsif v_o1 is null then
      v_waiting := v_waiting + 1;         -- the first answer is not in yet
    elsif v_o1 <> 'failed' then
      null;                               -- answered 200 (or lost, which is not the site's doing)
    elsif v_has2 is not true then
      -- Failed once: ask again, so that one slow start is not an outage.
      v_id := net.http_get(url := v_t.url,
                           headers := jsonb_build_object('User-Agent', 'activity-planet-uptime/1'),
                           timeout_milliseconds := 20000);
      insert into private.ops_requests (kind, target, request_id, attempt, round_at)
      values ('uptime', v_t.target, v_id, 2, v_round);
      v_asked := v_asked + 1;
    elsif v_o2 is null then
      v_waiting := v_waiting + 1;
    elsif v_o2 = 'failed' then
      v_failed := v_failed + 1;
    end if;
  end loop;
  if v_asked > 0 then
    return 'asked_again';
  end if;
  if v_waiting > 0 then
    return 'waiting';
  end if;
  if v_failed > 0 then
    -- One notice per six hours however often this is reached (ops_uptime_alert's own key).
    perform public.ops_uptime_alert(v_failed);
    return 'down';
  end if;
  return 'ok';
end $$;
comment on function private.ops_uptime_check() is
  'Migration 86, pg_cron ops-uptime-check (minutes 1 to 4 of every quarter hour): on production, unless meta.ops_uptime_check is off, runs one step of an uptime round: asks for each address of ops_uptime_targets (pg_net GET, 20 seconds, User-Agent activity-planet-uptime/1), asks one that did not answer 200 a second time, and when a target failed twice calls public.ops_uptime_alert with how many did. Returns what it did: asked, asked_again, waiting, ok, down, or off, not_production, no_pg_net.';

-- ---------------------------------------------------------------------------
-- 4. ops_health_alerts (migration 85 body, 20270118000100_alert_rules.sql)
-- ---------------------------------------------------------------------------
-- When last week's scorecard is looked for: from Monday 14:00 UTC (the dispatcher tries at
-- 12:07 and 13:07 UTC) until the week ends. All of that is Monday to Sunday in New York, whose
-- week private.scorecard_last_week counts, so "last week" names one week the whole time.
create or replace function private.ops_scorecard_due(p_now timestamptz)
returns boolean language sql immutable set search_path = '' as $$
  select (p_now at time zone 'UTC') >= date_trunc('week', p_now at time zone 'UTC') + interval '14 hours';
$$;
comment on function private.ops_scorecard_due(timestamptz) is
  'Migration 86, internal: whether, at p_now, last week''s scorecard should have been sent: true from Monday 14:00 UTC to the end of Sunday (UTC), false on Monday before that.';

create or replace function public.ops_health_alerts()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_day    text := to_char((now() at time zone 'UTC')::date, 'YYYY-MM-DD');
  v_http   integer := 0;
  v_alerts jsonb := '[]'::jsonb;   -- Migration 85: a list of {alert, key?, ...payload}; was an object by alert
  v_n      integer := 0;
  -- Migration 85
  v_total  integer := 0;
  v_top    text;
  v_a      jsonb;
  v_total_today integer := 0;
  v_http_today  integer := 0;
  v_http_day    text;
  v_cron   jsonb;
  -- Migration 86
  v_starts jsonb;
  v_lost   integer := 0;
  v_lost_day text;
  v_week   date;
  v_status text;
begin
  -- Migration 86: the answers of the tracked calls first; rows older than 7 days go.
  perform private.ops_requests_settle();
  delete from private.ops_requests where requested_at < now() - interval '7 days';
  if to_regclass('net._http_response') is not null then
    -- Migration 85: pg_net keeps a response for about 6 hours, so that is the window (the old
    -- "1 day" never saw more). total and the most common failure go into the notice. The calls
    -- since 00:00 UTC are counted apart for the key (below).
    -- Migration 86: the job starter's and the uptime check's own calls (private.ops_requests)
    -- are not Edge Function calls and have their own alerts, so they are left out of both the
    -- total and the failures. An answer is one of theirs when it has the request's id and came
    -- within 6 hours of it (pg_net keeps no answer longer; its ids restart if it is reinstalled).
    execute $q$select count(*)::integer,
                      (count(*) filter (where r.timed_out or r.error_msg is not null or r.status_code >= 400))::integer,
                      (count(*) filter (where r.created >= date_trunc('day', now(), 'UTC')))::integer,
                      (count(*) filter (where r.created >= date_trunc('day', now(), 'UTC')
                                          and (r.timed_out or r.error_msg is not null or r.status_code >= 400)))::integer,
                      (select x.what
                         from (select case when f.timed_out then 'timeout'
                                           when f.status_code >= 400 then f.status_code::text
                                           else 'error' end as what, count(*) as n
                                 from net._http_response f
                                where f.created > now() - interval '6 hours'
                                  and (f.timed_out or f.error_msg is not null or f.status_code >= 400)
                                  and not exists (select 1 from private.ops_requests t
                                                   where t.request_id = f.id
                                                     and f.created >= t.requested_at - interval '1 minute'
                                                     and f.created < t.requested_at + interval '6 hours')
                                group by 1 order by 2 desc, 1 limit 1) x)
                 from net._http_response r
                where r.created > now() - interval '6 hours'
                  and not exists (select 1 from private.ops_requests t
                                   where t.request_id = r.id
                                     and r.created >= t.requested_at - interval '1 minute'
                                     and r.created < t.requested_at + interval '6 hours')$q$
      into v_total, v_http, v_total_today, v_http_today, v_top;
  end if;
  -- Migration 85: was "any failed call". One notice a UTC day (ops_http_alert_day says which).
  v_http_day := private.ops_http_alert_day(v_total, v_http, v_total_today, v_http_today,
                                           (now() at time zone 'UTC')::date);
  if v_http_day is not null then
    v_alerts := v_alerts || jsonb_build_object('alert', 'http_errors', 'count', v_http, 'total', v_total, 'top', v_top,
                                               'key', v_http_day);
  end if;
  if to_regclass('cron.job_run_details') is not null then
    -- Migration 85: failed runs by the UTC day they started on, today's and yesterday's (was:
    -- one count over the last day). Each day gives one alert {day, count: failed runs, jobs:
    -- how many jobs, names: up to three, most failures first}, keyed by the day and a hash of
    -- the jobs that failed on it. A day's set only grows, so a second job failing later is told
    -- (new hash) and nothing is told twice (a set cut by a sliding window would shrink and
    -- change its hash). Yesterday is read too for what failed after its last hourly run.
    -- A job is known by its command, not by its id or name: unscheduling and scheduling a job
    -- again (import_schedule does it to every import-feed job when a source changes) gives it a
    -- new id and leaves its earlier runs without a name, which must not change the day's hash
    -- or count as a second job. The name shown is the job's current one, else "job <id>".
    execute $q$select coalesce(jsonb_agg(jsonb_build_object(
                        'alert', 'cron_failures', 'day', g.day, 'count', g.runs, 'jobs', g.jobs,
                        'names', left(g.names, 200), 'key', g.day || ':' || left(g.sig, 8)) order by g.day), '[]'::jsonb)
                 from (select x.day, sum(x.n)::integer as runs, count(*)::integer as jobs,
                              string_agg(x.jobname, ', ' order by x.n desc, x.jobname) filter (where x.o <= 3) as names,
                              md5(string_agg(x.cmd, chr(10) order by x.cmd)) as sig
                         from (select y.day, y.cmd, y.jobname, y.n,
                                      row_number() over (partition by y.day order by y.n desc, y.jobname) as o
                                 from (select z.day, z.cmd, z.n,
                                              coalesce((select j.jobname from cron.job j where j.jobid = z.jid),
                                                       (select j.jobname from cron.job j where j.command = z.cmd
                                                         order by j.jobid desc limit 1),
                                                       'job ' || z.jid) as jobname
                                         from (select to_char(coalesce(d.start_time, d.end_time) at time zone 'UTC', 'YYYY-MM-DD') as day,
                                                      coalesce(d.command, 'job ' || d.jobid) as cmd,
                                                      max(d.jobid) as jid, count(*) as n
                                                 from cron.job_run_details d
                                                where d.status = 'failed'
                                                  and coalesce(d.start_time, d.end_time) >= date_trunc('day', now(), 'UTC') - interval '1 day'
                                                group by 1, 2) z) y) x
                        group by x.day) g$q$ into v_cron;
    v_alerts := v_alerts || coalesce(v_cron, '[]'::jsonb);
  end if;
  -- Migration 86: job starts GitHub refused or that never reached it, by the UTC day they were
  -- asked on, today's and yesterday's: {day, count, top: the most common answer (an HTTP status,
  -- timeout or error), names: the jobs}. One notice a day. Any 4xx but 429 counts at once (a
  -- wrong token or workflow does not mend itself); other failures need 3 in the day.
  select coalesce(jsonb_agg(jsonb_build_object(
           'alert', 'job_start_failed', 'day', g.day, 'count', g.n, 'top', g.top,
           'names', left(g.names, 200), 'key', g.day) order by g.day), '[]'::jsonb)
    into v_starts
    from (select x.day, count(*)::integer as n,
                 mode() within group (order by x.what) as top,
                 string_agg(distinct x.target, ', ' order by x.target) as names
            from (select to_char(t.requested_at at time zone 'UTC', 'YYYY-MM-DD') as day, t.target, t.status_code,
                         coalesce(t.detail, t.status_code::text, 'error') as what
                    from private.ops_requests t
                   where t.kind = 'job_start' and t.outcome = 'failed'
                     and t.requested_at >= date_trunc('day', now(), 'UTC') - interval '1 day') x
           group by x.day
          having count(*) >= 3
              or bool_or(x.status_code between 400 and 499 and x.status_code <> 429)) g;
  v_alerts := v_alerts || coalesce(v_starts, '[]'::jsonb);
  -- Migration 86: tracked calls of the last 3 hours that got no answer at all. Four of them are
  -- two uptime rounds in a row: the pg_net worker is not sending, which also holds every email,
  -- push and Edge Function call. Keyed by the UTC day of the newest one, so the key changes only
  -- when another call is lost: an outage is told once a day while it lasts, and not again hours
  -- after it ended (the oldest call's day would change as the window slides past midnight).
  select count(*)::integer, to_char(max(t.requested_at) at time zone 'UTC', 'YYYY-MM-DD')
    into v_lost, v_lost_day
    from private.ops_requests t
   where t.outcome = 'lost' and t.requested_at > now() - interval '3 hours';
  if v_lost >= 4 then
    v_alerts := v_alerts || jsonb_build_object('alert', 'calls_unanswered', 'count', v_lost, 'key', v_lost_day);
  end if;
  -- Migration 86: the weekly scorecard (scorecard_dispatch, Mondays 12:07 and 13:07 UTC) for
  -- the week that just ended is not marked sent by Monday 14:00 UTC. Looked at wherever the
  -- dispatcher itself would send (project_url and the secret exist; the secret's name is read,
  -- not its value); one notice per week.
  -- The secret is looked for in a statement of its own: a condition is planned as a whole, so
  -- on a database without Vault the to_regclass guard would not help inside the same one.
  if public.project_url() is not null and to_regclass('vault.secrets') is not null
     and private.ops_scorecard_due(now()) then
    if exists (select 1 from vault.secrets s where s.name = 'scorecard_secret') then
      v_week := private.scorecard_last_week();
      select s.status into v_status from public.scorecard_runs s where s.week_start = v_week;
      if v_status is distinct from 'sent' then
        v_alerts := v_alerts || jsonb_build_object('alert', 'scorecard_missed', 'week', to_char(v_week, 'YYYY-MM-DD'),
                                                   'status', coalesce(v_status, 'none'),
                                                   'key', to_char(v_week, 'YYYY-MM-DD'));
      end if;
    end if;
  end if;
  if not exists (select 1 from public.events e
                  where e.status = 'published' and e.starts_at > now() and e.moderation_state is null) then
    v_alerts := v_alerts || jsonb_build_object('alert', 'no_upcoming_events', 'count', 1);
  end if;
  for v_a in select a.value from jsonb_array_elements(v_alerts) a loop
    -- key is not part of the notice.
    v_n := v_n + private.notify_moderators('ops_alert',
                                           'ops_alert:' || (v_a ->> 'alert') || ':' || coalesce(v_a ->> 'key', v_day),
                                           jsonb_strip_nulls(v_a - 'key'));
  end loop;
  return v_n;
end $$;
comment on function public.ops_health_alerts() is
  'Migration 77, 85, 86, pg_cron ops-health-alerts hourly at minute 17. Each alert is one ops_alert per active moderator and dedupe key. http_errors: at least 3 pg_net calls of the last 6 hours failed (timeout, error or HTTP 400 and over) and they are at least half of the calls, or at least 10 failed whatever the total; the calls tracked in private.ops_requests (job starts, uptime probes) are left out; payload {count, total, top}; keyed by the UTC day (private.ops_http_alert_day). cron_failures: failed pg_cron runs per UTC day (today and yesterday), {day, count, jobs, names}, keyed by the day and a hash of the commands of the jobs that failed on it, so a further job failing that day is told and a job that was scheduled again under a new id is not. job_start_failed: job starts GitHub refused or that never reached it, per UTC day (today and yesterday), when one answered 4xx (not 429) or 3 failed; {day, count, top, names}; keyed by the day. calls_unanswered: 4 or more tracked calls of the last 3 hours got no answer (the pg_net worker is stuck); {count}; keyed by the UTC day of the newest (an outage is told once for each day on which a call is lost). scorecard_missed: from Monday 14:00 UTC, last week''s scorecard_runs row is missing or not sent; {week, status}; keyed by the week. no_upcoming_events: nothing published is coming up; keyed by the day. Also settles private.ops_requests and removes its rows older than 7 days. Returns the notices added.';

-- ---------------------------------------------------------------------------
-- 5. mod_collector_health (migration 63 body, 20261227000100_collector_health_geocode.sql)
-- ---------------------------------------------------------------------------
create or replace function private.ops_starts_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_prod  boolean := coalesce(public.project_url(), '') like '%gtesfiqxqontescqpllo%';
  v_has   boolean := false;
  v_good  boolean := false;
  v_saved timestamptz;
  v_round timestamptz;
  v_ok      integer := 0;
  v_failed  integer := 0;
  v_waiting integer := 0;
  v_lost    integer := 0;
begin
  -- Whether a token is saved, when, and whether it can be used (ops_token_clean, the check the
  -- sender makes). The value is read for that check only and is never returned.
  if to_regclass('vault.decrypted_secrets') is not null then
    begin
      select true, ds.updated_at, private.ops_token_clean(ds.decrypted_secret) is not null
        into v_has, v_saved, v_good
        from vault.decrypted_secrets ds where ds.name = 'github_actions_token' limit 1;
    exception when others then
      -- A secret that cannot be read (a copy of the database under another key, for one) is a
      -- token that cannot be used. The rest of the health page must still load, and the error
      -- text goes nowhere.
      v_has := true; v_good := false; v_saved := null;
    end;
  end if;
  -- The latest uptime round: each target by its latest answer.
  select max(t.round_at) into v_round from private.ops_requests t where t.kind = 'uptime';
  select (count(*) filter (where x.outcome = 'ok'))::integer, (count(*) filter (where x.outcome = 'failed'))::integer,
         (count(*) filter (where x.outcome is null))::integer, (count(*) filter (where x.outcome = 'lost'))::integer
    into v_ok, v_failed, v_waiting, v_lost
    from (select distinct on (t.target) t.outcome
            from private.ops_requests t
           where t.kind = 'uptime' and t.round_at = v_round
           order by t.target, t.attempt desc, t.id desc) x;
  return jsonb_build_object(
    'state', case when not v_prod then 'not_production'
                  when coalesce((select m.value from public.meta m where m.key = 'ops_job_starts'), 'on') = 'off' then 'off'
                  when v_has is not true then 'no_token'
                  when v_good is not true then 'bad_token'
                  when private.ops_github_refused(v_saved) then 'refused'
                  when private.ops_sender_stuck() then 'stuck'
                  else 'on' end,
    'last', (select jsonb_build_object('job', t.target, 'at', t.requested_at, 'outcome', t.outcome, 'status', t.status_code)
               from private.ops_requests t
              where t.kind = 'job_start'
              order by t.requested_at desc, t.id desc limit 1),
    'uptime', jsonb_build_object(
      'state', case when not v_prod then 'not_production'
                    when coalesce((select m.value from public.meta m where m.key = 'ops_uptime_check'), 'on') = 'off' then 'off'
                    else 'on' end,
      'at', v_round, 'ok', v_ok, 'failed', v_failed, 'waiting', v_waiting, 'lost', v_lost,
      -- Said here whatever the starter's state (which says no_token first): while no tracked
      -- call gets an answer the uptime check sees nothing, and its latest round only "waits".
      'stuck', v_prod and private.ops_sender_stuck()));
end $$;
comment on function private.ops_starts_status() is
  'Migration 86, internal (mod_collector_health): {state: on | no_token | bad_token | refused | stuck | off | not_production (whether the database starts the jobs: a token is saved, it can be used (bad_token: what is saved is not a token the sender can use, so nothing is sent), GitHub has not refused it, pg_net is answering, meta.ops_job_starts is not off), last: {job, at, outcome, status} of the latest start or null, uptime: {state: on | off | not_production, at: the latest round or null, ok, failed, waiting, lost: its targets by their latest answer (lost: none came), stuck: none of the tracked calls of the last half hour got an answer (ops_sender_stuck), whatever state says}}. Reads the token''s value only to check that it can be used (ops_token_clean) and never returns it; a secret that cannot be read counts as bad_token.';

create or replace function public.mod_collector_health()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if (select auth.uid()) is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  if not coalesce(public.is_moderator(), false) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Migration 86: plus the job starter's and the uptime check's state.
  return public.collector_health_snapshot() || jsonb_build_object('starts', private.ops_starts_status());
end $$;
comment on function public.mod_collector_health() is
  'Migration 63, 86, moderators (/admin/health, Events): collector_health_snapshot() (sources, stale, failing, jobs, regions, gate, discovery_7d, geocoding, budgets, removals_open, claims; see that function) plus starts: private.ops_starts_status() (whether the database starts the jobs on time, the last start, the last uptime round). Raises not_authenticated or forbidden.';

-- ---------------------------------------------------------------------------
-- 6. Schedules
-- ---------------------------------------------------------------------------
-- The times are the workflows' own schedule times (.github/workflows), which stay as the
-- fallback. Every function decides by itself whether it sends anything: nothing off production,
-- nothing without the token. job-start-places-extract must not come before the cron time in
-- places-extract.yml: GitHub's own run stands down only for a run the database started at or
-- after that time (private.ops_job_ran_since).
do $$
declare
  v_j record;
begin
  if to_regclass('cron.job') is null then
    raise notice 'pg_cron is not installed; the job starts, ops-uptime-check and weekly-scorecard are not scheduled';
    return;
  end if;
  for v_j in
    select v.name, v.sched, v.cmd
      from (values ('ops-uptime-check',         '1-4,16-19,31-34,46-49 * * * *', 'select private.ops_uptime_check()'),
                   ('job-start-discovery',      '19 2 * * *',  $c$select private.ops_job_start('discovery')$c$),
                   ('job-start-places-extract', '17 3 * * *',  $c$select private.ops_job_start('places_extract')$c$),
                   ('job-start-ingest',         '41 5 * * *',  $c$select private.ops_job_start('ingest')$c$),
                   ('job-start-places-files',   '43 9 * * *',  $c$select private.ops_job_start('places_files')$c$),
                   ('job-start-ingest-new',     '23 * * * *',  $c$select private.ops_job_start('ingest_new')$c$),
                   ('job-start-verify',         '7,37 * * * *', $c$select private.ops_job_start('verify')$c$),
                   -- A second try an hour later; scorecard_dispatch does nothing once the week is sent.
                   ('weekly-scorecard',         '7 12,13 * * 1', 'select public.scorecard_dispatch()')) v(name, sched, cmd)
  loop
    if exists (select 1 from cron.job where jobname = v_j.name) then
      perform cron.unschedule(v_j.name);
    end if;
    perform cron.schedule(v_j.name, v_j.sched, v_j.cmd);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- Privileges (explicit) and version stamp (last; never lowers a newer stamp)
-- ---------------------------------------------------------------------------
revoke all on function private.ops_requests_settle() from public, anon, authenticated, service_role;
revoke all on function private.ops_github_refused(timestamptz) from public, anon, authenticated, service_role;
revoke all on function private.ops_job_held(text) from public, anon, authenticated, service_role;
revoke all on function private.ops_sender_stuck() from public, anon, authenticated, service_role;
revoke all on function private.ops_token_clean(text) from public, anon, authenticated, service_role;
revoke all on function private.ops_github_dispatch(text, text, jsonb) from public, anon, authenticated, service_role;
revoke all on function private.ops_job_plan(text) from public, anon, authenticated, service_role;
revoke all on function private.ops_job_start(text) from public, anon, authenticated, service_role;
revoke all on function private.ops_job_ran_since(text, timestamptz) from public, anon, authenticated, service_role;
revoke all on function private.ops_uptime_targets() from public, anon, authenticated, service_role;
revoke all on function private.ops_uptime_check() from public, anon, authenticated, service_role;
revoke all on function private.ops_starts_status() from public, anon, authenticated, service_role;
revoke all on function private.ops_scorecard_due(timestamptz) from public, anon, authenticated, service_role;
-- Rebuilt. collector_first_night_dispatch is reached through its trigger only (a definer
-- function), so the service role loses it too: migration 82 had left it callable with that key.
revoke all on function public.collector_first_night_dispatch() from public, anon, authenticated, service_role;
revoke all on function public.ops_health_alerts() from public, anon, authenticated;
grant execute on function public.ops_health_alerts() to service_role;
revoke all on function public.mod_collector_health() from public, anon;
grant execute on function public.mod_collector_health() to authenticated;

insert into public.meta (key, value) values ('schema_version', '2.82')
  on conflict (key) do update set value = excluded.value, updated_at = now()
  where string_to_array(public.meta.value, '.')::int[] < array[2, 82];
