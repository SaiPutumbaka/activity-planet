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
--   3 Failing streak. Without the collector's gap flag (an older caller): three
--     incomplete batches with nothing in them give 3, a retry of the same run
--     adds nothing, a batch with only listed ids and an incomplete batch with
--     items each reset it. With the flag: a failed read that brought nothing
--     adds one, a read that went through and found nothing resets and never
--     climbs, a failed read that still brought items resets. An item error in
--     the first chunk of a large post counts once and stays on the row through
--     the run's later chunks and a retry; the next run clears it.
--   4 Alerts: sources_failing needs 7 in a row (6 sends nothing) or an item
--     error, names the source and comes once per set and week; jobs_overdue
--     names the job, is not blocked by a notice the old rule wrote that day,
--     comes again the same day when another job falls behind and not when
--     one catches up or when the day's notices together already name every
--     late job; sources_stale stays quiet while the ingest job is
--     overdue and names the source once it is not; a member gets none.
--   5 Outbound calls and scheduled jobs: 1 to 3 failures among 22 are no
--     alert, half of them are, and so are 10 whatever the total; the key is
--     today's day only when today's calls reach the bar on their own, else
--     yesterday's; with real rows the http_errors notice says how many of how
--     many and the most common failure; cron_failures comes per day and set of
--     failed jobs with the day, how many jobs and their names, again when a
--     second job fails that day, not when a failed job comes back under a new
--     id, and a second run adds nothing.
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

-- An item the import cannot save (its start is not a time): an item error.
create function pg_temp.bad_items(p_tag text) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object(
    'external_id', 'b1', 'title', 'Alert rules bad item ' || p_tag, 'starts_at', 'not-a-time',
    'url', 'https://aptest-' || p_tag || '-alerts.org/e/b1', 'location', 'Test hall'));
$$;

create function pg_temp.last_error(p_tag text) returns text language sql as $$
  select last_error from public.feed_sources where slug = 'aptest-' || p_tag || '-alerts';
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
     or has_function_privilege('authenticated', 'private.ops_http_alert_day(integer, integer, integer, integer, date)', 'execute')
     or has_function_privilege('anon', 'public.collector_ingest_events(jsonb, jsonb, boolean, boolean, text, jsonb, boolean)', 'execute')
     or has_function_privilege('authenticated', 'public.collector_ingest_events(jsonb, jsonb, boolean, boolean, text, jsonb, boolean)', 'execute')
     or not has_function_privilege('service_role', 'public.collector_ingest_events(jsonb, jsonb, boolean, boolean, text, jsonb, boolean)', 'execute') then
    raise exception 'FAIL 1 the rebuilt functions have the wrong grants';
  end if;
  -- Two functions of that name would make a call with six named arguments ambiguous.
  if (select count(*) from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
       where ns.nspname = 'public' and p.proname = 'collector_ingest_events') <> 1 then
    raise exception 'FAIL 1 collector_ingest_events is not exactly one function';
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
  v_run text := 'ar-' || current_setting('t.tag');
  v_res jsonb;
  i     integer;
