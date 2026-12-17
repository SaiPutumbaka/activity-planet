-- ============================================================================
-- Migration 82: any city, day one (D-046, Sai's direction Dec 17: grow by word
--   of mouth from friends in many places, so a member anywhere should get
--   value the day they join). Checks: supabase/tests/any_city_day_one.sql.
--
--   What this file does
--     1. Quick fill near the home, not just somewhere in the tile (the London
--        bug). The places-fill function asked Geoapify for a whole 0.5-degree
--        tile (about 56 x 35 km) with no ordering, at most 8 pages, so a home
--        on a tile edge got places from the far side of the tile: London's
--        home (51.5 N) sits on the bottom edge of tile 204119 (51.5 to 52.0),
--        and all 11 rows came from 51.75 to 52.0. And the tile across the edge,
--        where most of the home's surroundings are, has demand 0, so it was
--        never quick-filled at all.
--        - places_fill_focus(tile): the point a fill is ordered around: the
--          nearest collector region point (rounded to 0.1 degree, no user id,
--          migration 25) within 25 km of the tile, else null (the job then
--          uses the tile centre). places-fill sends it to Geoapify as
--          bias=proximity, which orders results nearest first.
--        - places_fill_near_member(tile): a demand-0 tile within 10 km of a
--          member-made collector region point (first_user_at set) can be
--          filled too (the home's edge neighbours), at most 4 requests (20
--          credits) instead of 8, after every demand-1 tile.
--        - places_fill_plan (migration 43 body): claims tiles by that rule and
--          returns each with focus [lng, lat] (or null) and max_requests.
--          Up to 5 tiles a call as before; the function asks for 3.
--        - places_fill_dispatch and the insert/update ping (migration 43
--          bodies): the same eligibility, so a neighbour waits at most one
--          15-minute tick.
--     2. First-night shows for a new member's city. A new collector region was
--        collected only by the nightly collector-ingest run (scheduled 05:41
--        UTC, delayed by GitHub by 6 to 20 hours in December).
--        - collector_regions_new(p_limit): member-made regions created in the
--          last 14 days that were never collected, oldest first (the same
--          shape as collector_regions_due). The collector function serves it
--          as GET /collector/regions/new; collector-ingest.yml's region "new"
--          (an hourly schedule, and a dispatch) collects only those, with the
--          same daily Ticketmaster and SeatGeek budgets.
--        - collector_first_night_dispatch(): on production only, and only when
--          the vault holds github_actions_token (Sai's setting, a fine-grained
--          token for this repository with Actions read and write), asks GitHub
--          to run collector-ingest.yml on main with region new, through
--          pg_net, at most once every 5 minutes. Without the token it does
--          nothing and the hourly schedule is the fallback.
--        - Trigger collector_regions_first_night: after a member-made region
--          is inserted, once per transaction; a failure only raises a
--          warning, so a home save never fails because of it.
--     3. hub_spots_near(p_lat, p_lng, p_radius_km): for the home screen when
--        there are no plans near the person: for each of the caller's hubs
--        (active, specific or generic, never a sensitive category), how many
--        public places within the radius (default 15 km, at most 100 counted)
--        and the nearest one's distance. Security invoker: places RLS applies.
--        Without a point it uses the caller's own saved home (home point, else
--        home area centre). Stores nothing.
--     * meta.schema_version 2.78.
--
--   Privacy: the focus point sent to Geoapify is a collector region point
--   (0.1 degree, about 11 km, no user id), no finer than the tile rect it
--   already received. collector_regions_new returns what
--   collector_regions_due returns. hub_spots_near reads only the caller's own
--   memberships and home and returns counts. No new table or user-referencing
--   column, so request_account_deletion is unchanged.
--
--   Idempotent: safe to re-run.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Quick fill near the home
-- ---------------------------------------------------------------------------
create or replace function public.places_fill_focus(p_tile_id integer)
returns extensions.geography
language sql stable security definer set search_path = '' as $$
  select r.point
    from public.collector_regions r
   where extensions.ST_DWithin(r.point, public.place_tile_bbox(p_tile_id)::extensions.geography, 25000)
   order by extensions.ST_Distance(r.point, public.place_tile_bbox(p_tile_id)::extensions.geography),
            (r.first_user_at is null), r.id
   limit 1;
