-- ============================================================================
-- Staging check for migration 20270119000100_job_starts.sql (migration 86),
-- jobs that start on time and the uptime check inside the database. One
-- transaction: a throwaway moderator and member, a test source on an invented
-- host (aptest-<tag>-starts.org; nothing is fetched), and a made-up token in
-- the vault under the real name. For most of the checks meta.project_url is
-- set to production's address, because the starter and the uptime check send
-- nothing anywhere else; pg_net only sends what is committed, and everything
-- here is rolled back, so no request leaves the database (the token is not a
-- real one either). Answers are written into net._http_response by hand, and
-- time passes by moving a row's timestamps back. Asserts in DO blocks that
-- raise on failure. Prints pass/fail lines only.
--
--   1 Static: version; no client role (and not the service role) may run the
--     new functions or read private.ops_requests; the eight schedules; each
--     job's workflow file and inputs.
--   2 Nothing is sent off production (with or without a token) and nothing
--     without a token even as production; an unknown job raises.
--   3 Uptime (as production): a round asks for both addresses with the uptime
--     user agent; two 200s are ok; a target that fails once is asked again and
--     a 200 then is ok; a target that fails twice is down and the moderator
--     gets one site_down notice, not a second one on the next call; the off
--     switch.
--   4 Job starts: the request goes to GitHub's dispatch address for main with
--     the token as bearer and the job's inputs, and is recorded; one start per
--     job in 5 minutes; a bad meta.github_repo sends nothing; the off
--     switches; what makes verify and ingest_new due; a new member-made
--     region starts the first-night run through its trigger, at most once in
--     5 minutes.
--   5 Answers and guards: 204 is ok, 500, a timeout and an error fail, an
--     uptime probe needs exactly 200, an answer from another time is not
--     taken, no answer in 10 minutes is lost; a 401 stops every start until
--     the token is saved again; a 404 stops that job only; three accepted
--     starts with no good run recorded make the job wait.
--   6 Alerts: tracked calls do not count as http_errors; job_start_failed
--     needs a 4xx or three failures in a day (a 429 alone is not one);
--     calls_unanswered needs four lost calls in 3 hours; scorecard_missed only
--     from Monday 14:00 UTC and only when the week is not sent; rows older
--     than 7 days are removed.
--   7 The health panel: a moderator's mod_collector_health carries starts; a
--     member is refused.
-- ============================================================================
begin;

-- Migration 77: the account-wide email budget must not hide the rows under test.
insert into public.meta (key, value) values ('email_daily_cap_total', '9999999'), ('email_monthly_cap_total', '9999999')
  on conflict (key) do update set value = excluded.value;

create temp table js_lines (n serial, line text);
grant insert, select on js_lines to anon, authenticated, service_role;
grant usage on sequence js_lines_n_seq to anon, authenticated, service_role;

create function pg_temp.as_user(p_uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims',
    case when p_uid is null then json_build_object('role', 'anon')::text
         else json_build_object('sub', p_uid, 'role', 'authenticated')::text end, true);
$$;

create function pg_temp.src(p_tag text) returns jsonb language sql as $$
  select jsonb_build_object(
    'slug', 'aptest-' || p_tag || '-starts', 'kind', 'ics', 'url', 'https://aptest-' || p_tag || '-starts.org/cal.ics',
    'name', 'Job starts source ' || p_tag, 'attribution', 'Listed from a test calendar.', 'lane', 'feed', 'enabled', true,
    'region', jsonb_build_object('lat', -64.0, 'lng', -126.0, 'radius_km', 25, 'timezone', 'UTC'));
$$;

create function pg_temp.items(p_tag text) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'external_id', 'a1', 'title', 'Job starts item ' || p_tag,
    'starts_at', to_char(date_trunc('hour', now()) + interval '4 days', 'YYYY-MM-DD"T"HH24:00:00"Z"'),
    'url', 'https://aptest-' || p_tag || '-starts.org/e/1', 'location', 'Test hall'));
$$;

-- pg_net's answer to a request, written by hand.
create function pg_temp.answer(p_request bigint, p_status integer, p_timed_out boolean default false, p_error text default null)
returns void language sql as $$
  insert into net._http_response (id, status_code, timed_out, error_msg, created)
  values (p_request, p_status, p_timed_out, p_error, now());
$$;

-- Time passes for one tracked call (and its round).
create function pg_temp.age(p_request bigint, p_by interval) returns void language sql as $$
  update private.ops_requests set requested_at = requested_at - p_by, round_at = round_at - p_by where request_id = p_request;
$$;

-- Time passes for every tracked call.
create function pg_temp.age_all(p_by interval) returns void language sql as $$
  update private.ops_requests set requested_at = requested_at - p_by, round_at = round_at - p_by;
$$;

-- Every job ran just now.
create function pg_temp.jobs_fresh(p_tag text) returns void language sql as $$
  delete from public.collector_job_runs;
  insert into public.collector_job_runs (job, run_id, finished_at, outcome)
  select j, 'js-' || p_tag || '-' || j, now(), 'ok'
    from unnest(array['ingest', 'discovery', 'verify', 'places_extract', 'places_files']) j;
$$;

-- Calls waiting to go out to the addresses this file is about: GitHub and the two uptime
-- addresses. Nothing else on staging asks for them, so the rows other sessions commit to this
-- queue at any moment (the notification worker, the timed jobs, pg_net taking a row) cannot
-- move the count between two readings.
create function pg_temp.queued() returns bigint language sql as $$
  select count(*) from net.http_request_queue q
   where q.url like 'https://api.github.com/%'
      or q.url in ('https://activityplanet.app/api/health', 'https://app.activityplanet.app/');
$$;

-- How many health notices of one kind a person has.
create function pg_temp.told(p_user uuid, p_alert text) returns bigint language sql as $$
  select count(*) from public.notifications n
   where n.user_id = p_user and n.kind = 'ops_alert' and n.payload ->> 'alert' = p_alert;
$$;

-- A recorded job start with its answer already in.
create function pg_temp.start_row(p_job text, p_status integer, p_outcome text, p_detail text, p_ago interval)
returns void language sql as $$
  insert into private.ops_requests (kind, target, request_id, requested_at, status_code, outcome, detail, checked_at)
  values ('job_start', p_job, -8000000 - (select count(*) from private.ops_requests), now() - p_ago, p_status, p_outcome, p_detail, now());
$$;

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  um uuid := gen_random_uuid();
  u1 uuid := gen_random_uuid();
  v_src uuid;
begin
  if exists (select 1 from vault.secrets where name = 'github_actions_token') then
    raise exception 'FAIL setup: this database holds github_actions_token. The token belongs in production only; remove it here';
  end if;
  insert into auth.users (id, instance_id, aud, role, email, created_at, updated_at)
  select u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'js-' || substr(u::text, 1, 8) || '-' || v_tag || '@example.com', now(), now()
    from unnest(array[um, u1]) as u;
  update public.profile_private set birth_date = date '1990-05-05' where user_id in (um, u1);
  update public.profiles set onboarding_completed_at = now(), guidelines_accepted_at = now(), first_name = 'Tester'
   where id in (um, u1);
  insert into public.user_roles (user_id, role) values (um, 'moderator');
  -- Staging's own state must not decide a check (all rolled back): nothing waits for the
  -- organizer checks, no region is new, every job ran, no switch is set, nothing is tracked.
  update public.organizer_claims set last_checked_at = now(), check_requested_at = null
   where status = 'pending' and method <> 'dns_txt';
  update public.feed_sources set organizer_refresh_requested_at = null where organizer_refresh_requested_at is not null;
  update public.collector_regions set last_collected_at = now()
   where first_user_at is not null and last_collected_at is null;
  delete from public.meta
   where key in ('ops_job_starts', 'ops_uptime_check', 'github_repo', 'first_night_dispatched_at')
      or key like 'ops_job_start_%';
  delete from private.ops_requests;
  perform pg_temp.jobs_fresh(v_tag);
  perform public.collector_ingest_events(pg_temp.src(v_tag), pg_temp.items(v_tag), true, true, 'js-' || v_tag || '-0');
  select id into v_src from public.feed_sources where slug = 'aptest-' || v_tag || '-starts';
  if v_src is null then
    raise exception 'FAIL setup: the test source was not created';
  end if;
  perform set_config('t.src', v_src::text, true);
  perform set_config('t.tag', v_tag, true);
  perform set_config('t.um', um::text, true);
  perform set_config('t.u1', u1::text, true);
  perform set_config('t.token', 'aptest-not-a-token-' || v_tag, true);
end $$;

-- ---------------------------------------------------------------------------
-- 1. Static
-- ---------------------------------------------------------------------------
do $$
declare
  v_fn   text;
  v_role text;
  v_p    jsonb;
