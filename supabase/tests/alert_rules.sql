-- ============================================================================
-- Staging check for migration 20270118000100_alert_rules.sql (migration 85),
-- alerts that fire for real problems. One transaction: a throwaway moderator
-- and member and a test source on an invented host (aptest-<tag>-alerts.org;
-- nothing is fetched); every other source and job is made healthy for the
-- length of the transaction so staging's own state cannot decide a check;
-- asserts in DO blocks that raise on failure, then everything is rolled back.
-- Prints pass/fail lines only.
--
--   1 Static: version; collector_job_stale_after reads meta (stable); nobody
--     but the service role runs the alert functions; ops-health-alerts is
--     scheduled hourly.
--   2 Job limits: organizer checks 24 hours and the daily jobs 36; a meta row
--     overrides one and a bad value is ignored; the snapshot marks a job
--     overdue after 37 hours, not after 30, and says its limit; a source is
--     stale after 50 hours, not after 30.
--   3 Failing streak: three batches that read nothing give 3 and a retry of
--     the same run adds nothing; a batch with only listed ids, and an
--     incomplete batch with items, each reset it.
--   4 Alerts: sources_failing needs 7 in a row (6 sends nothing), names the
--     source and comes once per set and week; jobs_overdue names the job;
--     sources_stale stays quiet while the ingest job is overdue and names the
--     source once it is not; a member gets none.
--   5 Outbound calls and scheduled jobs: 1 to 3 failures among 22 are no
--     alert, half of them are, and so are 10 whatever the total; with real
--     rows the http_errors notice says how
--     many of how many and the most common failure, cron_failures names the
--     job, each is keyed by the UTC day of its latest failure, and a second
--     run adds nothing.
-- ============================================================================
begin;

-- Migration 77: the account-wide email budget must not hide the rows under test.
insert into public.meta (key, value) values ('email_daily_cap_total', '9999999'), ('email_monthly_cap_total', '9999999')
  on conflict (key) do update set value = excluded.value;
-- No override from an earlier setting decides the defaults checked below.
delete from public.meta where key like 'collector_job_stale_hours_%';

create temp table ar_lines (n serial, line text);
grant insert, select on ar_lines to anon, authenticated, service_role;
grant usage on sequence ar_lines_n_seq to anon, authenticated, service_role;

create function pg_temp.src(p_tag text) returns jsonb language sql as $$
  select jsonb_build_object(
    'slug', 'aptest-' || p_tag || '-alerts', 'kind', 'ics', 'url', 'https://aptest-' || p_tag || '-alerts.org/cal.ics',
    'name', 'Alert rules source ' || p_tag, 'attribution', 'Listed from a test calendar.', 'lane', 'feed', 'enabled', true,
    'region', jsonb_build_object('lat', -63.0, 'lng', -125.0, 'radius_km', 25, 'timezone', 'UTC'));
$$;

create function pg_temp.items(p_tag text) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'external_id', 'a1', 'title', 'Alert rules item ' || p_tag,
    'starts_at', to_char(date_trunc('hour', now()) + interval '4 days', 'YYYY-MM-DD"T"HH24:00:00"Z"'),
    'url', 'https://aptest-' || p_tag || '-alerts.org/e/1', 'location', 'Test hall'));
$$;

-- Every job ran just now, except the ones a check ages on purpose.
create function pg_temp.jobs_fresh(p_tag text) returns void language sql as $$
  delete from public.collector_job_runs;
  insert into public.collector_job_runs (job, run_id, finished_at, outcome)
  select j, 'ar-' || p_tag || '-' || j, now(), 'ok'
    from unnest(array['ingest', 'discovery', 'verify', 'places_extract', 'places_files']) j;
$$;

create function pg_temp.streak(p_tag text) returns integer language sql as $$
  select collector_fail_streak::integer from public.feed_sources where slug = 'aptest-' || p_tag || '-alerts';
$$;

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  um uuid := gen_random_uuid();
  u1 uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, created_at, updated_at)
  select u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'ar-' || substr(u::text, 1, 8) || '-' || v_tag || '@example.com', now(), now()
    from unnest(array[um, u1]) as u;
  update public.profile_private set birth_date = date '1990-05-05' where user_id in (um, u1);
  update public.profiles set onboarding_completed_at = now(), guidelines_accepted_at = now(), first_name = 'Tester'
   where id in (um, u1);
  insert into public.user_roles (user_id, role) values (um, 'moderator');
  -- Staging's own sources and jobs are healthy while this runs (rolled back).
  update public.feed_sources set collector_fail_streak = 0, last_error = null, collector_seen_at = now()
   where collector;
  perform pg_temp.jobs_fresh(v_tag);
  perform public.collector_ingest_events(pg_temp.src(v_tag), pg_temp.items(v_tag), true, true, 'ar-' || v_tag || '-0');
  perform set_config('t.tag', v_tag, true);
  perform set_config('t.um', um::text, true);
  perform set_config('t.u1', u1::text, true);