$$;
comment on function public.places_fill_focus(integer) is
  'Migration 82 (D-046): the point a Geoapify quick fill of a tile is ordered around (bias=proximity): the nearest collector region point (0.1 degree, no user id) within 25 km of the tile, member-made regions first on a tie; null when there is none (the job uses the tile centre). Not client-callable.';

create or replace function public.places_fill_near_member(p_tile_id integer)
returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.collector_regions r
     where r.first_user_at is not null
       and extensions.ST_DWithin(r.point, public.place_tile_bbox(p_tile_id)::extensions.geography, 10000));
$$;
comment on function public.places_fill_near_member(integer) is
  'Migration 82 (D-046): true when a member-made collector region point lies within 10 km of the tile, so a demand-0 edge neighbour of a new home is quick-filled too. Not client-callable.';

create or replace function public.places_fill_fillable(p_tile public.place_tiles)
returns boolean
language sql stable security definer set search_path = '' as $$
  select p_tile.status in ('wanted', 'filling')
     and p_tile.osm_run_at is null and p_tile.geoapify_run_at is null
     and (p_tile.geoapify_claimed_at is null or p_tile.geoapify_claimed_at < now() - interval '15 minutes')
     and (p_tile.demand >= 1
          or (p_tile.status = 'wanted' and public.places_fill_near_member(p_tile.id)));
$$;
comment on function public.places_fill_fillable(public.place_tiles) is
  'Migration 82 (D-046): a tile places-fill may claim: wanted or filling, no OSM or Geoapify run, no live claim, and demand >= 1 or (wanted and within 10 km of a member-made collector region). Not client-callable.';

create or replace function public.places_fill_plan(p_limit integer default 2)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  c_cap   constant integer := 500;
  v_day   date := (now() at time zone 'utc')::date;
  v_used  integer;
  v_tiles jsonb;
begin
  select b.used into v_used from public.collector_budget b
   where b.day = v_day and b.source = 'geoapify_places';
  v_used := coalesce(v_used, 0);

  if v_used + 5 > c_cap then
    v_tiles := '[]'::jsonb;
  else
    with picked as (
      select t.id from public.place_tiles t
       where public.places_fill_fillable(t)
       order by t.demand desc, t.created_at, t.id
       limit least(5, greatest(1, coalesce(p_limit, 2)))
       for update skip locked
    ), claimed as (
      update public.place_tiles t set geoapify_claimed_at = now()
        from picked where t.id = picked.id
      returning t.id, t.demand, t.created_at
    ), focused as (
      select c.*, public.places_fill_focus(c.id) as focus from claimed c
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', f.id,
             'bbox', jsonb_build_array((f.id % 720) * 0.5 - 180, (f.id / 720) * 0.5 - 90,
                                       (f.id % 720) * 0.5 - 179.5, (f.id / 720) * 0.5 - 89.5),
             -- Migration 82: the point results are ordered around, and the request cap.
             'focus', case when f.focus is null then null else jsonb_build_array(
                        round(extensions.ST_X(f.focus::extensions.geometry)::numeric, 4),
                        round(extensions.ST_Y(f.focus::extensions.geometry)::numeric, 4)) end,
             'max_requests', case when f.demand >= 1 then 8 else 4 end)
             order by f.demand desc, f.created_at, f.id), '[]'::jsonb)
      into v_tiles from focused f;
  end if;

  return jsonb_build_object(
    'tiles', v_tiles,
    'budget', jsonb_build_object('day', v_day, 'cap', c_cap, 'used', v_used, 'left', greatest(0, c_cap - v_used)),
    'categories', case when jsonb_array_length(v_tiles) = 0 then '[]'::jsonb else
      (select coalesce(jsonb_agg(jsonb_build_array(x.cat, x.n) order by x.n desc, x.cat), '[]'::jsonb)
         from (select c.cat, count(*)::integer as n
                 from public.hubs h cross join lateral unnest(h.geoapify_categories) as c(cat)
                where h.is_active and h.place_mode = 'specific'
                group by c.cat) as x) end,
    'kinds', case when jsonb_array_length(v_tiles) = 0 then '[]'::jsonb else
      (select coalesce(jsonb_agg(k.slug order by k.sort, k.slug), '[]'::jsonb) from public.place_kinds k) end,
    'rules', case when jsonb_array_length(v_tiles) = 0 then '[]'::jsonb else
      (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'key', r.osm_key, 'value', r.osm_value,
                                                    'extra', r.extra, 'osm_type', r.osm_type, 'kind', r.kind)
                                 order by r.id), '[]'::jsonb)
         from public.place_rules r) end);