begin
  if pg_temp.streak(v_tag) <> 0 then raise exception 'FAIL 3 the streak does not start at 0'; end if;

  -- (a) A caller that does not send the gap flag: incomplete and empty is taken as a failed read.
  for i in 1..3 loop
    perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, v_run || '-e' || i);
  end loop;
  if pg_temp.streak(v_tag) <> 3 then
    raise exception 'FAIL 3 three batches that read nothing give %, not 3', pg_temp.streak(v_tag);
  end if;
  -- The third post again under the same run id (its answer was lost): one bad night is one.
  perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, v_run || '-e3');
  if pg_temp.streak(v_tag) <> 3 then
    raise exception 'FAIL 3 a retry of the same run made the streak %', pg_temp.streak(v_tag);
  end if;
  -- A sampled listing with nothing new in the window: no items, but the listed id was read.
  perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, v_run || '-s', '["a1"]'::jsonb);
  if pg_temp.streak(v_tag) <> 0 then
    raise exception 'FAIL 3 a batch with a listed id left the streak at %', pg_temp.streak(v_tag);
  end if;
  for i in 1..2 loop
    perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, v_run || '-f' || i);
  end loop;
  if pg_temp.streak(v_tag) <> 2 then raise exception 'FAIL 3 two empty batches give %, not 2', pg_temp.streak(v_tag); end if;
  -- A sampled listing is never complete: its items must reset the streak all the same.
  perform public.collector_ingest_events(pg_temp.src(v_tag), pg_temp.items(v_tag), false, true, v_run || '-i');
  if pg_temp.streak(v_tag) <> 0 then
    raise exception 'FAIL 3 an incomplete batch with items left the streak at %', pg_temp.streak(v_tag);
  end if;
  -- A seen list that is not an array is nothing listed, not an error here.
  perform public.collector_ingest_events(pg_temp.src(v_tag), '[]'::jsonb, false, true, v_run || '-n', null);
  if pg_temp.streak(v_tag) <> 1 then raise exception 'FAIL 3 an empty batch without a seen list gives %, not 1', pg_temp.streak(v_tag); end if;
  perform public.collector_ingest_events(pg_temp.src(v_tag), pg_temp.items(v_tag), true, true, v_run || '-c');
  if pg_temp.streak(v_tag) <> 0 then raise exception 'FAIL 3 a complete batch did not reset the streak'; end if;

  -- (b) With the collector's gap flag. A failed read that brought nothing adds one each run.
  for i in 1..2 loop
    perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => '[]'::jsonb, p_complete => false,
                                           p_enable => true, p_run_id => v_run || '-g' || i, p_gap => true);
  end loop;
  if pg_temp.streak(v_tag) <> 2 then raise exception 'FAIL 3 two failed reads give %, not 2', pg_temp.streak(v_tag); end if;
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => '[]'::jsonb, p_complete => false,
                                         p_enable => true, p_run_id => v_run || '-g2', p_gap => true);
  if pg_temp.streak(v_tag) <> 2 then
    raise exception 'FAIL 3 a retry of a failed read made the streak %', pg_temp.streak(v_tag);
  end if;
  -- The read went through and the listing has nothing coming up: a healthy source. This is the
  -- case the old rule and the rule without the flag both count as a failure.
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => '[]'::jsonb, p_complete => false,
                                         p_enable => true, p_run_id => v_run || '-h0', p_gap => false);
  if pg_temp.streak(v_tag) <> 0 then
    raise exception 'FAIL 3 a read that went through and found nothing left the streak at %', pg_temp.streak(v_tag);
  end if;
  for i in 1..8 loop
    perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => '[]'::jsonb, p_complete => false,
                                           p_enable => true, p_run_id => v_run || '-h' || i, p_gap => false);
  end loop;
  if pg_temp.streak(v_tag) <> 0 then
    raise exception 'FAIL 3 eight empty nights of a readable listing gave a streak of %', pg_temp.streak(v_tag);
  end if;
  -- A read with a gap that still brought items read something: reset.
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => '[]'::jsonb, p_complete => false,
                                         p_enable => true, p_run_id => v_run || '-g3', p_gap => true);
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => pg_temp.items(v_tag), p_complete => false,
                                         p_enable => true, p_run_id => v_run || '-g4', p_gap => true);
  if pg_temp.streak(v_tag) <> 0 then
    raise exception 'FAIL 3 a read with a gap that brought items left the streak at %', pg_temp.streak(v_tag);
  end if;

  -- (c) A post of over 200 items comes as chunks <run>-p1, <run>-p2, ... and the last under
  -- <run>. An item error in the first chunk counts once and is still on the row at the end.
  v_res := public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => pg_temp.bad_items(v_tag), p_complete => false,
                                          p_enable => true, p_run_id => v_run || '-R-p1', p_gap => false);
  if v_res ->> 'first_error' is null then
    raise exception 'FAIL 3 an item whose start is not a time gave no item error (the checks below need one)';
  end if;
  if pg_temp.streak(v_tag) <> 1 or pg_temp.last_error(v_tag) is null then
    raise exception 'FAIL 3 an item error gave streak % and last_error %', pg_temp.streak(v_tag), pg_temp.last_error(v_tag) is not null;
  end if;
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => pg_temp.items(v_tag), p_complete => false,
                                         p_enable => true, p_run_id => v_run || '-R-p2', p_gap => false);
  if pg_temp.streak(v_tag) <> 1 or pg_temp.last_error(v_tag) is null then
    raise exception 'FAIL 3 a clean second chunk erased the first chunk''s item error (streak %, error kept %)',
      pg_temp.streak(v_tag), pg_temp.last_error(v_tag) is not null;
  end if;
  -- A second item error later in the same run is the same bad night, not a second one.
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => pg_temp.bad_items(v_tag), p_complete => false,
                                         p_enable => true, p_run_id => v_run || '-R-p3', p_gap => false);
  if pg_temp.streak(v_tag) <> 1 then
    raise exception 'FAIL 3 two item errors in one run gave a streak of %', pg_temp.streak(v_tag);
  end if;
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => pg_temp.items(v_tag), p_complete => true,
                                         p_enable => true, p_run_id => v_run || '-R', p_gap => false);
  if pg_temp.streak(v_tag) <> 1 or pg_temp.last_error(v_tag) is null then
    raise exception 'FAIL 3 the last chunk erased the run''s item error (streak %, error kept %)',
      pg_temp.streak(v_tag), pg_temp.last_error(v_tag) is not null;
  end if;
  -- The last chunk again (its answer was lost).
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => pg_temp.items(v_tag), p_complete => true,
                                         p_enable => true, p_run_id => v_run || '-R', p_gap => false);
  if pg_temp.streak(v_tag) <> 1 or pg_temp.last_error(v_tag) is null then
    raise exception 'FAIL 3 a retry of the last chunk erased the run''s item error';
  end if;
  -- The health panel calls it an item error.
  if not exists (select 1 from jsonb_array_elements(public.collector_health_snapshot() -> 'failing') x
                  where x.value ->> 'slug' = 'aptest-' || v_tag || '-alerts' and x.value ->> 'error' = 'item_error') then
    raise exception 'FAIL 3 the source with an item error is not on the panel''s failing list';
  end if;
  -- The next run is clean: the error and the streak are gone.
  perform public.collector_ingest_events(p_source => pg_temp.src(v_tag), p_items => pg_temp.items(v_tag), p_complete => true,
                                         p_enable => true, p_run_id => v_run || '-S', p_gap => false);
  if pg_temp.streak(v_tag) <> 0 or pg_temp.last_error(v_tag) is not null then
    raise exception 'FAIL 3 a clean next run left streak % and the error %', pg_temp.streak(v_tag), pg_temp.last_error(v_tag) is not null;
  end if;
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
  v_day  text := to_char(now() at time zone 'UTC', 'YYYY-MM-DD');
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
  -- One event that could not be saved is an alert at once, whatever the streak.
  delete from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'sources_failing';
  update public.feed_sources set collector_fail_streak = 1, last_error = 'b1: test' where slug = v_slug;
  perform public.collector_health_alerts();
  if not exists (select 1 from public.notifications
                  where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'sources_failing'
                    and payload ->> 'names' = v_name) then
    raise exception 'FAIL 4 an item error sent no sources_failing alert';
  end if;
  update public.feed_sources set collector_fail_streak = 0, last_error = null where slug = v_slug;

  -- A notice the old rule wrote earlier today (its key is the day alone, it names nothing)
  -- must not stop the new one.
  perform public.enqueue_notification(um, 'collector_alert', 'collector_alert:jobs_overdue:' || v_day || ':' || um::text,
                                      null, null, null, null, jsonb_build_object('alert', 'jobs_overdue', 'count', 1));
  -- The ingest job is overdue and the source went unread: jobs_overdue says so, sources_stale
  -- stays quiet.
  update public.collector_job_runs set finished_at = now() - interval '37 hours' where job = 'ingest';
  update public.feed_sources set collector_seen_at = now() - interval '50 hours' where slug = v_slug;
  perform public.collector_health_alerts();
  select * into n from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue' and payload ? 'names';
  if n.id is null or n.payload ->> 'names' is distinct from 'ingest' or (n.payload ->> 'count')::integer is distinct from 1 then
    raise exception 'FAIL 4 jobs_overdue does not name the ingest job';
  end if;
  if n.dedupe_key !~ ('^collector_alert:jobs_overdue:' || v_day || ':[0-9a-f]{8}:' || um::text || '$') then
    raise exception 'FAIL 4 the jobs_overdue key is not the day and the set of jobs';
  end if;
  if exists (select 1 from public.notifications
              where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'sources_stale') then
    raise exception 'FAIL 4 sources_stale was sent while the ingest job was overdue';
  end if;
  -- The same hour again: nothing new.
  perform public.collector_health_alerts();
  -- A second job falls behind later the same day: told, with both names.
  update public.collector_job_runs set finished_at = now() - interval '25 hours' where job = 'verify';
  perform public.collector_health_alerts();
  select count(*) into v_cnt from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue' and payload ? 'names';
  if v_cnt <> 2 or not exists (select 1 from public.notifications
                                where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue'
                                  and payload ->> 'names' = 'ingest, verify' and (payload ->> 'count')::integer = 2) then
    raise exception 'FAIL 4 a second overdue job the same day was not told (% named notices)', v_cnt;
  end if;
  -- The ingest job catches up and only the other one is still late. That list was never told
  -- on its own, but a shorter list is no news.
  update public.collector_job_runs set finished_at = now() where job = 'ingest';
  perform public.collector_health_alerts();
  select count(*) into v_cnt from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue' and payload ? 'names';
  if v_cnt <> 2 then raise exception 'FAIL 4 a job catching up was announced (% named notices)', v_cnt; end if;
  -- A third job falls behind: told.
  update public.collector_job_runs set finished_at = now() - interval '37 hours' where job = 'places_files';
  perform public.collector_health_alerts();
  select count(*) into v_cnt from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue' and payload ? 'names';
  if v_cnt <> 3 or not exists (select 1 from public.notifications
                                where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue'
                                  and payload ->> 'names' = 'places_files, verify') then
    raise exception 'FAIL 4 a third overdue job the same day was not told (% named notices)', v_cnt;
  end if;
  -- All three late at once. No single notice of today names all three, but together they do.
  update public.collector_job_runs set finished_at = now() - interval '37 hours' where job = 'ingest';
  perform public.collector_health_alerts();
  select count(*) into v_cnt from public.notifications
   where user_id = um and kind = 'collector_alert' and payload ->> 'alert' = 'jobs_overdue' and payload ? 'names';
  if v_cnt <> 3 then
    raise exception 'FAIL 4 jobs that today''s notices already named were announced again (% named notices)', v_cnt;
  end if;

  -- The ingest job ran and the source was still skipped: now it is the source's own problem
  -- (the notice came with the run above in which only other jobs were late).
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
  v_yday   text := to_char((now() at time zone 'UTC')::date - 1, 'YYYY-MM-DD');
  v_total  integer;
  v_failed integer;
  v_add    integer;
  v_most   integer;
  v_most_y integer;
  v_jobs   integer;
  v_sig    text;
  v_cnt    integer;
  v_added  integer;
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
  -- The day in the key. An outage of 12 failed calls before midnight and one stray failure
  -- after it (1 of today's 5 calls): still yesterday's notice, not a second one.
  if private.ops_http_alert_day(22, 13, 5, 1, date '2026-12-24') is distinct from '2026-12-23' then
    raise exception 'FAIL 5 one stray failure after midnight moved the key to the new day';
  end if;
  -- Today's calls are an alert on their own (an outage that goes on, or a new one): today.
  if private.ops_http_alert_day(30, 14, 12, 10, date '2026-12-24') is distinct from '2026-12-24'
     or private.ops_http_alert_day(6, 3, 6, 3, date '2026-12-24') is distinct from '2026-12-24' then
    raise exception 'FAIL 5 failures of today alone are not keyed by today';
  end if;
  if private.ops_http_alert_day(22, 2, 5, 2, date '2026-12-24') is not null
     or private.ops_http_alert_day(0, 0, 0, 0, date '2026-12-24') is not null then
    raise exception 'FAIL 5 a window that is no alert has a key day';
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

  -- Failed runs today of a job no schedule knows (shown as "job <id>"), more of them than any
  -- real job has today, and the same for another such job yesterday at 22:00 UTC.
  select coalesce(max(x.c), 0) into v_most
    from (select count(*) as c from cron.job_run_details d
           where d.status = 'failed' and coalesce(d.start_time, d.end_time) >= date_trunc('day', now(), 'UTC')
           group by coalesce(d.command, 'job ' || d.jobid)) x;
  insert into cron.job_run_details (jobid, runid, database, username, command, status, return_message, start_time, end_time)
  select -4242421, -1000000 - g, current_database(), current_user, 'select 4242421', 'failed', 'alert rules test', now(), now()
    from generate_series(1, v_most + 1) g;
  select coalesce(max(x.c), 0) into v_most_y
    from (select count(*) as c from cron.job_run_details d
           where d.status = 'failed'
             and coalesce(d.start_time, d.end_time) >= date_trunc('day', now(), 'UTC') - interval '1 day'
             and coalesce(d.start_time, d.end_time) < date_trunc('day', now(), 'UTC')
           group by coalesce(d.command, 'job ' || d.jobid)) x;
  insert into cron.job_run_details (jobid, runid, database, username, command, status, return_message, start_time, end_time)
  select -4242423, -2000000 - g, current_database(), current_user, 'select 4242423', 'failed', 'alert rules test',
         date_trunc('day', now(), 'UTC') - interval '2 hours', date_trunc('day', now(), 'UTC') - interval '2 hours'
    from generate_series(1, v_most_y + 1) g;
  -- What today's notice must hold: the jobs that failed today (a job is its command) and the
  -- hash of their commands.
  select count(*)::integer, md5(string_agg(x.cmd, chr(10) order by x.cmd)) into v_jobs, v_sig
    from (select distinct coalesce(d.command, 'job ' || d.jobid) as cmd
            from cron.job_run_details d
           where d.status = 'failed' and coalesce(d.start_time, d.end_time) >= date_trunc('day', now(), 'UTC')) x;

  v_added := public.ops_health_alerts();
  if v_added < 3 then
    raise exception 'FAIL 5 ops_health_alerts added % notices, not the three expected or more', v_added;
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
    raise exception 'FAIL 5 the http_errors key is not today''s day for failures of today';
  end if;

  select * into n from public.notifications
   where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'cron_failures' and payload ->> 'day' = v_today;
  if n.id is null then raise exception 'FAIL 5 failed scheduled runs of today sent no cron_failures alert'; end if;
  if (n.payload ->> 'jobs')::integer is distinct from v_jobs
     or (n.payload ->> 'count')::integer < v_most + 1
     or n.payload ->> 'names' is null or n.payload ->> 'names' not like 'job -4242421%' or n.payload ? 'key' then
    raise exception 'FAIL 5 the cron_failures notice does not say how many jobs and name the one that failed most';
  end if;
  if n.dedupe_key is distinct from 'ops_alert:cron_failures:' || v_today || ':' || left(v_sig, 8) || ':' || um::text then
    raise exception 'FAIL 5 the cron_failures key is not the day and the set of failed jobs';
  end if;
  -- Yesterday's failed run has its own notice, keyed by its own day.
  select * into n from public.notifications
   where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'cron_failures' and payload ->> 'day' = v_yday;
  if n.id is null or n.payload ->> 'names' not like 'job -4242423%'
     or n.dedupe_key !~ ('^ops_alert:cron_failures:' || v_yday || ':[0-9a-f]{8}:' || um::text || '$') then
    raise exception 'FAIL 5 yesterday''s failed run has no notice of its own day';
  end if;

  if public.ops_health_alerts() <> 0 then
    raise exception 'FAIL 5 a second run the same hour added notices';
  end if;
  -- The failed job is scheduled again and fails under its new id (same command): the same job,
  -- so nothing new. A failed run that never started has an end time only and counts all the same.
  insert into cron.job_run_details (jobid, runid, database, username, command, status, return_message, start_time, end_time)
  values (-4242429, -3000000, current_database(), current_user, 'select 4242421', 'failed', 'alert rules test', null, now());
  if public.ops_health_alerts() <> 0 then
    raise exception 'FAIL 5 a job scheduled again under a new id was announced as a new failure';
  end if;
  -- A second job fails later today: told (the set grew), once.
  insert into cron.job_run_details (jobid, runid, database, username, command, status, return_message, start_time, end_time)
  values (-4242422, -3000001, current_database(), current_user, 'select 4242422', 'failed', 'alert rules test', now(), now());
  perform public.ops_health_alerts();
  select count(*) into v_cnt from public.notifications
   where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'cron_failures' and payload ->> 'day' = v_today;
  if v_cnt <> 2 or not exists (select 1 from public.notifications
                                where user_id = um and kind = 'ops_alert' and payload ->> 'alert' = 'cron_failures'
                                  and payload ->> 'day' = v_today and (payload ->> 'jobs')::integer = v_jobs + 1) then
    raise exception 'FAIL 5 a second job failing the same day was not told (% notices for today)', v_cnt;
  end if;
  if public.ops_health_alerts() <> 0 then
    raise exception 'FAIL 5 a run after the second job''s notice added more';
  end if;
  insert into ar_lines (line) values ('5 outbound calls and scheduled jobs: ok');
end $$;

select line as alert_rules from (
  select 0 as n, 'alert_rules: all assertions passed' as line
  union all
  select n, line from ar_lines) x
order by n;

rollback;