end $$;

-- ---------------------------------------------------------------------------
-- 1. Static
-- ---------------------------------------------------------------------------
do $$
begin
  if (select string_to_array(value, '.')::int[] from public.meta where key = 'schema_version') < array[2, 81] then
    raise exception 'FAIL 1 schema_version is older than 2.81';
  end if;
  if (select provolatile from pg_proc where oid = 'public.collector_job_stale_after(text)'::regprocedure) <> 's' then
    raise exception 'FAIL 1 collector_job_stale_after reads meta, so it must be stable';
  end if;
  if has_function_privilege('anon', 'public.ops_health_alerts()', 'execute')
     or has_function_privilege('authenticated', 'public.ops_health_alerts()', 'execute')
     or not has_function_privilege('service_role', 'public.ops_health_alerts()', 'execute')
     or has_function_privilege('authenticated', 'public.collector_health_alerts()', 'execute')
     or not has_function_privilege('service_role', 'public.collector_health_alerts()', 'execute')
     or has_function_privilege('authenticated', 'public.collector_health_snapshot()', 'execute')
     or has_function_privilege('authenticated', 'public.collector_job_stale_after(text)', 'execute')
     or has_function_privilege('authenticated', 'private.ops_http_alert_due(integer, integer)', 'execute')
     or has_function_privilege('authenticated', 'public.collector_ingest_events(jsonb, jsonb, boolean, boolean, text, jsonb)', 'execute')
     or not has_function_privilege('service_role', 'public.collector_ingest_events(jsonb, jsonb, boolean, boolean, text, jsonb)', 'execute') then
    raise exception 'FAIL 1 the rebuilt functions have the wrong grants';
  end if;
  if to_regclass('cron.job') is not null
     and not exists (select 1 from cron.job where jobname = 'ops-health-alerts' and schedule = '17 * * * *') then
    raise exception 'FAIL 1 ops-health-alerts is not hourly at minute 17';
  end if;
  insert into ar_lines (line) values ('1 static: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 2. Job limits and the snapshot
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag  text := current_setting('t.tag');
  v_slug text := 'aptest-' || v_tag || '-alerts';
  h      jsonb;
begin
  if public.collector_job_stale_after('verify') <> interval '24 hours'
     or public.collector_job_stale_after('ingest') <> interval '36 hours'
     or public.collector_job_stale_after('places_files') <> interval '36 hours' then
    raise exception 'FAIL 2 the default limits are not 24 and 36 hours';
  end if;
  insert into public.meta (key, value) values ('collector_job_stale_hours_verify', '5');
  if public.collector_job_stale_after('verify') <> interval '5 hours'
     or public.collector_job_stale_after('ingest') <> interval '36 hours' then
    raise exception 'FAIL 2 a meta row did not override one job';
  end if;
  update public.meta set value = 'soon' where key = 'collector_job_stale_hours_verify';
  if public.collector_job_stale_after('verify') <> interval '24 hours' then
    raise exception 'FAIL 2 a value that is not a number was used';
  end if;
  update public.meta set value = '0' where key = 'collector_job_stale_hours_verify';
  if public.collector_job_stale_after('verify') <> interval '24 hours' then
    raise exception 'FAIL 2 zero hours was used';
  end if;
  update public.meta set value = '1000' where key = 'collector_job_stale_hours_verify';
  if public.collector_job_stale_after('verify') <> interval '24 hours' then
    raise exception 'FAIL 2 a value over 999 was used';
  end if;
  delete from public.meta where key = 'collector_job_stale_hours_verify';

  -- 30 hours is inside the limit (GitHub starts the daily jobs up to about 30 hours apart).
  update public.collector_job_runs set finished_at = now() - interval '30 hours' where job = 'places_files';
  h := public.collector_health_snapshot();
  if (h #>> '{jobs,places_files,overdue}')::boolean is distinct from false then
    raise exception 'FAIL 2 a job is overdue after 30 hours';
  end if;
  update public.collector_job_runs set finished_at = now() - interval '37 hours' where job = 'places_files';
  h := public.collector_health_snapshot();
  if (h #>> '{jobs,places_files,overdue}')::boolean is distinct from true
     or (h #>> '{jobs,places_files,overdue_after_hours}')::integer is distinct from 36
     or (h #>> '{jobs,verify,overdue_after_hours}')::integer is distinct from 24
     or (h #>> '{jobs,ingest,overdue}')::boolean is distinct from false
     or (h ->> 'stale_after_hours')::integer is distinct from 48 then
    raise exception 'FAIL 2 the snapshot does not show the 37-hour job as overdue with its limit';
  end if;
  perform pg_temp.jobs_fresh(v_tag);

  update public.feed_sources set collector_seen_at = now() - interval '30 hours' where slug = v_slug;
  if exists (select 1 from jsonb_array_elements(public.collector_health_snapshot() -> 'stale') x where x.value ->> 'slug' = v_slug) then
    raise exception 'FAIL 2 a source is stale after 30 hours';
  end if;
  update public.feed_sources set collector_seen_at = now() - interval '50 hours' where slug = v_slug;
  if not exists (select 1 from jsonb_array_elements(public.collector_health_snapshot() -> 'stale') x
                  where x.value ->> 'slug' = v_slug and (x.value ->> 'hours')::int >= 49) then
    raise exception 'FAIL 2 a source is not stale after 50 hours';
  end if;
  update public.feed_sources set collector_seen_at = now() where slug = v_slug;
  insert into ar_lines (line) values ('2 job limits and snapshot: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 3. The failing streak
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag text := current_setting('t.tag');
  i     integer;
begin
  if pg_temp.streak(v_tag) <> 0 then raise exception 'FAIL 3 the streak does not start at 0'; end if;
  for i in 1..3 loop
    perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, 'ar-' || v_tag || '-e' || i);
  end loop;
  if pg_temp.streak(v_tag) <> 3 then
    raise exception 'FAIL 3 three batches that read nothing give %, not 3', pg_temp.streak(v_tag);
  end if;
  -- The third post again under the same run id (its answer was lost): one bad night is one.
  perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, 'ar-' || v_tag || '-e3');
  if pg_temp.streak(v_tag) <> 3 then
    raise exception 'FAIL 3 a retry of the same run made the streak %', pg_temp.streak(v_tag);
  end if;
  -- A sampled listing with nothing new in the window: no items, but the listed id was read.
  perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, 'ar-' || v_tag || '-s', '["a1"]'::jsonb);
  if pg_temp.streak(v_tag) <> 0 then
    raise exception 'FAIL 3 a batch with a listed id left the streak at %', pg_temp.streak(v_tag);
  end if;
  for i in 1..2 loop
    perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, 'ar-' || v_tag || '-f' || i);
  end loop;
  if pg_temp.streak(v_tag) <> 2 then raise exception 'FAIL 3 two empty batches give %, not 2', pg_temp.streak(v_tag); end if;
  -- A sampled listing is never complete: its items must reset the streak all the same.
  perform public.collector_ingest_events(pg_temp.src(v_tag), pg_temp.items(v_tag), false, true, 'ar-' || v_tag || '-i');
  if pg_temp.streak(v_tag) <> 0 then
    raise exception 'FAIL 3 an incomplete batch with items left the streak at %', pg_temp.streak(v_tag);
  end if;
  -- A seen list that is not an array is nothing listed, not an error here.
  perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, 'ar-' || v_tag || '-n', null);
  if pg_temp.streak(v_tag) <> 1 then raise exception 'FAIL 3 an empty batch without a seen list gives %, not 1', pg_temp.streak(v_tag); end if;
  perform public.collector_ingest_events(pg_temp.src(v_tag), pg_temp.items(v_tag), true, true, 'ar-' || v_tag || '-c');
  if pg_temp.streak(v_tag) <> 0 then raise exception 'FAIL 3 a complete batch did not reset the streak'; end if;
  insert into ar_lines (line) values ('3 failing streak: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 4. Alerts
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag  text := current_setting('t.tag');
  v_slug text := 'aptest-' || v_tag || '-alerts';
  v_name text := 'Alert rules source ' || v_tag;
  um     uuid := current_setting('t.um')::uuid;
  u1     uuid := current_setting('t.u1')::uuid;
  n      public.notifications%rowtype;
  v_cnt  integer;
begin
  perform pg_temp.jobs_fresh(v_tag);
  update public.feed_sources set collector_seen_at = now() where collector;

  -- Six in a row: on the panel's list (from 3), no alert yet.
  update public.feed_sources set collector_fail_streak = 6 where slug = v_slug;
  if not exists (select 1 from jsonb_array_elements(public.collector_health_snapshot() -> 'failing') x where x.value ->> 'slug' = v_slug) then
    raise exception 'FAIL 4 a streak of 6 is not on the panel''s failing list';
  end if;
  perform public.collector_health_alerts();
  -- Staging's own gate or budgets may alert; only the three kinds under test are checked.
  if exists (select 1 from public.notifications
              where user_id = um and kind = 'collector_alert'
                and payload ->> 'alert' in ('jobs_overdue', 'sources_stale', 'sources_failing')) then
    raise exception 'FAIL 4 a healthy collector, or a streak of 6, sent an alert';
  end if;

  -- Seven: one notice that names the source.
  update public.feed_sources set collector_fail_streak = 7 where slug = v_slug;
  perform public.collector_health_alerts();
  select * into n from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'sources_failing';
  if n.id is null then raise exception 'FAIL 4 a streak of 7 sent no sources_failing alert'; end if;
  if (n.payload ->> 'count')::integer is distinct from 1 or n.payload ->> 'names' is distinct from v_name then
    raise exception 'FAIL 4 the sources_failing notice does not name the one source';
  end if;
  if n.dedupe_key !~ ('^collector_alert:sources_failing:[0-9]{4}-W[0-9]{2}:[0-9a-f]{8}:' || um::text || '$') then
    raise exception 'FAIL 4 the sources_failing key is not per week and set';
  end if;
  if n.email_status <> 'skipped' or n.push_status <> 'skipped' then
    raise exception 'FAIL 4 a collector alert is queued for email or push';
  end if;
  -- The next hour, and a longer streak the next day: the same set, so no second notice.
  update public.feed_sources set collector_fail_streak = 9 where slug = v_slug;
  perform public.collector_health_alerts();
  select count(*) into v_cnt from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'sources_failing';
  if v_cnt <> 1 then raise exception 'FAIL 4 the same failing set was announced % times', v_cnt; end if;
  update public.feed_sources set collector_fail_streak = 0 where slug = v_slug;

  -- The ingest job is overdue and the source went unread: jobs_overdue says so, sources_stale
  -- stays quiet.
  update public.collector_job_runs set finished_at = now() - interval '37 hours' where job = 'ingest';
  update public.feed_sources set collector_seen_at = now() - interval '50 hours' where slug = v_slug;
  perform public.collector_health_alerts();
  select * into n from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue';
  if n.id is null or n.payload ->> 'names' is distinct from 'ingest' or (n.payload ->> 'count')::integer is distinct from 1 then
    raise exception 'FAIL 4 jobs_overdue does not name the ingest job';
  end if;
  if exists (select 1 from public.notifications
              where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'sources_stale') then
    raise exception 'FAIL 4 sources_stale was sent while the ingest job was overdue';
  end if;
  -- The job ran, the source was still skipped: now it is the source's own problem.
  update public.collector_job_runs set finished_at = now() where job = 'ingest';
  perform public.collector_health_alerts();
  select * into n from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'sources_stale';
  if n.id is null or n.payload ->> 'names' is distinct from v_name or (n.payload ->> 'count')::integer is distinct from 1 then
    raise exception 'FAIL 4 sources_stale does not name the unread source';
  end if;
  if exists (select 1 from public.notifications where user_id = u1 and kind in ('collector_alert', 'ops_alert')) then
    raise exception 'FAIL 4 a member got an alert';
  end if;
  insert into ar_lines (line) values ('4 alerts: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 5. Outbound calls and scheduled jobs
-- ---------------------------------------------------------------------------
do $$
declare
  um       uuid := current_setting('t.um')::uuid;
  v_today  text := to_char(now() at time zone 'UTC', 'YYYY-MM-DD');
  v_total  integer;
  v_failed integer;
  v_add    integer;
  v_cron   integer;
  v_more   integer;
  v_job    bigint;
  v_day    text;
  n        public.notifications%rowtype;
begin
  -- What December 2026 looked like: one to three failures in a window of about 22 calls.
  if private.ops_http_alert_due(22, 1) or private.ops_http_alert_due(22, 3) or private.ops_http_alert_due(22, 9)
     or private.ops_http_alert_due(500, 9) then
    raise exception 'FAIL 5 a few failed calls among many are an alert';
  end if;
  if not private.ops_http_alert_due(22, 11) or not private.ops_http_alert_due(22, 22)
     or not private.ops_http_alert_due(5, 3) or not private.ops_http_alert_due(3, 3) then
    raise exception 'FAIL 5 half of the calls failing is not an alert';
  end if;
  -- One function that fails every time among a busy one that works: 10 are enough on their own.
  if not private.ops_http_alert_due(22, 10) or not private.ops_http_alert_due(500, 10) then
    raise exception 'FAIL 5 ten failed calls are not an alert';
  end if;
  -- Two failures are never enough, however few calls there were.
  if private.ops_http_alert_due(2, 2) or private.ops_http_alert_due(0, 0)
     or private.ops_http_alert_due(null, null) or private.ops_http_alert_due(10, null) then
    raise exception 'FAIL 5 fewer than three failures are an alert';
  end if;
  if to_regclass('net._http_response') is null or to_regclass('cron.job_run_details') is null then
    raise exception 'FAIL 5 pg_net or pg_cron is missing here, so the alert queries cannot be checked';
  end if;

  -- Real rows (rolled back with the rest). Failed calls just now, enough to be over half of the
  -- window whatever this project's own calls were, and all of one kind.
  select count(*), count(*) filter (where r.timed_out or r.error_msg is not null or r.status_code >= 400)
    into v_total, v_failed
    from net._http_response r where r.created > now() - interval '6 hours';
  v_add := v_total + 3;
  insert into net._http_response (id, status_code, timed_out, created)
  select -1000000 - g, 599, false, now() from generate_series(1, v_add) g;

  -- Failed runs of one job 23 hours ago, more of them than any other job has.
  select j.jobid into v_job from cron.job j where j.jobname = 'ops-health-alerts';
  if v_job is null then raise exception 'FAIL 5 the ops-health-alerts job is not scheduled'; end if;
  select count(*) into v_cron from cron.job_run_details d
   where d.start_time > now() - interval '1 day' and d.status = 'failed';
  v_more := v_cron + 1;
  insert into cron.job_run_details (jobid, runid, database, username, command, status, return_message, start_time, end_time)
  select v_job, -1000000 - g, current_database(), current_user, 'select 1', 'failed', 'alert rules test',
         now() - interval '23 hours', now() - interval '23 hours'
    from generate_series(1, v_more) g;
  select to_char(max(d.start_time) at time zone 'UTC', 'YYYY-MM-DD') into v_day
    from cron.job_run_details d where d.start_time > now() - interval '1 day' and d.status = 'failed';

  if public.ops_health_alerts() < 2 then
    raise exception 'FAIL 5 ops_health_alerts added fewer than two notices';
  end if;

  select * into n from public.notifications
   where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'http_errors';
  if n.id is null then
    raise exception 'FAIL 5 failed calls that are over half of the window sent no http_errors alert';
  end if;
  -- A call of the project's own may land between the count above and the alert's: allow two.
  if (n.payload ->> 'count')::integer not between v_failed + v_add and v_failed + v_add + 2
     or (n.payload ->> 'total')::integer not between v_total + v_add and v_total + v_add + 2
     or n.payload ->> 'top' is distinct from '599' or n.payload ? 'key' then
    raise exception 'FAIL 5 the http_errors notice does not say how many of how many and the most common failure';
  end if;
  if n.dedupe_key is distinct from 'ops_alert:http_errors:' || v_today || ':' || um::text then
    raise exception 'FAIL 5 the http_errors key is not the UTC day of the latest failure';
  end if;

  select * into n from public.notifications
   where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'cron_failures';
  if n.id is null then raise exception 'FAIL 5 failed scheduled runs sent no cron_failures alert'; end if;
  if (n.payload ->> 'count')::integer not between v_cron + v_more and v_cron + v_more + 2
     or n.payload ->> 'names' is null or n.payload ->> 'names' not like 'ops-health-alerts%' or n.payload ? 'key' then
    raise exception 'FAIL 5 the cron_failures notice does not name the job that failed most';
  end if;
  -- Runs that failed 23 hours ago are keyed by their own day, so after midnight the hourly job
  -- does not announce them a second time.
  if n.dedupe_key is distinct from 'ops_alert:cron_failures:' || v_day || ':' || um::text then
    raise exception 'FAIL 5 the cron_failures key is not the UTC day of the latest failed run';
  end if;
  if v_cron = 0 and v_day is distinct from to_char((now() - interval '23 hours') at time zone 'UTC', 'YYYY-MM-DD') then
    raise exception 'FAIL 5 the latest failed run is not the one from 23 hours ago';
  end if;

  if public.ops_health_alerts() <> 0 then
    raise exception 'FAIL 5 a second run the same hour added notices';
  end if;
  insert into ar_lines (line) values ('5 outbound calls and scheduled jobs: ok');
end $$;

select line as alert_rules from (
  select 0 as n, 'alert_rules: all assertions passed' as line
  union all
  select n, line from ar_lines) x
order by n;

rollback;