end $$;

comment on function public.places_fill_plan(integer) is
  'D-042 slice 9, service_role only (places-fill Edge Function): claims up to p_limit (1 to 5) fillable tiles (places_fill_fillable: demand >= 1, or a wanted edge neighbour within 10 km of a member-made region, migration 82), highest demand first, and returns {tiles [{id, bbox [w,s,e,n], focus [lng,lat] or null, max_requests 8 or 4}], budget {day, cap 500, used, left}, categories [[geoapify category, hub count]] of active specific hubs, kinds (display order), rules [{id, key, value, extra, osm_type, kind}]}. No tile when fewer than 5 credits are left today. No user data.';

revoke all on function public.places_fill_plan(integer) from public, anon, authenticated;
grant execute on function public.places_fill_plan(integer) to service_role;

create or replace function public.places_fill_dispatch(p_reason text default 'cron', p_force boolean default false)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_base   text := public.project_url();
  v_secret text;
  v_used   integer;
begin
  if v_base is null then
    raise notice 'places-fill: project_url not set; nothing sent';
    return null;
  end if;
  if to_regclass('vault.decrypted_secrets') is not null then
    select ds.decrypted_secret into v_secret
      from vault.decrypted_secrets ds where ds.name = 'collector_secret' limit 1;
  end if;
  if v_secret is null then
    raise notice 'places-fill: collector secret not configured; nothing sent';
    return null;
  end if;
  if not coalesce(p_force, false) then
    -- Migration 82: the same rule places_fill_plan claims by (edge neighbours included).
    if not exists (select 1 from public.place_tiles t where public.places_fill_fillable(t)) then
      return null;
    end if;
    select b.used into v_used from public.collector_budget b
     where b.day = (now() at time zone 'utc')::date and b.source = 'geoapify_places';
    if coalesce(v_used, 0) + 5 > 500 then
      return null;
    end if;
  end if;
  return net.http_post(
    url := v_base || '/functions/v1/places-fill',
    body := jsonb_build_object('reason', left(coalesce(p_reason, 'cron'), 20)),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-collector-secret', v_secret),
    timeout_milliseconds := 150000);
end $$;

comment on function public.places_fill_dispatch(text, boolean) is
  'D-042 slice 9: asks the places-fill Edge Function (pg_net, collector secret) to fill tiles when one is fillable (places_fill_fillable, migration 82) and today''s Geoapify budget has a page left (p_force skips both checks). Returns the pg_net request id or null. Not client-callable.';

revoke all on function public.places_fill_focus(integer) from public, anon, authenticated;
revoke all on function public.places_fill_near_member(integer) from public, anon, authenticated;
revoke all on function public.places_fill_fillable(public.place_tiles) from public, anon, authenticated;
revoke all on function public.places_fill_dispatch(text, boolean) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. First-night shows for a new member's city
-- ---------------------------------------------------------------------------
create or replace function public.collector_regions_new(p_limit integer default 5)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', q.id,
           'lat', q.lat,
           'lng', q.lng,
           'radius_km', q.radius_km,
           'label', q.label,
           'timezone', q.timezone,
           'priority', q.priority,
           'last_collected_at', null) order by q.created_at, q.id), '[]'::jsonb)
    from (select r.id, r.created_at,
                 round(extensions.ST_Y(r.point::extensions.geometry)::numeric, 4)::double precision as lat,
                 round(extensions.ST_X(r.point::extensions.geometry)::numeric, 4)::double precision as lng,
                 r.radius_km, r.label, r.timezone, r.priority
            from public.collector_regions r
           where r.first_user_at is not null
             and r.last_collected_at is null
             and r.created_at >= date_trunc('day', now(), 'UTC') - interval '14 days'
           order by r.created_at, r.id
           limit greatest(1, least(coalesce(p_limit, 5), 20))) as q;