begin
  if (select string_to_array(value, '.')::int[] from public.meta where key = 'schema_version') < array[2, 82] then
    raise exception 'FAIL 1 schema_version is older than 2.82';
  end if;
  foreach v_fn in array array[
    'private.ops_requests_settle()', 'private.ops_github_refused(timestamptz)', 'private.ops_job_held(text)',
    'private.ops_github_dispatch(text, text, jsonb)', 'private.ops_job_plan(text)', 'private.ops_job_start(text)',
    'private.ops_token_clean(text)',
    'private.ops_uptime_targets()', 'private.ops_uptime_check()', 'private.ops_starts_status()',
    'private.ops_scorecard_due(timestamptz)', 'private.ops_sender_stuck()', 'private.ops_job_ran_since(text, timestamptz)'] loop
    foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
      if has_function_privilege(v_role, v_fn, 'execute') then
        raise exception 'FAIL 1 % may run %', v_role, v_fn;
      end if;
    end loop;
  end loop;
  -- An earlier form of this migration had private.ops_job_ran_on_time(text); it is dropped.
  if to_regprocedure('private.ops_job_ran_on_time(text)') is not null then
    raise exception 'FAIL 1 the stand-down function of an earlier form is still here';
  end if;
  if has_function_privilege('anon', 'public.collector_first_night_dispatch()', 'execute')
     or has_function_privilege('authenticated', 'public.collector_first_night_dispatch()', 'execute')
     or has_function_privilege('service_role', 'public.collector_first_night_dispatch()', 'execute')
     or has_function_privilege('anon', 'public.ops_health_alerts()', 'execute')
     or has_function_privilege('authenticated', 'public.ops_health_alerts()', 'execute')
     or not has_function_privilege('service_role', 'public.ops_health_alerts()', 'execute')
     or has_function_privilege('anon', 'public.mod_collector_health()', 'execute')
     or not has_function_privilege('authenticated', 'public.mod_collector_health()', 'execute') then
    raise exception 'FAIL 1 grants on the rebuilt functions';
  end if;
  if not (select c.relrowsecurity from pg_class c where c.oid = 'private.ops_requests'::regclass)
     or has_table_privilege('anon', 'private.ops_requests', 'select')
     or has_table_privilege('authenticated', 'private.ops_requests', 'select')
     or has_table_privilege('authenticated', 'private.ops_requests', 'insert')
     or has_table_privilege('service_role', 'private.ops_requests', 'select')
     or has_schema_privilege('anon', 'private', 'usage') then
    raise exception 'FAIL 1 private.ops_requests is open to a client role';
  end if;
  if to_regclass('cron.job') is not null
     and (select count(*) from cron.job j
           where (j.jobname, j.schedule, j.command) in (
             ('ops-uptime-check', '1-4,16-19,31-34,46-49 * * * *', 'select private.ops_uptime_check()'),
             ('job-start-discovery', '19 2 * * *', 'select private.ops_job_start(''discovery'')'),
             ('job-start-places-extract', '17 3 * * *', 'select private.ops_job_start(''places_extract'')'),
             ('job-start-ingest', '41 5 * * *', 'select private.ops_job_start(''ingest'')'),
             ('job-start-places-files', '43 9 * * *', 'select private.ops_job_start(''places_files'')'),
             ('job-start-ingest-new', '23 * * * *', 'select private.ops_job_start(''ingest_new'')'),
             ('job-start-verify', '7,37 * * * *', 'select private.ops_job_start(''verify'')'),
             ('weekly-scorecard', '7 12,13 * * 1', 'select public.scorecard_dispatch()'))) <> 8 then
    raise exception 'FAIL 1 the eight schedules are not as the migration sets them';
  end if;
  if to_regclass('cron.job') is not null
     and (select count(*) from cron.job j where j.jobname like 'job-start-%' or j.jobname in ('ops-uptime-check', 'weekly-scorecard')) <> 8 then
    raise exception 'FAIL 1 a schedule exists twice or under another name';
  end if;
  -- Each job: the workflow file and the inputs that make the run the scheduled one.
  if private.ops_job_plan('nope') is not null or private.ops_job_plan(null) is not null then
    raise exception 'FAIL 1 an unknown job has a plan';
  end if;
  v_p := private.ops_job_plan('discovery');
  if v_p ->> 'workflow' <> 'discovery.yml' or v_p -> 'inputs' <> '{"mode": "nightly"}'::jsonb
     or v_p ->> 'runs_as' <> 'discovery' or not (v_p ->> 'due')::boolean then
    raise exception 'FAIL 1 discovery plan %', v_p;
  end if;
  v_p := private.ops_job_plan('places_extract');
  if v_p ->> 'workflow' <> 'places-extract.yml' or v_p -> 'inputs' <> '{"scheduled": "true"}'::jsonb
     or v_p ->> 'runs_as' <> 'places_extract' or not (v_p ->> 'due')::boolean then
    raise exception 'FAIL 1 places_extract plan %', v_p;
  end if;
  v_p := private.ops_job_plan('ingest');
  if v_p ->> 'workflow' <> 'collector-ingest.yml' or v_p -> 'inputs' <> '{"region": "due"}'::jsonb
     or v_p ->> 'runs_as' <> 'ingest' or not (v_p ->> 'due')::boolean then
    raise exception 'FAIL 1 ingest plan %', v_p;
  end if;
  v_p := private.ops_job_plan('ingest_new');
  if v_p ->> 'workflow' <> 'collector-ingest.yml' or v_p -> 'inputs' <> '{"region": "new", "region_limit": "5"}'::jsonb
     or v_p ->> 'runs_as' <> 'ingest' or (v_p ->> 'due')::boolean then
    raise exception 'FAIL 1 ingest_new plan % (no region is new here)', v_p;
  end if;
  v_p := private.ops_job_plan('places_files');
  if v_p ->> 'workflow' <> 'places-files.yml' or v_p -> 'inputs' <> '{"scheduled": "true"}'::jsonb
     or v_p ->> 'runs_as' <> 'places_files' or not (v_p ->> 'due')::boolean then
    raise exception 'FAIL 1 places_files plan %', v_p;
  end if;
  v_p := private.ops_job_plan('verify');
  if v_p ->> 'workflow' <> 'collector-verify.yml' or v_p -> 'inputs' <> '{}'::jsonb
     or v_p ->> 'runs_as' <> 'verify' or (v_p ->> 'due')::boolean then
    raise exception 'FAIL 1 verify plan % (nothing waits here)', v_p;
  end if;
  -- Every input value is a string: GitHub's dispatch API takes nothing else.
  if exists (select 1 from unnest(array['discovery', 'places_extract', 'ingest', 'ingest_new', 'places_files', 'verify']) j,
                    lateral jsonb_each(private.ops_job_plan(j) -> 'inputs') i
              where jsonb_typeof(i.value) <> 'string') then
    raise exception 'FAIL 1 a workflow input is not a string';
  end if;
  insert into js_lines (line) values ('1 static: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 2. Nothing off production, nothing without a token
-- ---------------------------------------------------------------------------
do $$
declare
  v_q0   bigint := pg_temp.queued();
  v_real text := public.project_url();
  -- Migration 87: production is the project meta.production_ref names.
  v_prod text := 'https://' || (select value from public.meta where key = 'production_ref') || '.supabase.co';
  v_s    jsonb;
  -- Written as bytes, so this file stays plain text and runs on a database of any encoding.
  v_bom  text := convert_from('\xefbbbf'::bytea, 'UTF8');
  v_zwsp text := convert_from('\xe2808b'::bytea, 'UTF8');
  v_nbsp text := convert_from('\xc2a0'::bytea, 'UTF8');
begin
  if private.is_production() then
    raise exception 'FAIL 2 this check is written for staging; project_url is production''s';
  end if;
  -- a. Not production, no token.
  if private.ops_job_start('ingest') is not null or public.collector_first_night_dispatch() is not null
     or private.ops_uptime_check() <> 'not_production' then
    raise exception 'FAIL 2 something ran off production';
  end if;
  v_s := private.ops_starts_status();
  if v_s ->> 'state' <> 'not_production' or v_s #>> '{uptime,state}' <> 'not_production'
     or jsonb_typeof(v_s -> 'last') <> 'null' or jsonb_typeof(v_s #> '{uptime,at}') <> 'null' then
    raise exception 'FAIL 2 status off production %', v_s;
  end if;
  -- b. As production (nothing here is committed), still no token: no job start.
  insert into public.meta (key, value) values ('project_url', v_prod)
    on conflict (key) do update set value = excluded.value;
  if not private.is_production() then
    raise exception 'FAIL 2 project_url could not be set for the checks';
  end if;
  if private.ops_job_start('ingest') is not null or private.ops_job_start('verify') is not null
     or public.collector_first_night_dispatch() is not null
     or private.ops_github_dispatch('ingest', 'collector-ingest.yml', '{}'::jsonb) is not null
     or private.ops_starts_status() ->> 'state' <> 'no_token' then
    raise exception 'FAIL 2 a start was sent without a token';
  end if;
  if exists (select 1 from public.meta where key = 'first_night_dispatched_at') then
    raise exception 'FAIL 2 the first-night limit was written although nothing was sent';
  end if;
  -- c. What a usable token is: the spaces, line ends and invisible characters a paste can carry
  -- (here a byte order mark, a zero-width space and a no-break space) are dropped from both
  -- ends; a space or anything else that is not plain printable text inside it makes it unusable.
  if private.ops_token_clean('abc') is distinct from 'abc'
     or private.ops_token_clean(E' \t abc\r\n') is distinct from 'abc'
     or private.ops_token_clean(v_bom || 'abc' || v_zwsp || v_nbsp || E'\n') is distinct from 'abc'
     or private.ops_token_clean(repeat('a', 255)) is distinct from repeat('a', 255)
     or private.ops_token_clean('!a~') is distinct from '!a~' then
    raise exception 'FAIL 2 a usable token was changed or refused';
  end if;
  if private.ops_token_clean(null) is not null or private.ops_token_clean('') is not null
     or private.ops_token_clean(E' \n\t ') is not null or private.ops_token_clean(v_nbsp) is not null
     or private.ops_token_clean('token: abc') is not null or private.ops_token_clean(E'ab\nc') is not null
     or private.ops_token_clean('ab' || v_nbsp || 'c') is not null or private.ops_token_clean('ab' || v_zwsp || 'c') is not null
     or private.ops_token_clean('ab' || chr(127) || 'c') is not null or private.ops_token_clean(repeat('a', 256)) is not null then
    raise exception 'FAIL 2 an unusable token was let through';
  end if;
  -- A saved token that is only spaces and line ends is no token, and the page says so.
  perform vault.create_secret(E' \n\t ', 'github_actions_token', 'job starts test; rolled back');
  if private.ops_job_start('ingest') is not null then
    raise exception 'FAIL 2 an empty token was used';
  end if;
  if private.ops_starts_status() ->> 'state' <> 'bad_token' then
    raise exception 'FAIL 2 an empty saved token is not shown as unusable';
  end if;
  -- Nor is one pasted with a label in front of it: nothing is sent or recorded, and the page
  -- does not say the starts are on.
  perform vault.update_secret((select id from vault.secrets where name = 'github_actions_token'),
                              'token: ' || current_setting('t.token'));
  if private.ops_job_start('ingest') is not null or public.collector_first_night_dispatch() is not null
     or private.ops_github_dispatch('ingest', 'collector-ingest.yml', '{}'::jsonb) is not null then
    raise exception 'FAIL 2 a token with a space inside was used';
  end if;
  if private.ops_starts_status() ->> 'state' <> 'bad_token' then
    raise exception 'FAIL 2 a saved token that cannot be used is not shown as unusable';
  end if;
  -- d. A real-looking one, pasted with a line end, at the real address again: still nothing.
  perform vault.update_secret((select id from vault.secrets where name = 'github_actions_token'),
                              current_setting('t.token') || E'\n');
  if v_real is null then
    delete from public.meta where key = 'project_url';
  else
    update public.meta set value = v_real where key = 'project_url';
  end if;
  if private.ops_job_start('ingest') is not null or private.ops_job_start('verify') is not null
     or public.collector_first_night_dispatch() is not null
     or private.ops_github_dispatch('ingest', 'collector-ingest.yml', '{}'::jsonb) is not null
     or private.ops_uptime_check() <> 'not_production'
     or private.ops_starts_status() ->> 'state' <> 'not_production' then
    raise exception 'FAIL 2 a job start was sent off production';
  end if;
  if pg_temp.queued() <> v_q0 or exists (select 1 from private.ops_requests) then
    raise exception 'FAIL 2 something was queued or recorded';
  end if;
  begin
    perform private.ops_job_start('nope');
    raise exception 'FAIL 2 an unknown job did not raise';
  exception when sqlstate '22023' then null;
  end;
  -- From here on the database believes it is production. Nothing below is committed.
  insert into public.meta (key, value) values ('project_url', v_prod)
    on conflict (key) do update set value = excluded.value;
  if private.ops_starts_status() ->> 'state' <> 'on' then
    raise exception 'FAIL 2 status as production with a token is not on';
  end if;
  insert into js_lines (line) values ('2 nothing off production, nothing without a token: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 3. Uptime
-- ---------------------------------------------------------------------------
do $$
declare
  um   uuid := current_setting('t.um')::uuid;
  v_q0 bigint := pg_temp.queued();
  v_site bigint;
  v_app  bigint;
  v_app2 bigint;
  v_site2 bigint;
  v_r  text;
  n    public.notifications%rowtype;
  v_s  jsonb;
begin
  -- Round 1: both asked, both answer 200.
  v_r := private.ops_uptime_check();
  if v_r <> 'asked' or pg_temp.queued() <> v_q0 + 2 then
    raise exception 'FAIL 3 the first call did not ask for both addresses (%)', v_r;
  end if;
  select request_id into v_site from private.ops_requests where kind = 'uptime' and target = 'site' and attempt = 1;
  select request_id into v_app from private.ops_requests where kind = 'uptime' and target = 'app' and attempt = 1;
  if v_site is null or v_app is null
     or (select count(distinct round_at) from private.ops_requests where kind = 'uptime') <> 1
     or not exists (select 1 from net.http_request_queue q
                     where q.id = v_site and q.method = 'GET' and q.url = 'https://activityplanet.app/api/health'
                       and q.headers ->> 'User-Agent' = 'activity-planet-uptime/1' and q.timeout_milliseconds = 20000)
     or not exists (select 1 from net.http_request_queue q
                     where q.id = v_app and q.method = 'GET' and q.url = 'https://app.activityplanet.app/'
                       and q.headers ->> 'User-Agent' = 'activity-planet-uptime/1' and q.timeout_milliseconds = 20000) then
    raise exception 'FAIL 3 the two probes are not as expected';
  end if;
  if private.ops_uptime_check() <> 'waiting' or pg_temp.queued() <> v_q0 + 2 then
    raise exception 'FAIL 3 a call before the answers did not wait';
  end if;
  perform pg_temp.answer(v_site, 200);
  perform pg_temp.answer(v_app, 200);
  if private.ops_uptime_check() <> 'ok' then
    raise exception 'FAIL 3 two 200s are not ok';
  end if;
  v_s := private.ops_starts_status();
  if v_s #>> '{uptime,state}' <> 'on' or (v_s #>> '{uptime,ok}')::integer <> 2 or (v_s #>> '{uptime,failed}')::integer <> 0
     or (v_s #>> '{uptime,waiting}')::integer <> 0 or v_s #>> '{uptime,at}' is null
     or (v_s #>> '{uptime,lost}')::integer <> 0 or (v_s #>> '{uptime,stuck}')::boolean then
    raise exception 'FAIL 3 status after a good round %', v_s -> 'uptime';
  end if;

  -- Round 2 (the first is 11 minutes old): the app fails once, then answers.
  perform pg_temp.age_all(interval '11 minutes');
  if private.ops_uptime_check() <> 'asked' then
    raise exception 'FAIL 3 no new round after 10 minutes';
  end if;
  select request_id into v_site from private.ops_requests where kind = 'uptime' and target = 'site' and attempt = 1 order by id desc limit 1;
  select request_id into v_app from private.ops_requests where kind = 'uptime' and target = 'app' and attempt = 1 order by id desc limit 1;
  perform pg_temp.answer(v_site, 200);
  perform pg_temp.answer(v_app, 503);
  v_q0 := pg_temp.queued();
  if private.ops_uptime_check() <> 'asked_again' or pg_temp.queued() <> v_q0 + 1 then
    raise exception 'FAIL 3 a target that failed once was not asked again';
  end if;
  select request_id into v_app2 from private.ops_requests where kind = 'uptime' and target = 'app' and attempt = 2 order by id desc limit 1;
  if v_app2 is null or not exists (select 1 from net.http_request_queue q where q.id = v_app2 and q.url = 'https://app.activityplanet.app/') then
    raise exception 'FAIL 3 the second probe is not for the app';
  end if;
  if private.ops_uptime_check() <> 'waiting' or pg_temp.queued() <> v_q0 + 1 then
    raise exception 'FAIL 3 the second answer was not waited for';
  end if;
  -- The panel shows each target by its latest try.
  v_s := private.ops_starts_status();
  if (v_s #>> '{uptime,ok}')::integer <> 1 or (v_s #>> '{uptime,failed}')::integer <> 0
     or (v_s #>> '{uptime,waiting}')::integer <> 1 then
    raise exception 'FAIL 3 status while the second try is out %', v_s -> 'uptime';
  end if;
  perform pg_temp.answer(v_app2, 200);
  if private.ops_uptime_check() <> 'ok' then
    raise exception 'FAIL 3 a 200 on the second try is not ok';
  end if;
  v_s := private.ops_starts_status();
  if (v_s #>> '{uptime,ok}')::integer <> 2 or (v_s #>> '{uptime,failed}')::integer <> 0
     or (v_s #>> '{uptime,waiting}')::integer <> 0 then
    raise exception 'FAIL 3 status after a second try that answered %', v_s -> 'uptime';
  end if;
  if exists (select 1 from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'site_down') then
    raise exception 'FAIL 3 a notice was sent for a round that ended well';
  end if;

  -- Round 3: the site times out twice and the app answers 500 twice.
  perform pg_temp.age_all(interval '11 minutes');
  if private.ops_uptime_check() <> 'asked' then
    raise exception 'FAIL 3 no third round';
  end if;
  select request_id into v_site from private.ops_requests where kind = 'uptime' and target = 'site' and attempt = 1 order by id desc limit 1;
  select request_id into v_app from private.ops_requests where kind = 'uptime' and target = 'app' and attempt = 1 order by id desc limit 1;
  perform pg_temp.answer(v_site, null, true, 'Timeout of 20000 ms reached');
  perform pg_temp.answer(v_app, 500);
  v_q0 := pg_temp.queued();
  if private.ops_uptime_check() <> 'asked_again' or pg_temp.queued() <> v_q0 + 2 then
    raise exception 'FAIL 3 both failed targets were not asked again';
  end if;
  select request_id into v_site2 from private.ops_requests where kind = 'uptime' and target = 'site' and attempt = 2 order by id desc limit 1;
  select request_id into v_app2 from private.ops_requests where kind = 'uptime' and target = 'app' and attempt = 2 order by id desc limit 1;
  perform pg_temp.answer(v_site2, null, false, 'Could not resolve host');
  if private.ops_uptime_check() <> 'waiting' then
    raise exception 'FAIL 3 one missing second answer did not wait';
  end if;
  if exists (select 1 from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'site_down') then
    raise exception 'FAIL 3 a notice was sent before the round was decided';
  end if;
  perform pg_temp.answer(v_app2, 500);
  if private.ops_uptime_check() <> 'down' then
    raise exception 'FAIL 3 two failures on each target are not down';
  end if;
  select * into n from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'site_down';
  if n.id is null or (n.payload ->> 'count')::integer <> 2 then
    raise exception 'FAIL 3 the site_down notice is missing or does not say 2';
  end if;
  -- (Counted in a statement of its own: a query does not see what a function it calls wrote.)
  if private.ops_uptime_check() <> 'down' then
    raise exception 'FAIL 3 a decided round changed its answer';
  end if;
  if pg_temp.told(um, 'site_down') <> 1 then
    raise exception 'FAIL 3 the same round was told twice';
  end if;
  if exists (select 1 from public.notifications where user_id = current_setting('t.u1')::uuid and kind = 'ops_alert') then
    raise exception 'FAIL 3 a member got a health notice';
  end if;
  v_s := private.ops_starts_status();
  if (v_s #>> '{uptime,failed}')::integer <> 2 or (v_s #>> '{uptime,ok}')::integer <> 0 then
    raise exception 'FAIL 3 status after a bad round %', v_s -> 'uptime';
  end if;

  -- The switch.
  insert into public.meta (key, value) values ('ops_uptime_check', 'off');
  perform pg_temp.age_all(interval '11 minutes');
  v_q0 := pg_temp.queued();
  if private.ops_uptime_check() <> 'off' or pg_temp.queued() <> v_q0
     or private.ops_starts_status() #>> '{uptime,state}' <> 'off' then
    raise exception 'FAIL 3 the off switch did not stop the check';
  end if;
  delete from public.meta where key = 'ops_uptime_check';
  delete from private.ops_requests;
  insert into js_lines (line) values ('3 uptime: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 4. Job starts
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag  text := current_setting('t.tag');
  um     uuid := current_setting('t.um')::uuid;
  v_tok  text := current_setting('t.token');
  v_src  uuid := current_setting('t.src')::uuid;
  v_q0   bigint := pg_temp.queued();
  v_id   bigint;
  v_id2  bigint;
  v_q    record;
  v_region uuid;
  v_claim uuid;
  v_base text := 'https://api.github.com/repos/SaiPutumbaka/activity-planet/actions/workflows/';
begin
  -- The request: GitHub's dispatch address for the workflow, main, the inputs, the token as
  -- bearer (without the line end it was saved with).
  v_id := private.ops_job_start('ingest');
  select * into v_q from net.http_request_queue q where q.id = v_id;
  if v_id is null or v_q.id is null or pg_temp.queued() <> v_q0 + 1 then
    raise exception 'FAIL 4 the ingest start was not queued';
  end if;
  if v_q.method <> 'POST' or v_q.url <> v_base || 'collector-ingest.yml/dispatches'
     or convert_from(v_q.body, 'UTF8')::jsonb <> '{"ref": "main", "inputs": {"region": "due"}}'::jsonb
     or v_q.headers ->> 'Authorization' <> 'Bearer ' || v_tok
     or v_q.headers ->> 'Accept' <> 'application/vnd.github+json'
     or v_q.headers ->> 'X-GitHub-Api-Version' <> '2022-11-28'
     or v_q.headers ->> 'Content-Type' <> 'application/json'
     or coalesce(v_q.headers ->> 'User-Agent', '') = ''
     or v_q.timeout_milliseconds <> 10000 then
    raise exception 'FAIL 4 the ingest request is not as expected';
  end if;
  if not exists (select 1 from private.ops_requests t
                  where t.kind = 'job_start' and t.target = 'ingest' and t.request_id = v_id
                    and t.outcome is null and t.round_at is null) then
    raise exception 'FAIL 4 the start was not recorded';
  end if;
  -- The record holds no part of the token.
  if exists (select 1 from private.ops_requests t where t::text like '%' || v_tok || '%') then
    raise exception 'FAIL 4 the token is in the record';
  end if;
  if (private.ops_starts_status() #>> '{last,job}') <> 'ingest' then
    raise exception 'FAIL 4 status does not show the last start';
  end if;
  -- Once per job in 5 minutes; another job is not held by it.
  if private.ops_job_start('ingest') is not null or pg_temp.queued() <> v_q0 + 1 then
    raise exception 'FAIL 4 a second start of the same job within 5 minutes';
  end if;
  v_id2 := private.ops_job_start('discovery');
  select * into v_q from net.http_request_queue q where q.id = v_id2;
  if v_id2 is null or v_q.url <> v_base || 'discovery.yml/dispatches'
     or convert_from(v_q.body, 'UTF8')::jsonb <> '{"ref": "main", "inputs": {"mode": "nightly"}}'::jsonb then
    raise exception 'FAIL 4 the discovery start is not as expected';
  end if;
  -- GitHub accepted it; six minutes later the job can be started again.
  perform pg_temp.answer(v_id, 204);
  perform pg_temp.age(v_id, interval '6 minutes');
  if private.ops_job_start('ingest') is null then
    raise exception 'FAIL 4 no start 6 minutes after the last';
  end if;
  v_id := private.ops_job_start('places_files');
  select * into v_q from net.http_request_queue q where q.id = v_id;
  if v_id is null or v_q.url <> v_base || 'places-files.yml/dispatches'
     or convert_from(v_q.body, 'UTF8')::jsonb <> '{"ref": "main", "inputs": {"scheduled": "true"}}'::jsonb then
    raise exception 'FAIL 4 the places_files start is not as expected';
  end if;
  v_id := private.ops_job_start('places_extract');
  select * into v_q from net.http_request_queue q where q.id = v_id;
  if v_id is null or v_q.url <> v_base || 'places-extract.yml/dispatches'
     or convert_from(v_q.body, 'UTF8')::jsonb <> '{"ref": "main", "inputs": {"scheduled": "true"}}'::jsonb then
    raise exception 'FAIL 4 the places_extract start is not as expected';
  end if;

  -- A repository name that is not one sends nothing; a valid one is used.
  delete from private.ops_requests;
  v_q0 := pg_temp.queued();
  insert into public.meta (key, value) values ('github_repo', 'not a repo');
  if private.ops_job_start('ingest') is not null or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 4 a bad meta.github_repo was used';
  end if;
  update public.meta set value = 'Someone/else-repo' where key = 'github_repo';
  v_id := private.ops_job_start('ingest');
  if v_id is null or not exists (select 1 from net.http_request_queue q where q.id = v_id
        and q.url = 'https://api.github.com/repos/Someone/else-repo/actions/workflows/collector-ingest.yml/dispatches') then
    raise exception 'FAIL 4 meta.github_repo was not used';
  end if;
  delete from public.meta where key = 'github_repo';
  begin
    perform private.ops_github_dispatch('ingest', '../../other', '{}'::jsonb);
    raise exception 'FAIL 4 a workflow name that is not a file name was taken';
  exception when sqlstate '22023' then null;
  end;
  begin
    perform private.ops_github_dispatch('ingest', 'collector-ingest.yml', '[]'::jsonb);
    raise exception 'FAIL 4 inputs that are not an object were taken';
  exception when sqlstate '22023' then null;
  end;
  begin
    perform private.ops_github_dispatch('Not A Job', 'collector-ingest.yml', '{}'::jsonb);
    raise exception 'FAIL 4 a job name that is not one was taken';
  exception when sqlstate '22023' then null;
  end;

  -- The switches.
  delete from private.ops_requests;
  insert into public.meta (key, value) values ('ops_job_start_ingest', 'off');
  if private.ops_job_start('ingest') is not null or private.ops_job_start('discovery') is null then
    raise exception 'FAIL 4 the per-job switch stopped the wrong job';
  end if;
  delete from public.meta where key = 'ops_job_start_ingest';
  delete from private.ops_requests;
  insert into public.meta (key, value) values ('ops_job_starts', 'off');
  v_q0 := pg_temp.queued();
  if private.ops_job_start('ingest') is not null or private.ops_job_start('discovery') is not null
     or public.collector_first_night_dispatch() is not null or pg_temp.queued() <> v_q0
     or private.ops_starts_status() ->> 'state' <> 'off' then
    raise exception 'FAIL 4 the main switch did not stop every start';
  end if;
  delete from public.meta where key = 'ops_job_starts';
  insert into public.meta (key, value) values ('ops_job_start_first_night', 'off');
  if public.collector_first_night_dispatch() is not null or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 4 the first-night switch did not stop it';
  end if;
  delete from public.meta where key = 'ops_job_start_first_night';

  -- verify: due only when something waits or nothing was recorded for 12 hours.
  if (private.ops_job_plan('verify') ->> 'due')::boolean or private.ops_job_start('verify') is not null
     or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 4 verify started with nothing waiting';
  end if;
  update public.collector_job_runs set finished_at = now() - interval '13 hours' where job = 'verify';
  if not (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 verify is not due after 12 hours without a run';
  end if;
  update public.collector_job_runs set finished_at = now() where job = 'verify';
  insert into public.organizer_claims (user_id, source_id, host, method, token)
  values (um, v_src, 'aptest-' || v_tag || '-starts.org', 'meta', public.organizer_token())
  returning id into v_claim;
  if not (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 a claim never checked does not make verify due';
  end if;
  v_id := private.ops_job_start('verify');
  select * into v_q from net.http_request_queue q where q.id = v_id;
  if v_id is null or v_q.url <> v_base || 'collector-verify.yml/dispatches'
     or convert_from(v_q.body, 'UTF8')::jsonb <> '{"ref": "main", "inputs": {}}'::jsonb then
    raise exception 'FAIL 4 the verify start is not as expected';
  end if;
  update public.organizer_claims set last_checked_at = now() where id = v_claim;
  if (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 a claim checked just now keeps verify due';
  end if;
  update public.organizer_claims set last_checked_at = now() - interval '7 hours' where id = v_claim;
  if not (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 a claim not checked for 6 hours does not make verify due';
  end if;
  update public.organizer_claims set last_checked_at = now(), check_requested_at = now() where id = v_claim;
  if not (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 "check now" does not make verify due';
  end if;
  update public.organizer_claims set method = 'dns_txt' where id = v_claim;
  if (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 a DNS claim (the Edge Function''s) makes verify due';
  end if;
  update public.organizer_claims set method = 'meta', status = 'failed', failure = 'expired' where id = v_claim;
  if (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 a closed claim makes verify due';
  end if;
  -- Refresh now on a connected calendar.
  update public.feed_sources
     set origin = 'organizer', slug = 'org-' || substr(md5(v_tag), 1, 12), organizer_id = um,
         organizer_refresh_requested_at = now(), organizer_stopped_at = null
   where id = v_src;
  if not (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 "refresh now" does not make verify due';
  end if;
  update public.feed_sources set organizer_stopped_at = now() where id = v_src;
  if (private.ops_job_plan('verify') ->> 'due')::boolean then
    raise exception 'FAIL 4 a stopped calendar''s refresh makes verify due';
  end if;
  update public.feed_sources set organizer_refresh_requested_at = null, organizer_stopped_at = null where id = v_src;

  -- A member-made region: its insert starts the first-night run (the trigger of migration 82),
  -- recorded as first_night.
  if (private.ops_job_plan('ingest_new') ->> 'due')::boolean or private.ops_job_start('ingest_new') is not null then
    raise exception 'FAIL 4 ingest_new started with no new region';
  end if;
  delete from private.ops_requests;
  delete from public.meta where key = 'first_night_dispatched_at';
  perform set_config('ap.first_night_pinged', '', true);
  v_q0 := pg_temp.queued();
  insert into public.collector_regions (point, radius_km, label, first_user_at)
  values (extensions.ST_SetSRID(extensions.ST_MakePoint(-126.5, -64.5), 4326)::extensions.geography, 25,
          'aptest ' || v_tag, now())
  returning id into v_region;
  select t.request_id into v_id from private.ops_requests t where t.kind = 'job_start' and t.target = 'first_night';
  select * into v_q from net.http_request_queue q where q.id = v_id;
  if v_id is null or pg_temp.queued() <> v_q0 + 1 or (select count(*) from private.ops_requests) <> 1
     or v_q.url <> v_base || 'collector-ingest.yml/dispatches'
     or convert_from(v_q.body, 'UTF8')::jsonb <> '{"ref": "main", "inputs": {"region": "new", "region_limit": "5"}}'::jsonb
     or v_q.headers ->> 'Authorization' <> 'Bearer ' || v_tok
     or not exists (select 1 from public.meta where key = 'first_night_dispatched_at') then
    raise exception 'FAIL 4 a new member-made region did not start the first-night run as expected';
  end if;
  -- Held for 5 minutes, by its own limit and by the record.
  if public.collector_first_night_dispatch() is not null or pg_temp.queued() <> v_q0 + 1 then
    raise exception 'FAIL 4 a second first-night dispatch within 5 minutes';
  end if;
  update public.meta set value = (now() - interval '6 minutes')::text where key = 'first_night_dispatched_at';
  if public.collector_first_night_dispatch() is not null then
    raise exception 'FAIL 4 the record did not hold the first-night dispatch';
  end if;
  -- GitHub accepted it (the dispatcher reads the answer itself: a member's insert can come
  -- between two of the timed jobs); six minutes later the next one goes out.
  perform pg_temp.answer(v_id, 204);
  perform pg_temp.age(v_id, interval '6 minutes');
  if public.collector_first_night_dispatch() is null then
    raise exception 'FAIL 4 no first-night dispatch 6 minutes after the last';
  end if;
  if not exists (select 1 from private.ops_requests t where t.request_id = v_id and t.outcome = 'ok' and t.status_code = 204) then
    raise exception 'FAIL 4 the first-night dispatcher did not read the last answer';
  end if;
  -- GitHub did not accept the last one: it waits a day.
  delete from private.ops_requests;
  update public.meta set value = (now() - interval '6 minutes')::text where key = 'first_night_dispatched_at';
  perform pg_temp.start_row('first_night', 422, 'failed', null, interval '1 hour');
  if public.collector_first_night_dispatch() is not null then
    raise exception 'FAIL 4 a first-night dispatch right after GitHub answered 422';
  end if;
  delete from private.ops_requests;

  -- ingest_new: due only while a member-made region of the last 14 days was never collected.
  if not (private.ops_job_plan('ingest_new') ->> 'due')::boolean then
    raise exception 'FAIL 4 a new member-made region does not make ingest_new due';
  end if;
  v_id := private.ops_job_start('ingest_new');
  select * into v_q from net.http_request_queue q where q.id = v_id;
  if v_id is null or v_q.url <> v_base || 'collector-ingest.yml/dispatches'
     or convert_from(v_q.body, 'UTF8')::jsonb <> '{"ref": "main", "inputs": {"region": "new", "region_limit": "5"}}'::jsonb then
    raise exception 'FAIL 4 the ingest_new start is not as expected';
  end if;
  update public.collector_regions set created_at = now() - interval '16 days' where id = v_region;
  if (private.ops_job_plan('ingest_new') ->> 'due')::boolean then
    raise exception 'FAIL 4 a region older than 14 days keeps ingest_new due';
  end if;
  update public.collector_regions set created_at = now(), first_user_at = null where id = v_region;
  if (private.ops_job_plan('ingest_new') ->> 'due')::boolean then
    raise exception 'FAIL 4 a region no member made keeps ingest_new due';
  end if;
  update public.collector_regions set first_user_at = now(), last_collected_at = now() where id = v_region;
  if (private.ops_job_plan('ingest_new') ->> 'due')::boolean then
    raise exception 'FAIL 4 a collected region keeps ingest_new due';
  end if;
  delete from private.ops_requests;
  delete from public.meta where key = 'first_night_dispatched_at';
  insert into js_lines (line) values ('4 job starts: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 5. Answers and guards
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag  text := current_setting('t.tag');
  um     uuid := current_setting('t.um')::uuid;
  v_src  uuid := current_setting('t.src')::uuid;
  v_q0   bigint;
  v_id   bigint;
  v_n    integer;
  v_got  text[];
  v_s    jsonb;
  v_since timestamptz;
begin
  -- Settling: what each answer becomes.
  insert into private.ops_requests (kind, target, request_id, round_at) values
    ('job_start', 'ingest', -7000001, null),      -- 204
    ('job_start', 'ingest', -7000002, null),      -- 500
    ('job_start', 'ingest', -7000003, null),      -- timeout
    ('job_start', 'ingest', -7000004, null),      -- no connection
    ('uptime', 'site', -7000005, now()),          -- 204: an uptime probe needs exactly 200
    ('uptime', 'app', -7000006, now()),           -- 200
    ('job_start', 'ingest', -7000007, null),      -- an answer from another time
    ('job_start', 'ingest', -7000008, null),      -- no answer, 11 minutes old
    ('job_start', 'ingest', -7000009, null);      -- no answer, 5 minutes old
  perform pg_temp.answer(-7000001, 204);
  perform pg_temp.answer(-7000002, 500);
  perform pg_temp.answer(-7000003, null, true, 'Timeout of 10000 ms reached');
  perform pg_temp.answer(-7000004, null, false, 'Could not connect to server');
  perform pg_temp.answer(-7000005, 204);
  perform pg_temp.answer(-7000006, 200);
  insert into net._http_response (id, status_code, timed_out, created) values (-7000007, 204, false, now() + interval '11 minutes');
  perform pg_temp.age(-7000008, interval '11 minutes');
  perform pg_temp.age(-7000009, interval '5 minutes');
  v_n := private.ops_requests_settle();
  if v_n <> 7 then
    raise exception 'FAIL 5 settle changed % rows, not 7', v_n;
  end if;
  select array_agg(coalesce(t.outcome, '-') || '/' || coalesce(t.status_code::text, '-') || '/' || coalesce(t.detail, '-')
                   order by t.request_id desc)
    into v_got
    from private.ops_requests t where t.request_id between -7000009 and -7000001;
  if v_got <> array['ok/204/-', 'failed/500/-', 'failed/-/timeout', 'failed/-/error', 'failed/204/-', 'ok/200/-',
                    '-/-/-', 'lost/-/-', '-/-/-'] then
    raise exception 'FAIL 5 settled rows are %', v_got;
  end if;
  if private.ops_requests_settle() <> 0 then
    raise exception 'FAIL 5 a second settle changed rows again';
  end if;
  if exists (select 1 from private.ops_requests t where (t.outcome is null) <> (t.checked_at is null)) then
    raise exception 'FAIL 5 checked_at does not go with the outcome';
  end if;
  delete from private.ops_requests;
  delete from net._http_response where id between -7000009 and -7000001;

  -- The refusal rule on its own.
  perform pg_temp.start_row('ingest', 401, 'failed', null, interval '1 hour');
  if not private.ops_github_refused(now() - interval '2 days') or not private.ops_github_refused(null)
     or private.ops_github_refused(now() - interval '30 minutes') then
    raise exception 'FAIL 5 a 401 an hour ago: refused unless the token was saved after it';
  end if;
  update private.ops_requests set requested_at = now() - interval '7 hours';
  if private.ops_github_refused(now() - interval '2 days') then
    raise exception 'FAIL 5 a 401 from 7 hours ago still stops the starts';
  end if;
  update private.ops_requests set requested_at = now() - interval '1 hour', status_code = 403;
  if not private.ops_github_refused(now() - interval '2 days') then
    raise exception 'FAIL 5 a 403 does not stop the starts';
  end if;
  update private.ops_requests set status_code = 404;
  if private.ops_github_refused(now() - interval '2 days') then
    raise exception 'FAIL 5 a 404 stops every start';
  end if;
  delete from private.ops_requests;

  -- End to end: GitHub answers 401; nothing more is sent until the token is saved again. The
  -- token here was saved at this transaction's time, so the refused start is put 30 seconds
  -- after it (its answer still falls inside the request's 10 minutes).
  v_id := private.ops_job_start('ingest');
  if v_id is null then raise exception 'FAIL 5 no start to refuse'; end if;
  perform pg_temp.answer(v_id, 401);
  update private.ops_requests set requested_at = now() + interval '30 seconds' where request_id = v_id;
  v_q0 := pg_temp.queued();
  if private.ops_job_start('discovery') is not null or private.ops_job_start('places_files') is not null
     or public.collector_first_night_dispatch() is not null or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 5 a start was sent after GitHub refused the token';
  end if;
  if (select t.outcome || '/' || t.status_code from private.ops_requests t where t.request_id = v_id) <> 'failed/401'
     or private.ops_starts_status() ->> 'state' <> 'refused'
     or (private.ops_starts_status() #>> '{last,status}')::integer <> 401 then
    raise exception 'FAIL 5 the refusal is not recorded or not shown';
  end if;
  -- The refusal is older than the token (as after saving a new one): starts go out again.
  update private.ops_requests set requested_at = now() - interval '1 hour' where request_id = v_id;
  if private.ops_starts_status() ->> 'state' <> 'on' or private.ops_job_start('discovery') is null then
    raise exception 'FAIL 5 starts stay stopped after the token was saved again';
  end if;
  delete from private.ops_requests;

  -- A 404 (no such workflow) or 422 (inputs not accepted) stops that job for 24 hours, no other.
  perform pg_temp.start_row('places_files', 404, 'failed', null, interval '2 hours');
  perform pg_temp.start_row('discovery', 422, 'failed', null, interval '23 hours');
  v_q0 := pg_temp.queued();
  if private.ops_job_start('places_files') is not null or private.ops_job_start('discovery') is not null
     or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 5 a job GitHub did not accept was started again within 24 hours';
  end if;
  if private.ops_job_start('ingest') is null then
    raise exception 'FAIL 5 a 404 for one job stopped another';
  end if;
  update private.ops_requests set requested_at = now() - interval '25 hours' where status_code in (404, 422);
  if private.ops_job_start('places_files') is null or private.ops_job_start('discovery') is null then
    raise exception 'FAIL 5 a job is still held 25 hours after a 404 or 422';
  end if;
  delete from private.ops_requests;

  -- While no tracked call gets an answer (pg_net is not sending), no start is queued: it would
  -- only go out late, with every other one, when the sender runs again. Judged on the calls
  -- asked 2 to 30 minutes ago.
  if private.ops_sender_stuck() then
    raise exception 'FAIL 5 stuck although nothing was asked';
  end if;
  insert into private.ops_requests (kind, target, request_id, attempt, round_at, requested_at, outcome)
  values ('uptime', 'site', -7100001, 1, now() - interval '18 minutes', now() - interval '18 minutes', 'lost'),
         ('uptime', 'app',  -7100002, 1, now() - interval '18 minutes', now() - interval '18 minutes', 'lost'),
         ('uptime', 'site', -7100003, 1, now() - interval '3 minutes',  now() - interval '3 minutes',  null);
  if not private.ops_sender_stuck() then
    raise exception 'FAIL 5 calls without one answer are not seen as a stalled sender';
  end if;
  v_q0 := pg_temp.queued();
  if private.ops_job_start('ingest') is not null or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 5 a start was queued while no call gets an answer';
  end if;
  if (private.ops_starts_status() ->> 'state') <> 'stuck' then
    raise exception 'FAIL 5 the panel does not say the starts are paused: %', private.ops_starts_status() ->> 'state';
  end if;
  -- The uptime part says it too, and whatever the starter's state: before a token is saved, or
  -- with the starts switched off, that line is the only place the page can show it.
  v_s := private.ops_starts_status();
  if not (v_s #>> '{uptime,stuck}')::boolean or (v_s #>> '{uptime,waiting}')::integer <> 1
     or (v_s #>> '{uptime,lost}')::integer <> 0 or (v_s #>> '{uptime,ok}')::integer <> 0
     or (v_s #>> '{uptime,failed}')::integer <> 0 then
    raise exception 'FAIL 5 the uptime part does not show a stalled sender: %', v_s -> 'uptime';
  end if;
  insert into public.meta (key, value) values ('ops_job_starts', 'off');
  v_s := private.ops_starts_status();
  if v_s ->> 'state' <> 'off' or not (v_s #>> '{uptime,stuck}')::boolean then
    raise exception 'FAIL 5 with the starts off the uptime part no longer shows a stalled sender: %', v_s;
  end if;
  delete from public.meta where key = 'ops_job_starts';
  -- Off production nothing is asked, so the page does not call anything stuck there.
  update public.meta set value = 'https://example.supabase.co' where key = 'project_url';
  v_s := private.ops_starts_status();
  if v_s ->> 'state' <> 'not_production' or (v_s #>> '{uptime,stuck}')::boolean then
    raise exception 'FAIL 5 the uptime part says stuck off production: %', v_s;
  end if;
  update public.meta
     set value = 'https://' || (select m.value from public.meta m where m.key = 'production_ref') || '.supabase.co'
   where key = 'project_url';
  if not private.is_production() then
    raise exception 'FAIL 5 project_url could not be set back for the checks';
  end if;
  -- One answer, even a failed one, shows the sender works.
  update private.ops_requests set outcome = 'failed', status_code = 503, checked_at = now() where request_id = -7100003;
  if private.ops_sender_stuck() or (private.ops_starts_status() ->> 'state') <> 'on' then
    raise exception 'FAIL 5 an answered call did not lift the pause';
  end if;
  v_s := private.ops_starts_status();
  if (v_s #>> '{uptime,stuck}')::boolean or (v_s #>> '{uptime,failed}')::integer <> 1
     or (v_s #>> '{uptime,waiting}')::integer <> 0 or (v_s #>> '{uptime,lost}')::integer <> 0 then
    raise exception 'FAIL 5 the uptime part after one answer: %', v_s -> 'uptime';
  end if;
  if private.ops_job_start('ingest') is null then
    raise exception 'FAIL 5 starts did not resume once a call was answered';
  end if;
  delete from private.ops_requests where kind = 'job_start';
  -- A call asked under 2 minutes ago says nothing yet, and one over 30 minutes old no longer does.
  update private.ops_requests set outcome = null, status_code = null, checked_at = null,
         requested_at = now() - interval '1 minute', round_at = now() - interval '1 minute'
   where request_id = -7100003;
  update private.ops_requests set requested_at = now() - interval '31 minutes', round_at = now() - interval '31 minutes'
   where request_id in (-7100001, -7100002);
  if private.ops_sender_stuck() then
    raise exception 'FAIL 5 calls too new or too old to judge were counted';
  end if;
  -- Exactly 2 minutes old counts; so does a call still waiting for its answer.
  update private.ops_requests set requested_at = now() - interval '2 minutes', round_at = now() - interval '2 minutes'
   where request_id = -7100003;
  if not private.ops_sender_stuck() then
    raise exception 'FAIL 5 a call waiting 2 minutes for its answer was not counted';
  end if;
  delete from private.ops_requests;
  -- A round nobody answered is shown as lost, not as nothing: both addresses asked 12 minutes
  -- ago, no answer, and a timed job (not the next uptime round) has read the answers since.
  insert into private.ops_requests (kind, target, request_id, attempt, round_at, requested_at)
  values ('uptime', 'site', -7200001, 1, now() - interval '12 minutes', now() - interval '12 minutes'),
         ('uptime', 'app',  -7200002, 1, now() - interval '12 minutes', now() - interval '12 minutes');
  perform private.ops_requests_settle();
  v_s := private.ops_starts_status();
  if (v_s #>> '{uptime,lost}')::integer <> 2 or (v_s #>> '{uptime,waiting}')::integer <> 0
     or (v_s #>> '{uptime,ok}')::integer <> 0 or (v_s #>> '{uptime,failed}')::integer <> 0
     or not (v_s #>> '{uptime,stuck}')::boolean then
    raise exception 'FAIL 5 a round nobody answered is not shown as lost: %', v_s -> 'uptime';
  end if;
  delete from private.ops_requests;

  -- Three accepted starts with no good run recorded since: the job waits 6 hours. verify is due
  -- (a calendar's owner pressed Refresh now) and last ran well 9 hours ago.
  update public.feed_sources
     set origin = 'organizer', slug = 'org-' || substr(md5(v_tag), 1, 12), organizer_id = um,
         organizer_refresh_requested_at = now(), organizer_stopped_at = null
   where id = v_src;
  update public.collector_job_runs set finished_at = now() - interval '9 hours' where job = 'verify';
  perform pg_temp.start_row('verify', 204, 'ok', null, interval '2 hours');
  perform pg_temp.start_row('verify', 204, 'ok', null, interval '1 hour');
  if private.ops_job_start('verify') is null then
    raise exception 'FAIL 5 two starts without a recorded run already hold the job';
  end if;
  update private.ops_requests set status_code = 204, outcome = 'ok', checked_at = now(), requested_at = now() - interval '10 minutes'
   where target = 'verify' and outcome is null;
  v_q0 := pg_temp.queued();
  if private.ops_job_start('verify') is not null or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 5 a fourth start although three recorded no run';
  end if;
  -- A start GitHub did not accept is not one of the three.
  update private.ops_requests set outcome = 'failed', status_code = 500 where target = 'verify' and requested_at = now() - interval '2 hours';
  if private.ops_job_start('verify') is null then
    raise exception 'FAIL 5 a failed start was counted as an accepted one';
  end if;
  delete from private.ops_requests where target = 'verify' and outcome is null;
  update private.ops_requests set outcome = 'ok', status_code = 204 where target = 'verify';
  -- Six hours after the latest start it is tried again.
  update private.ops_requests set requested_at = requested_at - interval '6 hours' where target = 'verify';
  if private.ops_job_start('verify') is null then
    raise exception 'FAIL 5 the job is still held 6 hours after its last start';
  end if;
  delete from private.ops_requests where target = 'verify' and outcome is null;
  update private.ops_requests set requested_at = requested_at + interval '6 hours' where target = 'verify';
  if private.ops_job_start('verify') is not null then
    raise exception 'FAIL 5 the hold did not come back';
  end if;
  -- A good run recorded after the starts lifts it; a failed run does not.
  insert into public.collector_job_runs (job, run_id, finished_at, outcome)
  values ('verify', 'js-' || v_tag || '-bad', now() - interval '5 minutes', 'failed');
  if private.ops_job_start('verify') is not null then
    raise exception 'FAIL 5 a failed run lifted the hold';
  end if;
  insert into public.collector_job_runs (job, run_id, finished_at, outcome)
  values ('verify', 'js-' || v_tag || '-good', now() - interval '4 minutes', 'ok');
  if private.ops_job_start('verify') is null then
    raise exception 'FAIL 5 a good run did not lift the hold';
  end if;
  update public.feed_sources set organizer_refresh_requested_at = null where id = v_src;
  delete from private.ops_requests;
  perform pg_temp.jobs_fresh(v_tag);

  -- discovery is not started while its last run of the past 24 hours failed: with a probe code
  -- that fails the gate, GitHub's own late run makes the one try a day, not this start as well.
  update public.collector_job_runs set outcome = 'failed', finished_at = now() - interval '17 hours' where job = 'discovery';
  v_q0 := pg_temp.queued();
  if (private.ops_job_plan('discovery') ->> 'due')::boolean or private.ops_job_start('discovery') is not null
     or pg_temp.queued() <> v_q0 then
    raise exception 'FAIL 5 discovery was started although its last run failed 17 hours ago';
  end if;
  -- Another job's failed run holds nothing, and neither does a partial one.
  update public.collector_job_runs set outcome = 'failed' where job = 'places_files';
  if not (private.ops_job_plan('places_files') ->> 'due')::boolean then
    raise exception 'FAIL 5 a failed run holds a job other than discovery';
  end if;
  update public.collector_job_runs set outcome = 'partial' where job = 'discovery';
  if not (private.ops_job_plan('discovery') ->> 'due')::boolean then
    raise exception 'FAIL 5 a partial discovery run holds the start';
  end if;
  update public.collector_job_runs set outcome = 'failed' where job = 'discovery';
  -- The latest run decides: an older good one does not lift it, a later good one does.
  insert into public.collector_job_runs (job, run_id, finished_at, outcome)
  values ('discovery', 'js-' || v_tag || '-older', now() - interval '20 hours', 'ok');
  if (private.ops_job_plan('discovery') ->> 'due')::boolean then
    raise exception 'FAIL 5 an older good run lifted the wait after a failed discovery run';
  end if;
  insert into public.collector_job_runs (job, run_id, finished_at, outcome)
  values ('discovery', 'js-' || v_tag || '-later', now() - interval '9 hours', 'ok');
  if not (private.ops_job_plan('discovery') ->> 'due')::boolean then
    raise exception 'FAIL 5 a later good run did not bring the discovery start back';
  end if;
  -- A failed run over 24 hours old no longer holds it (without GitHub's run it is tried again).
  delete from public.collector_job_runs
   where job = 'discovery' and run_id in ('js-' || v_tag || '-older', 'js-' || v_tag || '-later');
  update public.collector_job_runs set finished_at = now() - interval '25 hours' where job = 'discovery';
  if not (private.ops_job_plan('discovery') ->> 'due')::boolean or private.ops_job_start('discovery') is null then
    raise exception 'FAIL 5 a failed discovery run of 25 hours ago still holds the start';
  end if;
  delete from private.ops_requests;
  perform pg_temp.jobs_fresh(v_tag);

  -- One budget a night for places extract: GitHub's own scheduled run asks whether a run the
  -- database started since its scheduled time ended well, and stands down when one did.
  -- v_since stands for that time (the latest 03:17 UTC), 7 hours ago here. The run on record
  -- says neither who started it nor when it began (a record from before this change): no.
  v_since := now() - interval '7 hours';
  update public.collector_job_runs set finished_at = v_since + interval '10 minutes';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 ran since although the run does not say who started it';
  end if;
  -- A run by hand for a named region that began after that time and ended ok is not the night's
  -- run (no starter), and neither is GitHub's own scheduled run (the asker's kind).
  update public.collector_job_runs set started_at = v_since + interval '20 seconds' where job = 'places_extract';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a run by hand counts as the night''s run';
  end if;
  update public.collector_job_runs set stats = '{"starter": "github"}' where job = 'places_extract';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 GitHub''s own run counts as the database''s';
  end if;
  -- The run the database started 20 seconds after that time ended ok: yes.
  update public.collector_job_runs set stats = '{"starter": "database", "tiles": 3}' where job = 'places_extract';
  if not private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a good run the database started since the scheduled time is not seen';
  end if;
  -- Only that job, and only with a time.
  if private.ops_job_ran_since('places_files', v_since) or private.ops_job_ran_since('nope', v_since)
     or private.ops_job_ran_since(null, v_since) or private.ops_job_ran_since('places_extract', null) then
    raise exception 'FAIL 5 ran since for another job, or without a time';
  end if;
  update public.collector_job_runs set stats = '{}', started_at = null where job = 'places_extract';
  update public.collector_job_runs set stats = '{"starter": "database"}', started_at = v_since + interval '20 seconds'
   where job = 'places_files';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 another job''s run counts for places extract';
  end if;
  if not private.ops_job_ran_since('places_files', v_since) then
    raise exception 'FAIL 5 the question does not go by the job it is asked about';
  end if;
  update public.collector_job_runs set stats = '{}', started_at = null where job = 'places_files';
  -- A partial run counts; a failed one does not (GitHub's own run is then the retry).
  update public.collector_job_runs
     set stats = '{"starter": "database"}', started_at = v_since + interval '20 seconds', outcome = 'partial'
   where job = 'places_extract';
  if not private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a partial run since the scheduled time is not seen';
  end if;
  update public.collector_job_runs set outcome = 'failed' where job = 'places_extract';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a failed run counts as the night''s run';
  end if;
  update public.collector_job_runs set outcome = 'ok' where job = 'places_extract';
  -- It goes by when the run began: at that very second counts, a second earlier does not, even
  -- though the run ended after it (last night's long run, or one already going at that time).
  update public.collector_job_runs set started_at = v_since where job = 'places_extract';
  if not private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a run that began at the scheduled second is not seen';
  end if;
  update public.collector_job_runs set started_at = v_since - interval '1 second' where job = 'places_extract';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a run that began before the scheduled time counts';
  end if;
  -- A record without a start time says nothing.
  update public.collector_job_runs set started_at = null where job = 'places_extract';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a run with no start time counts';
  end if;
  -- The latest run the database started decides. Tonight's failed, then it was run again and
  -- ended ok: yes. A good run, then a later one that failed: no.
  update public.collector_job_runs set started_at = v_since + interval '20 seconds', outcome = 'failed'
   where job = 'places_extract';
  insert into public.collector_job_runs (job, run_id, started_at, finished_at, outcome, stats)
  values ('places_extract', 'js-' || v_tag || '-again', v_since + interval '4 hours', v_since + interval '5 hours', 'ok',
          '{"starter": "database"}');
  if not private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a good second run after a failed one is not seen';
  end if;
  update public.collector_job_runs set outcome = 'failed' where run_id = 'js-' || v_tag || '-again';
  update public.collector_job_runs set outcome = 'ok' where run_id = 'js-' || v_tag || '-places_extract';
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 an earlier good run counts although the latest one failed';
  end if;
  -- A run by hand for a named region after it changes nothing: it is not one of the database's.
  insert into public.collector_job_runs (job, run_id, started_at, finished_at, outcome)
  values ('places_extract', 'js-' || v_tag || '-hand', v_since + interval '6 hours', v_since + interval '6 hours 30 minutes', 'ok');
  if private.ops_job_ran_since('places_extract', v_since) then
    raise exception 'FAIL 5 a run by hand after a failed night counts as the night''s run';
  end if;
  delete from public.collector_job_runs where run_id in ('js-' || v_tag || '-again', 'js-' || v_tag || '-hand');
  -- A time over 25 hours back is not a scheduled time of today or yesterday: no, whatever ran.
  update public.collector_job_runs set started_at = now() - interval '24 hours 50 minutes' where job = 'places_extract';
  if not private.ops_job_ran_since('places_extract', now() - interval '24 hours 59 minutes') then
    raise exception 'FAIL 5 a scheduled time of 24 hours 59 minutes ago is refused';
  end if;
  if private.ops_job_ran_since('places_extract', now() - interval '25 hours 1 minute') then
    raise exception 'FAIL 5 a time over 25 hours back is answered';
  end if;
  delete from private.ops_requests;
  perform pg_temp.jobs_fresh(v_tag);
  insert into js_lines (line) values ('5 answers and guards: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 6. Alerts
-- ---------------------------------------------------------------------------
do $$
declare
  um     uuid := current_setting('t.um')::uuid;
  v_day  text := to_char((now() at time zone 'UTC')::date, 'YYYY-MM-DD');
  v_yday text := to_char((now() at time zone 'UTC')::date - 1, 'YYYY-MM-DD');
  v_noon_y timestamptz := date_trunc('day', now(), 'UTC') - interval '12 hours';
  v_total integer;
  v_failed integer;
  v_total2 integer;
  v_failed2 integer;
  v_add  integer;
  -- The coming UTC midnight (hours, not "1 day": a day is as long as the session's zone says).
  v_midnight timestamptz := date_trunc('day', now(), 'UTC') + interval '24 hours';
  n      public.notifications%rowtype;
  v_week date := private.scorecard_last_week();
  v_due  boolean := private.ops_scorecard_due(now());
  v_tz   text := current_setting('TimeZone');
begin
  if to_regclass('net._http_response') is null then
    raise exception 'FAIL 6 pg_net is not installed here';
  end if;
  if public.project_url() is null or not exists (select 1 from vault.secrets where name = 'scorecard_secret') then
    raise exception 'FAIL 6 this database has no project_url or scorecard_secret, so the scorecard rule cannot be checked';
  end if;
  -- Last week's scorecard counts as sent while the other alerts are checked.
  insert into public.scorecard_runs (week_start, counts, status, sent_at) values (v_week, '{}'::jsonb, 'sent', now())
    on conflict (week_start) do update set status = 'sent', sent_at = now(), error = null;

  -- Tracked calls are not Edge Function calls: 30 failed uptime answers change nothing, while
  -- other failed calls are an alert that counts only those.
  select count(*), count(*) filter (where r.timed_out or r.error_msg is not null or r.status_code >= 400)
    into v_total, v_failed
    from net._http_response r where r.created > now() - interval '6 hours';
  insert into private.ops_requests (kind, target, request_id, round_at)
  select 'uptime', 'site', -6000000 - g, now() from generate_series(1, 30) g;
  insert into net._http_response (id, status_code, timed_out, created)
  select -6000000 - g, 599, false, now() from generate_series(1, 30) g;
  v_add := v_total + 3;
  insert into net._http_response (id, status_code, timed_out, created)
  select -6100000 - g, 598, false, now() from generate_series(1, v_add) g;
  perform public.ops_health_alerts();
  -- The alert counts every answer of the last 6 hours, other sessions' too, and the pg_net
  -- worker commits and removes answers at any moment. So the others are read again after the
  -- call, and what the alert counted must lie between the two readings. They nearly always
  -- agree, and the check is then exact.
  select count(*), count(*) filter (where r.timed_out or r.error_msg is not null or r.status_code >= 400)
    into v_total2, v_failed2
    from net._http_response r
   where r.created > now() - interval '6 hours' and r.id not between -6999999 and -6000000;
  select * into n from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'http_errors';
  if n.id is null
     or (n.payload ->> 'count')::integer not between least(v_failed, v_failed2) + v_add and greatest(v_failed, v_failed2) + v_add
     or (n.payload ->> 'total')::integer not between least(v_total, v_total2) + v_add and greatest(v_total, v_total2) + v_add then
    raise exception 'FAIL 6 http_errors counts % of %, expected % of % (or % of %)',
      n.payload ->> 'count', n.payload ->> 'total', v_failed + v_add, v_total + v_add, v_failed2 + v_add, v_total2 + v_add;
  end if;
  if (select count(*) from private.ops_requests t where t.request_id between -6000030 and -6000001 and t.outcome = 'failed') <> 30 then
    raise exception 'FAIL 6 the health job did not settle the tracked calls';
  end if;
  if pg_temp.told(um, 'job_start_failed') + pg_temp.told(um, 'calls_unanswered') + pg_temp.told(um, 'scorecard_missed') <> 0 then
    raise exception 'FAIL 6 a new alert fired with nothing wrong';
  end if;
  delete from private.ops_requests;

  -- job_start_failed. Today: a 429 alone, then timeouts with it (three failures).
  perform pg_temp.start_row('verify', 429, 'failed', null, interval '0');
  perform public.ops_health_alerts();
  if pg_temp.told(um, 'job_start_failed') <> 0 then
    raise exception 'FAIL 6 one 429 was told';
  end if;
  perform pg_temp.start_row('ingest', null, 'failed', 'timeout', interval '0');
  perform public.ops_health_alerts();
  if pg_temp.told(um, 'job_start_failed') <> 0 then
    raise exception 'FAIL 6 two failures that are no 4xx were told';
  end if;
  perform pg_temp.start_row('ingest', null, 'failed', 'timeout', interval '0');
  -- An accepted start and a lost one are not failures.
  perform pg_temp.start_row('discovery', 204, 'ok', null, interval '0');
  perform pg_temp.start_row('discovery', null, 'lost', null, interval '0');
  perform public.ops_health_alerts();
  select * into n from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'job_start_failed';
  if pg_temp.told(um, 'job_start_failed') <> 1 or n.dedupe_key <> 'ops_alert:job_start_failed:' || v_day || ':' || um
     or n.payload ->> 'day' <> v_day or (n.payload ->> 'count')::integer <> 3
     or n.payload ->> 'top' <> 'timeout' or n.payload ->> 'names' <> 'ingest, verify' or n.payload ? 'key' then
    raise exception 'FAIL 6 today''s job_start_failed notice: % %', n.dedupe_key, n.payload;
  end if;
  -- Yesterday: a single 401 is told at once, under yesterday's day.
  perform pg_temp.start_row('discovery', 401, 'failed', null, now() - v_noon_y);
  perform public.ops_health_alerts();
  select * into n from public.notifications where user_id = um and kind = 'ops_alert'
     and payload ->> 'alert' = 'job_start_failed' and payload ->> 'day' = v_yday;
  if pg_temp.told(um, 'job_start_failed') <> 2 or n.dedupe_key <> 'ops_alert:job_start_failed:' || v_yday || ':' || um
     or (n.payload ->> 'count')::integer <> 1 or n.payload ->> 'top' <> '401' or n.payload ->> 'names' <> 'discovery' then
    raise exception 'FAIL 6 yesterday''s job_start_failed notice: % %', n.dedupe_key, n.payload;
  end if;
  if public.ops_health_alerts() <> 0 then
    raise exception 'FAIL 6 a second run added notices';
  end if;
  delete from private.ops_requests;

  -- calls_unanswered: four lost calls in the last 3 hours; older ones do not count.
  insert into private.ops_requests (kind, target, request_id, round_at, requested_at, outcome, checked_at)
  select 'uptime', 'site', -6200000 - g, now() - interval '4 hours', now() - interval '4 hours', 'lost', now() from generate_series(1, 5) g;
  insert into private.ops_requests (kind, target, request_id, round_at, requested_at, outcome, checked_at)
  select 'uptime', 'app', -6300000 - g, now() - interval '20 minutes', now() - interval '20 minutes', 'lost', now() from generate_series(1, 3) g;
  if public.ops_health_alerts() <> 0 then
    raise exception 'FAIL 6 three lost calls in 3 hours were told';
  end if;
  insert into private.ops_requests (kind, target, request_id, requested_at, outcome, checked_at)
  values ('job_start', 'ingest', -6400001, now() - interval '15 minutes', 'lost', now());
  perform public.ops_health_alerts();
  select * into n from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'calls_unanswered';
  -- Under the UTC day of the newest lost call.
  if pg_temp.told(um, 'calls_unanswered') <> 1 or (n.payload ->> 'count')::integer <> 4 or n.payload ? 'key'
     or n.dedupe_key <> 'ops_alert:calls_unanswered:' || to_char((now() - interval '15 minutes') at time zone 'UTC', 'YYYY-MM-DD') || ':' || um then
    raise exception 'FAIL 6 the calls_unanswered notice: % %', n.dedupe_key, n.payload;
  end if;
  if public.ops_health_alerts() <> 0 then
    raise exception 'FAIL 6 the same lost calls were told twice';
  end if;
  -- A lost start is not a failed one: three of them in one day (the number that makes
  -- job_start_failed) are told by calls_unanswered only. The earlier job_start_failed notices
  -- go first; with them in place a wrong one would be dropped as already told and this check
  -- could not fail.
  delete from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'job_start_failed';
  insert into private.ops_requests (kind, target, request_id, requested_at, outcome, checked_at)
  select 'job_start', 'ingest', -6400001 - g, now() - interval '15 minutes', 'lost', now() from generate_series(1, 2) g;
  if public.ops_health_alerts() <> 0 or pg_temp.told(um, 'job_start_failed') <> 0
     or pg_temp.told(um, 'calls_unanswered') <> 1 then
    raise exception 'FAIL 6 lost starts were told as failed ones, or the same lost calls twice';
  end if;
  -- An outage that runs past midnight is told once more, under the new day; and when it is
  -- over, the old calls sliding out of the 3 hours change nothing, because the key is the day
  -- of the newest lost call. The window has no upper end, so a call dated just after the coming
  -- UTC midnight stands for the first one lost on the new day.
  insert into private.ops_requests (kind, target, request_id, round_at, requested_at, outcome, checked_at)
  values ('uptime', 'site', -6500001, v_midnight + interval '1 minute', v_midnight + interval '1 minute', 'lost', now());
  perform public.ops_health_alerts();
  select * into n from public.notifications
   where user_id = um and kind = 'ops_alert'
     and dedupe_key = 'ops_alert:calls_unanswered:' || to_char(v_midnight at time zone 'UTC', 'YYYY-MM-DD') || ':' || um;
  if pg_temp.told(um, 'calls_unanswered') <> 2 or n.id is null or (n.payload ->> 'count')::integer <> 7 then
    raise exception 'FAIL 6 the outage was not told once more under the new day: % notices, %',
      pg_temp.told(um, 'calls_unanswered'), n.payload;
  end if;
  -- The calls of the old day leave the window: still the new day's key, nothing new is told.
  delete from private.ops_requests where request_id between -6400003 and -6400001;
  update private.ops_requests set requested_at = v_midnight + interval '2 minutes', round_at = v_midnight + interval '2 minutes'
   where request_id between -6300003 and -6300001;
  if public.ops_health_alerts() <> 0 or pg_temp.told(um, 'calls_unanswered') <> 2 then
    raise exception 'FAIL 6 the same outage was told again after the old day''s calls left the window';
  end if;

  -- Rows older than 7 days are removed, younger ones stay.
  delete from private.ops_requests;
  perform pg_temp.start_row('ingest', 204, 'ok', null, interval '8 days');
  perform pg_temp.start_row('ingest', 204, 'ok', null, interval '6 days');
  perform public.ops_health_alerts();
  if (select count(*) from private.ops_requests) <> 1
     or exists (select 1 from private.ops_requests where requested_at < now() - interval '7 days') then
    raise exception 'FAIL 6 the 7-day cleanup';
  end if;
  delete from private.ops_requests;

  -- scorecard_missed: looked at from Monday 14:00 UTC to the end of the week (2027-01-04 is a
  -- Monday). Before that this run can only check that nothing is told.
  -- (in a session whose own clock is far from UTC: the rule must not follow it)
  perform set_config('TimeZone', 'Pacific/Auckland', true);
  if private.ops_scorecard_due(timestamptz '2027-01-04 00:00+00') or private.ops_scorecard_due(timestamptz '2027-01-04 13:59:59+00')
     or not private.ops_scorecard_due(timestamptz '2027-01-04 14:00+00') or not private.ops_scorecard_due(timestamptz '2027-01-06 03:00+00')
     or not private.ops_scorecard_due(timestamptz '2027-01-10 23:59:59+00') or private.ops_scorecard_due(timestamptz '2027-01-11 00:00+00')
     -- the same instants written in another zone
     or private.ops_scorecard_due(timestamptz '2027-01-04 08:59-05') or not private.ops_scorecard_due(timestamptz '2027-01-04 09:00-05') then
    raise exception 'FAIL 6 when the scorecard is looked for';
  end if;
  perform set_config('TimeZone', v_tz, true);
  if pg_temp.told(um, 'scorecard_missed') <> 0 then
    raise exception 'FAIL 6 scorecard_missed was told for a week that is sent';
  end if;
  update public.scorecard_runs set status = 'failed', sent_at = null, error = 'test' where week_start = v_week;
  perform public.ops_health_alerts();
  select * into n from public.notifications where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'scorecard_missed';
  if v_due then
    if pg_temp.told(um, 'scorecard_missed') <> 1 or n.payload ->> 'week' <> to_char(v_week, 'YYYY-MM-DD')
       or n.payload ->> 'status' <> 'failed' or n.payload ? 'key'
       or n.dedupe_key <> 'ops_alert:scorecard_missed:' || to_char(v_week, 'YYYY-MM-DD') || ':' || um then
      raise exception 'FAIL 6 the scorecard_missed notice: % %', n.dedupe_key, n.payload;
    end if;
    -- The same week is told once, whatever its row turns into.
    delete from public.scorecard_runs where week_start = v_week;
    if public.ops_health_alerts() <> 0 then
      raise exception 'FAIL 6 the same week was told twice';
    end if;
  elsif n.id is not null then
    raise exception 'FAIL 6 scorecard_missed was told before Monday 14:00 UTC';
  end if;
  -- No row at all for the week is told as status none.
  delete from public.notifications where user_id = um and payload ->> 'alert' = 'scorecard_missed';
  delete from public.scorecard_runs where week_start = v_week;
  perform public.ops_health_alerts();
  if (pg_temp.told(um, 'scorecard_missed') = 1
      and exists (select 1 from public.notifications where user_id = um and payload ->> 'alert' = 'scorecard_missed'
                   and payload ->> 'status' = 'none')) is distinct from v_due then
    raise exception 'FAIL 6 a missing scorecard row: told is not %', v_due;
  end if;
  insert into js_lines (line) values ('6 alerts: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 7. The health panel
-- ---------------------------------------------------------------------------
do $$
declare
  h jsonb;
begin
  perform pg_temp.start_row('ingest', 204, 'ok', null, interval '1 hour');
  perform pg_temp.as_user(current_setting('t.u1')::uuid);
  execute 'set local role authenticated';
  begin
    perform public.mod_collector_health();
    raise exception 'FAIL 7 a member read the health panel';
  exception when others then
    if sqlerrm <> 'forbidden' then raise exception 'FAIL 7 member: %', sqlerrm; end if;
  end;
  -- A signed-in member cannot reach the internals either.
  begin
    perform private.ops_job_start('ingest');
    raise exception 'FAIL 7 a member started a job';
  exception when others then
    if sqlerrm not like 'permission denied%' then raise exception 'FAIL 7 member start: %', sqlerrm; end if;
  end;
  begin
    perform private.ops_starts_status();
    raise exception 'FAIL 7 a member read the starter''s state';
  exception when others then
    if sqlerrm not like 'permission denied%' then raise exception 'FAIL 7 member status: %', sqlerrm; end if;
  end;
  begin
    perform 1 from private.ops_requests;
    raise exception 'FAIL 7 a member read the tracked calls';
  exception when others then
    if sqlerrm not like 'permission denied%' then raise exception 'FAIL 7 member table: %', sqlerrm; end if;
  end;
  execute 'reset role';
  perform pg_temp.as_user(current_setting('t.um')::uuid);
  execute 'set local role authenticated';
  h := public.mod_collector_health();
  execute 'reset role';
  if h -> 'jobs' is null or h -> 'starts' is null
     or h #>> '{starts,state}' <> 'on' or h #>> '{starts,last,job}' <> 'ingest' or h #>> '{starts,last,outcome}' <> 'ok'
     or (h #>> '{starts,last,status}')::integer <> 204 or h #>> '{starts,last,at}' is null
     or h #>> '{starts,uptime,state}' <> 'on' then
    raise exception 'FAIL 7 the moderator panel: %', h -> 'starts';
  end if;
  -- The panel never carries the token.
  if h::text like '%' || current_setting('t.token') || '%' then
    raise exception 'FAIL 7 the panel holds the token';
  end if;
  -- With a signed-in user in the session the starters refuse even for the owner role.
  begin
    perform private.ops_job_start('ingest');
    raise exception 'FAIL 7 a start with a signed-in user';
  exception when others then
    if sqlerrm <> 'forbidden' then raise exception 'FAIL 7 start as a user: %', sqlerrm; end if;
  end;
  begin
    perform private.ops_uptime_check();
    raise exception 'FAIL 7 an uptime check with a signed-in user';
  exception when others then
    if sqlerrm <> 'forbidden' then raise exception 'FAIL 7 uptime as a user: %', sqlerrm; end if;
  end;
  insert into js_lines (line) values ('7 the health panel: ok');
end $$;

select line as job_starts from (
  select 0 as n, 'job_starts: all assertions passed' as line
  union all
  select n, line from js_lines) x
order by n;

rollback;
