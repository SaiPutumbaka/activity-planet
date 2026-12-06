-- ============================================================================
-- Migration 81: address and city search hardening (pre-launch review, Dec 6).
--
--   1. geo_search_take (migration 80 body): the first search of a UTC day that
--      the project's daily Geoapify share refuses queues one ops_alert
--      {alert: geo_search_cap, cap} per moderator (deduplicated per day), so a
--      spent budget is seen the same day instead of search quietly falling
--      back for everyone. An alert that fails never fails a search.
--   2. geo_search_store (migration 80 body): the cache is also capped by rows
--      (meta.geo_search_cache_max_rows, default 5000; the oldest go first), so
--      it cannot grow with every distinct search for 30 days on a 500 MB
--      database.
--   3. The cache is emptied once. From this release the geo-search function
--      caches city answers only: a shared cache of typed addresses would let
--      one member test what another member near a point typed.
--   4. Production's share of the one Geoapify account: 1,100 searches a day
--      (was 1,500, set by migration 80 and never used), so both projects at
--      their full budgets stay inside the free 3,000 credits a day
--      (production 1,100 + 500 places fill + 300 geocoding; staging 300 + 500
--      + 300).
--   5. meta.schema_version 2.77.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. geo_search_take (migration 80 body)
-- ---------------------------------------------------------------------------
create or replace function public.geo_search_take(p_user_id uuid, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_day     date := (now() at time zone 'UTC')::date;
  v_ucap    integer := private.email_meta_int('geo_search_user_daily_cap', 100);
  v_gcap    integer := private.email_meta_int('geo_search_daily_cap', 1500);
  v_used    integer;
  v_results jsonb;
begin
  if (select auth.uid()) is not null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_key is null or p_key !~ '^[0-9a-f]{64}$' then
    raise exception 'key_invalid' using errcode = '22023';
  end if;
  if not exists (select 1 from public.profiles p
                  where p.id = p_user_id and p.status = 'active' and p.deleted_at is null) then
    return jsonb_build_object('allowed', false, 'limit', 'user_not_found');
  end if;

  -- Old counters go (yesterday's stays for the day boundary).
  delete from public.geo_search_usage where day < v_day - 1;

  insert into public.geo_search_usage as u (user_id, day, used) values (p_user_id, v_day, 1)
  on conflict (user_id, day) do update set used = u.used + 1 where u.used < v_ucap
  returning u.used into v_used;
  if v_used is null then
    return jsonb_build_object('allowed', false, 'limit', 'user');
  end if;

  select c.results into v_results from public.geo_search_cache c
   where c.key = p_key and c.created_at > now() - interval '30 days';
  if v_results is not null then
    return jsonb_build_object('allowed', true, 'cached', v_results);
  end if;

  insert into public.collector_budget (day, source, used) values (v_day, 'geoapify_autocomplete', 0)
  on conflict (day, source) do nothing;
  update public.collector_budget set used = used + 1
   where day = v_day and source = 'geoapify_autocomplete' and used < v_gcap
  returning used into v_used;
  if not found then
    -- The member's search did not reach Geoapify; it does not count against them.
    update public.geo_search_usage set used = greatest(0, used - 1) where user_id = p_user_id and day = v_day;
    -- Migration 81: the day's share is spent. One notice per moderator per day (the dedupe key
    -- holds the day); a failed alert never fails the search.
    begin
      perform private.notify_moderators('ops_alert', 'ops_alert:geo_search_cap:' || v_day::text,
        jsonb_build_object('alert', 'geo_search_cap', 'count', greatest(1, v_gcap)));
    exception when others then
      raise warning 'geo_search_take: alert failed %', sqlstate;
    end;
    return jsonb_build_object('allowed', false, 'limit', 'global');
  end if;
  return jsonb_build_object('allowed', true);
end $$;
comment on function public.geo_search_take(uuid, text) is
  'Migration 80, service role (geo-search Edge Function): counts one search for an active member (meta.geo_search_user_daily_cap a UTC day, default 100). A cached answer (30 days) comes back as {allowed: true, cached}; otherwise one credit of collector_budget geoapify_autocomplete (meta.geo_search_daily_cap, default 1500) is taken: {allowed: true}. Over a cap: {allowed: false, limit: user | global | user_not_found}. Migration 81: the first global refusal of a UTC day queues one ops_alert {alert: geo_search_cap, count: the cap} per moderator.';

-- ---------------------------------------------------------------------------
-- 2. geo_search_store (migration 80 body)
-- ---------------------------------------------------------------------------
create or replace function public.geo_search_store(p_key text, p_results jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare
  -- Migration 81: the most rows the cache keeps.
  v_max integer := greatest(1, private.email_meta_int('geo_search_cache_max_rows', 5000));
begin
  if (select auth.uid()) is not null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p_key is null or p_key !~ '^[0-9a-f]{64}$' then
    raise exception 'key_invalid' using errcode = '22023';
  end if;
  if p_results is null or jsonb_typeof(p_results) <> 'array' or jsonb_array_length(p_results) > 10
     or octet_length(p_results::text) > 16384 then
    raise exception 'results_invalid' using errcode = '22023';
  end if;
  insert into public.geo_search_cache (key, results, created_at) values (p_key, p_results, now())
  on conflict (key) do update set results = excluded.results, created_at = excluded.created_at;
  delete from public.geo_search_cache
   where key in (select c.key from public.geo_search_cache c
                  where c.created_at < now() - interval '30 days' order by c.created_at limit 200);
  -- Migration 81: never more than v_max rows; the oldest beyond that go, up to 200 a call.
  delete from public.geo_search_cache
   where key in (select c.key from public.geo_search_cache c
                  order by c.created_at desc, c.key offset v_max limit 200);
end $$;
comment on function public.geo_search_store(text, jsonb) is
  'Migration 80, service role (geo-search Edge Function): caches one answer (an array of at most 10 results, 16 KB) by its request hash and drops up to 200 entries older than 30 days. Migration 81: also keeps at most meta.geo_search_cache_max_rows rows (default 5000), dropping the oldest, up to 200 a call.';

-- ---------------------------------------------------------------------------
-- 3. Empty the cache once: address answers are no longer cached
-- ---------------------------------------------------------------------------
delete from public.geo_search_cache;

-- ---------------------------------------------------------------------------
-- 4. Production's daily share (only where migration 80's value is still there)
-- ---------------------------------------------------------------------------
do $$
begin
  if public.project_url() like '%gtesfiqxqontescqpllo%' then
    update public.meta set value = '1100', updated_at = now()
     where key = 'geo_search_daily_cap' and value = '1500';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Privileges (explicit) and version stamp (last)
-- ---------------------------------------------------------------------------
revoke all on function public.geo_search_take(uuid, text) from public, anon, authenticated;
grant execute on function public.geo_search_take(uuid, text) to service_role;
revoke all on function public.geo_search_store(text, jsonb) from public, anon, authenticated;
grant execute on function public.geo_search_store(text, jsonb) to service_role;

insert into public.meta (key, value) values ('schema_version', '2.77')
  on conflict (key) do update set value = excluded.value, updated_at = now();