$$;

comment on function public.collector_regions_new(integer) is
  'Migration 82 (D-046), service_role only (collector Edge Function GET /collector/regions/new): member-made collector regions created in the last 14 days that were never collected, oldest first, at most 20 (default 5), in collector_regions_due''s shape. The first-night run (collector-ingest.yml region new) collects only these. Never home_count or a user id.';

revoke all on function public.collector_regions_new(integer) from public, anon, authenticated;
grant execute on function public.collector_regions_new(integer) to service_role;

create or replace function public.collector_first_night_dispatch()
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_token text;
  v_repo  text;
  v_last  timestamptz;
begin
  -- Production only: on staging a run of main would collect production's regions.
  if coalesce(public.project_url(), '') not like '%gtesfiqxqontescqpllo%' then
    return null;
  end if;
  if to_regclass('vault.decrypted_secrets') is null then
    return null;
  end if;
  select ds.decrypted_secret into v_token
    from vault.decrypted_secrets ds where ds.name = 'github_actions_token' limit 1;
  if v_token is null or btrim(v_token) = '' then
    return null;
  end if;
  v_repo := coalesce((select m.value from public.meta m where m.key = 'github_repo'), 'SaiPutumbaka/activity-planet');
  if v_repo !~ '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' then
    return null;
  end if;
  -- At most one dispatch every 5 minutes: one run collects every new region.
  select nullif(m.value, '')::timestamptz into v_last from public.meta m where m.key = 'first_night_dispatched_at';
  if v_last is not null and v_last > now() - interval '5 minutes' then
    return null;
  end if;
  insert into public.meta (key, value) values ('first_night_dispatched_at', now()::text)
    on conflict (key) do update set value = excluded.value, updated_at = now();
  return net.http_post(
    url := 'https://api.github.com/repos/' || v_repo || '/actions/workflows/collector-ingest.yml/dispatches',
    body := jsonb_build_object('ref', 'main', 'inputs', jsonb_build_object('region', 'new')),
    headers := jsonb_build_object(
      'Accept', 'application/vnd.github+json',
      'Authorization', 'Bearer ' || v_token,
      'X-GitHub-Api-Version', '2022-11-28',
      'User-Agent', 'activity-planet-database',
      'Content-Type', 'application/json'),
    timeout_milliseconds := 10000);
end $$;

comment on function public.collector_first_night_dispatch() is
  'Migration 82 (D-046): on production only, when the vault holds github_actions_token, asks GitHub (pg_net) to run collector-ingest.yml on main with region new, so a new member''s region gets shows and events within minutes; at most once every 5 minutes (meta first_night_dispatched_at). Returns the pg_net request id or null. Without the token the hourly schedule collects new regions. Not client-callable.';

revoke all on function public.collector_first_night_dispatch() from public, anon, authenticated;

create or replace function public.collector_regions_first_night()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(current_setting('ap.first_night_pinged', true), '') = '1' then
    return null;
  end if;
  perform set_config('ap.first_night_pinged', '1', true);
  begin
    perform public.collector_first_night_dispatch();
  exception when others then
    raise warning 'first-night dispatch failed: %', sqlstate;
  end;
  return null;
end $$;

comment on function public.collector_regions_first_night() is
  'Migration 82 (D-046): row trigger on collector_regions; after a member-made region is inserted, calls collector_first_night_dispatch once per transaction. Never fails the write.';

revoke all on function public.collector_regions_first_night() from public, anon, authenticated;

drop trigger if exists collector_regions_first_night on public.collector_regions;
create trigger collector_regions_first_night after insert on public.collector_regions
  for each row when (new.first_user_at is not null)
  execute function public.collector_regions_first_night();

-- ---------------------------------------------------------------------------
-- 3. hub_spots_near
-- ---------------------------------------------------------------------------
create or replace function public.hub_spots_near(
  p_lat double precision default null,
  p_lng double precision default null,
  p_radius_km double precision default 15)
