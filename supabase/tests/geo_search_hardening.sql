-- ============================================================================
-- Staging check for migration 20270113000100_geo_search_hardening.sql
-- (migration 81). One transaction, asserts in DO blocks that raise on failure,
-- rolled back at the end. Prints pass/fail only, never ids or rows (the repo
-- and its Action logs are public). Run as the staging_file of a staging_only
-- migrate.yml run.
--   1 Static: schema_version 2.77 or later; the rebuilt functions keep their
--     grants (service role only).
--   2 The project's daily share: a refused search queues one geo_search_cap
--     notice per moderator per day, none for members, and does not count
--     against the member who searched.
--   3 The cache never holds more than meta.geo_search_cache_max_rows rows.
-- ============================================================================
begin;

create function pg_temp.member(p_tag text) returns uuid language plpgsql as $$
declare
  v_id uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  values (v_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
          'gsh-' || p_tag || '-' || substr(md5(random()::text), 1, 8) || '@example.com', now(), now(), now());
  update public.profile_private set birth_date = date '1990-02-02' where user_id = v_id;
  update public.profiles
     set onboarding_completed_at = now(), guidelines_accepted_at = now(), first_name = 'Tester',
         created_at = now() - interval '5 days'
   where id = v_id;
  perform set_config('test.' || p_tag, v_id::text, true);
  return v_id;
end $$;

-- ---------------------------------------------------------------------------
-- 1. Static
-- ---------------------------------------------------------------------------
do $$
declare
  f text;
begin
  if (select string_to_array(value, '.')::int[] from public.meta where key = 'schema_version') < array[2, 77] then
    raise exception 'FAIL 1 schema_version is older than 2.77';
  end if;
  foreach f in array array['public.geo_search_take(uuid,text)', 'public.geo_search_store(text,jsonb)'] loop
    if has_function_privilege('anon', f, 'execute') or has_function_privilege('authenticated', f, 'execute')
       or not has_function_privilege('service_role', f, 'execute') then
      raise exception 'FAIL 1 grants on %', f;
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- 2. The daily share: one alert a day for moderators
-- ---------------------------------------------------------------------------
do $$
declare
  v_day  date := (now() at time zone 'UTC')::date;
  v_k1   text := encode(extensions.digest('gsh-test-1-' || random()::text, 'sha256'), 'hex');
  v_k2   text := encode(extensions.digest('gsh-test-2-' || random()::text, 'sha256'), 'hex');
  v_used integer;
  v_r    jsonb;
  v_n    integer;
begin
  perform pg_temp.member('m'); perform pg_temp.member('a'); perform pg_temp.member('b');
  insert into public.user_roles (user_id, role) values (current_setting('test.m')::uuid, 'moderator');
  insert into public.meta (key, value) values ('geo_search_user_daily_cap', '100')
    on conflict (key) do update set value = '100';
  -- The share is exactly what is used so far today, so the next uncached search is refused.
  select coalesce((select b.used from public.collector_budget b
                    where b.day = v_day and b.source = 'geoapify_autocomplete'), 0) into v_used;
  insert into public.meta (key, value) values ('geo_search_daily_cap', v_used::text)
    on conflict (key) do update set value = excluded.value;

  v_r := public.geo_search_take(current_setting('test.a')::uuid, v_k1);
  if v_r ->> 'allowed' <> 'false' or v_r ->> 'limit' <> 'global' then
    raise exception 'FAIL 2 the daily share did not hold';
  end if;
  select count(*) into v_n from public.notifications n
   where n.user_id = current_setting('test.m')::uuid and n.kind = 'ops_alert'
     and n.payload ->> 'alert' = 'geo_search_cap';
  if v_n <> 1 then raise exception 'FAIL 2 the moderator has % geo_search_cap notices, not 1', v_n; end if;

  -- A second refusal the same day adds nothing.
  v_r := public.geo_search_take(current_setting('test.b')::uuid, v_k2);
  if v_r ->> 'limit' <> 'global' then raise exception 'FAIL 2 second refusal'; end if;
  select count(*) into v_n from public.notifications n
   where n.user_id = current_setting('test.m')::uuid and n.kind = 'ops_alert'
     and n.payload ->> 'alert' = 'geo_search_cap';
  if v_n <> 1 then raise exception 'FAIL 2 a second notice the same day (%)', v_n; end if;

  if exists (select 1 from public.notifications n
              where n.user_id in (current_setting('test.a')::uuid, current_setting('test.b')::uuid)
                and n.kind = 'ops_alert') then
    raise exception 'FAIL 2 a member got an ops alert';
  end if;
  if coalesce((select u.used from public.geo_search_usage u
                where u.user_id = current_setting('test.a')::uuid and u.day = v_day), 0) <> 0 then
    raise exception 'FAIL 2 a refused search counted against the member';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 3. The cache row cap
-- ---------------------------------------------------------------------------
do $$
declare
  v_n integer;
  i   integer;
begin
  insert into public.meta (key, value) values ('geo_search_cache_max_rows', '3')
    on conflict (key) do update set value = '3';
  for i in 1..6 loop
    perform public.geo_search_store(
      encode(extensions.digest('gsh-cap-' || i::text || '-' || random()::text, 'sha256'), 'hex'),
      '[{"place_id":"x","lat":1,"lon":2}]'::jsonb);
  end loop;
  select count(*) into v_n from public.geo_search_cache;
  if v_n > 3 then raise exception 'FAIL 3 the cache holds % rows over a cap of 3', v_n; end if;
  if v_n < 1 then raise exception 'FAIL 3 the cache is empty after a store'; end if;
end $$;

select 'geo_search_hardening: PASS' as result;
rollback;