returns jsonb
language plpgsql stable
security invoker
set search_path = ''
as $$
declare
  uid   uuid := (select auth.uid());
  v_pt  extensions.geography;
  v_g   extensions.geometry;
  v_r   double precision := greatest(1, least(coalesce(p_radius_km, 15), 50)) * 1000.0;
  v_env extensions.geometry;
  v_out jsonb;
begin
  if uid is null then
    raise exception 'not_signed_in' using errcode = '42501';
  end if;
  if (p_lat is null) <> (p_lng is null) then
    raise exception 'invalid_point' using errcode = '22023';
  end if;
  if p_lat is not null then
    if p_lat not between -85 and 85 or p_lng not between -180 and 180 then
      raise exception 'invalid_point' using errcode = '22023';
    end if;
    v_pt := extensions.ST_SetSRID(extensions.ST_MakePoint(p_lng, p_lat), 4326)::extensions.geography;
  else
    select coalesce(pp.home_point, a.center) into v_pt
      from public.profile_private pp
      left join public.areas a on a.id = pp.home_area_id
     where pp.user_id = uid;
  end if;
  if v_pt is null then
    return jsonb_build_object('v', 1, 'hubs', '[]'::jsonb, 'no_home', true);
  end if;
  v_g := v_pt::extensions.geometry;
  v_env := extensions.ST_Envelope(extensions.ST_Buffer(v_pt, v_r)::extensions.geometry);

  with mine as (
    select h.id, h.slug, h.name, h.emoji, h.place_mode,
           array(select r.rule_id from public.hub_place_rules r where r.hub_id = h.id) as rules
      from public.hub_members m
      join public.hubs h on h.id = m.hub_id
      join public.hub_categories c on c.slug = h.category_slug
     where m.user_id = uid
       and h.is_active and h.place_mode in ('specific', 'generic')
       and not c.is_sensitive
     order by h.name
     limit 30
  ), counted as (
    select mine.*, x.n, x.nearest
      from mine
      cross join lateral (
        select count(*)::integer as n, min(s.d) as nearest
          from (select extensions.ST_Distance(p.geom::extensions.geography, v_pt) as d
                  from public.places p
                 where p.status = 'active' and p.is_public
                   and p.geom operator(extensions.&&) v_env
                   and (p.rule_ids && mine.rules
                        or exists (select 1 from public.place_hubs ph
                                    where ph.place_id = p.id and ph.hub_id = mine.id
                                      and ph.via in ('member', 'moderator')))
                   and extensions.ST_DWithin(p.geom::extensions.geography, v_pt, v_r)
                 order by p.geom operator(extensions.<->) v_g
                 limit 100) s
      ) x
  )
  select coalesce(jsonb_agg(jsonb_build_array(c.id, c.slug, c.name, c.emoji, c.n,
                                              round(c.nearest)::integer, c.place_mode)
                            order by c.n desc, c.name), '[]'::jsonb)
    into v_out
    from counted c where c.n > 0;

  return jsonb_build_object('v', 1, 'hubs', v_out, 'radius_km', round((v_r / 1000.0)::numeric, 1));
end $$;

comment on function public.hub_spots_near(double precision, double precision, double precision) is
  'Migration 82 (D-046), signed in: for each of the caller''s hubs (active, specific or generic, never a sensitive category; at most 30), the public places within p_radius_km (default 15, 1 to 50) of p_lat/p_lng, or of the caller''s saved home (home point, else home area centre) when no point is given, matched by the hub''s place rules or a member or moderator link. Returns {v 1, hubs [[hub id, slug, name, emoji, count (at most 100), nearest metres, place_mode]] with count > 0, most first, radius_km}, or {hubs [], no_home true}. Security invoker (places RLS applies); stores nothing. Errors: not_signed_in, invalid_point.';

revoke all on function public.hub_spots_near(double precision, double precision, double precision) from public, anon;
grant execute on function public.hub_spots_near(double precision, double precision, double precision) to authenticated;

-- ---------------------------------------------------------------------------
-- Version stamp (last)
-- ---------------------------------------------------------------------------
insert into public.meta (key, value) values ('schema_version', '2.78')
  on conflict (key) do update set value = excluded.value, updated_at = now();
