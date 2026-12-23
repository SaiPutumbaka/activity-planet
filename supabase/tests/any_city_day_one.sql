-- ============================================================================
-- Staging check for migration 20270114000100_any_city_day_one.sql (D-046).
-- One transaction: throwaway fixtures (a home on a tile edge in the Southern
-- Ocean, fixture users and places), assertions in DO blocks that raise on
-- failure, then everything is rolled back (so the pg_net requests the triggers
-- queue are never sent). Prints pass/fail only (no user rows, no secrets).
-- Run as the staging_file of a staging_only migrate.yml run, or in one
-- execute_sql call.
-- ============================================================================
begin;

create function pg_temp.pt(p_lng double precision, p_lat double precision)
returns extensions.geography language sql immutable as $$
  select extensions.ST_SetSRID(extensions.ST_MakePoint(p_lng, p_lat), 4326)::extensions.geography;
$$;

create function pg_temp.as_user(p_uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims',
    case when p_uid is null then json_build_object('role', 'anon')::text
         else json_build_object('sub', p_uid, 'role', 'authenticated')::text end, true);
$$;

-- ---------------------------------------------------------------------------
-- Static checks
-- ---------------------------------------------------------------------------
do $$
begin
  if (select string_to_array(value, '.')::int[] from public.meta where key = 'schema_version') < array[2, 78] then
    raise exception 'FAIL schema_version is older than 2.78';
  end if;
  if has_function_privilege('authenticated', 'public.places_fill_plan(integer)', 'execute')
     or has_function_privilege('anon', 'public.collector_regions_new(integer)', 'execute')
     or has_function_privilege('authenticated', 'public.collector_regions_new(integer)', 'execute')
     or has_function_privilege('authenticated', 'public.collector_first_night_dispatch()', 'execute')
     or has_function_privilege('authenticated', 'public.places_fill_focus(integer)', 'execute')
     or has_function_privilege('anon', 'public.hub_spots_near(double precision, double precision, double precision)', 'execute') then
    raise exception 'FAIL a service function is client-callable, or hub_spots_near is open to anon';
  end if;
  if not has_function_privilege('authenticated', 'public.hub_spots_near(double precision, double precision, double precision)', 'execute') then
    raise exception 'FAIL members cannot call hub_spots_near';
  end if;
  if (select prosecdef from pg_proc where oid = 'public.hub_spots_near(double precision, double precision, double precision)'::regprocedure) then
    raise exception 'FAIL hub_spots_near must be security invoker';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'collector_regions_first_night'
                    and tgrelid = 'public.collector_regions'::regclass) then
    raise exception 'FAIL first-night trigger missing';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1. Quick fill around the home, edge neighbours included (the London bug)
-- ---------------------------------------------------------------------------
do $$
declare
  -- A home exactly on a tile's bottom edge, like London (51.5 N).
  v_home     extensions.geography := pg_temp.pt(170.3, -45.0);
  v_tile     integer := public.place_tile_id(-45.0, 170.3);
  v_south    integer := public.place_tile_id(-45.01, 170.3);
  v_far      integer := public.place_tile_id(-58.75, -150.25);   -- no member region near
  v_plan     jsonb;
  v_t        jsonb;
  v_ids      integer[];
  v_req      bigint;
begin
  if exists (select 1 from public.place_tiles where id in (v_tile, v_south, v_far))
     or exists (select 1 from public.collector_regions r
                 where extensions.ST_DWithin(r.point, v_home, 60000)) then
    raise exception 'setup: the fixture area is not empty on this project';
  end if;
  if v_south = v_tile or v_south <> v_tile - 720 then
    raise exception 'FAIL fixture: the south neighbour is not the tile below';
  end if;

  -- Every other fillable tile is held for this transaction, and today's budget is free, so the
  -- plan below can only claim the fixture tiles.
  update public.place_tiles set geoapify_claimed_at = now()
   where public.places_fill_fillable(place_tiles);
  insert into public.collector_budget (day, source, used)
  values ((now() at time zone 'utc')::date, 'geoapify_places', 0)
  on conflict (day, source) do update set used = 0;

  -- The home save, as region_trial.py does it (no user id).
  if not public.collector_note_home_point(v_home, null, null) then
    raise exception 'FAIL the home did not add a collector region';
  end if;
  if not exists (select 1 from public.place_tiles where id = v_tile and demand = 1 and status = 'wanted') then
    raise exception 'FAIL the home tile is not wanted with demand 1';
  end if;
  if not exists (select 1 from public.place_tiles where id = v_south and demand = 0 and status = 'wanted') then
    raise exception 'FAIL the neighbour across the edge is not wanted with demand 0';
  end if;
  insert into public.place_tiles (id, status, demand) values (v_far, 'wanted', 0);

  if not public.places_fill_fillable((select t from public.place_tiles t where t.id = v_south)) then
    raise exception 'FAIL the edge neighbour of a new member''s home is not fillable';
  end if;
  if public.places_fill_fillable((select t from public.place_tiles t where t.id = v_far)) then
    raise exception 'FAIL a demand-0 tile far from any member is fillable';
  end if;
  if extensions.ST_Distance(public.places_fill_focus(v_south), v_home) > 1 then
    raise exception 'FAIL the neighbour''s focus is not the home''s region point';
  end if;
  if public.places_fill_focus(v_far) is not null then
    raise exception 'FAIL a tile with no region near has a focus';
  end if;

  v_plan := public.places_fill_plan(5);
  v_ids := array(select (x ->> 'id')::integer from jsonb_array_elements(v_plan -> 'tiles') x);
  if v_ids[1] is distinct from v_tile or not (v_south = any (v_ids)) or v_far = any (v_ids) then
    raise exception 'FAIL plan claimed % (want the home tile first, then its neighbour, never the far tile)', v_ids;
  end if;
  select x into v_t from jsonb_array_elements(v_plan -> 'tiles') x where (x ->> 'id')::integer = v_tile;
  if v_t -> 'focus' <> '[170.3, -45.0]'::jsonb or (v_t ->> 'max_requests')::integer <> 8 then
    raise exception 'FAIL home tile plan entry %', v_t;
  end if;
  select x into v_t from jsonb_array_elements(v_plan -> 'tiles') x where (x ->> 'id')::integer = v_south;
  if v_t -> 'focus' <> '[170.3, -45.0]'::jsonb or (v_t ->> 'max_requests')::integer <> 4 then
    raise exception 'FAIL neighbour plan entry %', v_t;
  end if;
  if (select geoapify_claimed_at from public.place_tiles where id = v_south) is null then
    raise exception 'FAIL the neighbour was not claimed';
  end if;
  -- Claimed now: a second plan takes neither again.
  if exists (select 1 from jsonb_array_elements(public.places_fill_plan(5) -> 'tiles') x
              where (x ->> 'id')::integer in (v_tile, v_south)) then
    raise exception 'FAIL a claimed tile was planned twice';
  end if;
  -- Released, the dispatch sees the neighbour alone as fillable.
  update public.place_tiles set geoapify_claimed_at = null, geoapify_run_at = now() where id = v_tile;
  update public.place_tiles set geoapify_claimed_at = null where id = v_south;
  v_req := public.places_fill_dispatch('test', false);
  if public.project_url() is not null
     and exists (select 1 from vault.decrypted_secrets where name = 'collector_secret')
     and v_req is null then
    raise exception 'FAIL dispatch ignored a fillable edge neighbour';
  end if;

  -- 2. First night: the new region is listed as new, and nothing is sent to GitHub off production.
  if not exists (select 1 from jsonb_array_elements(public.collector_regions_new(20)) x
                  where extensions.ST_DWithin(pg_temp.pt((x ->> 'lng')::float8, (x ->> 'lat')::float8), v_home, 1000)
                    and x ->> 'last_collected_at' is null) then
    raise exception 'FAIL collector_regions_new does not list the new region';
  end if;
  if exists (select 1 from jsonb_array_elements(public.collector_regions_new(20)) x
              where x ? 'home_count' or x ? 'first_user_at') then
    raise exception 'FAIL collector_regions_new returns more than the due list';
  end if;
  update public.collector_regions set last_collected_at = date_trunc('day', now(), 'UTC')
   where extensions.ST_DWithin(point, v_home, 1000);
  if exists (select 1 from jsonb_array_elements(public.collector_regions_new(20)) x
              where extensions.ST_DWithin(pg_temp.pt((x ->> 'lng')::float8, (x ->> 'lat')::float8), v_home, 1000)) then
    raise exception 'FAIL a collected region is still listed as new';
  end if;
  if public.project_url() not like '%gtesfiqxqontescqpllo%' and public.collector_first_night_dispatch() is not null then
    raise exception 'FAIL first-night dispatch sent a request off production';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 3. hub_spots_near
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  u1 uuid := gen_random_uuid();   -- home saved, joined hubs a and s
  u2 uuid := gen_random_uuid();   -- no home, no hubs
  v_a uuid; v_s uuid;
  v_rule smallint; v_srule smallint;
  i integer;
begin
  if exists (select 1 from public.places
              where geom operator(extensions.&&) extensions.ST_MakeEnvelope(-131, -63, -127, -59, 4326)) then
    raise exception 'setup: the fixture area is not empty';
  end if;
  insert into auth.users (id, instance_id, aud, role, email, created_at, updated_at)
  select u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'acd-' || substr(u::text, 1, 8) || '-' || v_tag || '@example.com', now(), now()
    from unnest(array[u1, u2]) as u;
  update public.profile_private set birth_date = date '1990-05-05' where user_id in (u1, u2);
  update public.profiles
     set onboarding_completed_at = now(), guidelines_accepted_at = now(), first_name = 'Tester'
   where id in (u1, u2);
  update public.profile_private set home_point = pg_temp.pt(-129.00, -61.00) where user_id = u1;

  select h.id into v_a from public.hubs h join public.hub_categories c on c.slug = h.category_slug
   where h.is_active and not c.is_sensitive and h.place_mode = 'specific' and h.min_age < 21
     and exists (select 1 from public.hub_place_rules hr where hr.hub_id = h.id)
   order by h.slug limit 1;
  select h.id into v_s from public.hubs h join public.hub_categories c on c.slug = h.category_slug
   where h.is_active and c.is_sensitive and h.place_mode <> 'none'
     and exists (select 1 from public.hub_place_rules hr where hr.hub_id = h.id)
   order by h.slug limit 1;
  select hr.rule_id into v_rule from public.hub_place_rules hr where hr.hub_id = v_a order by hr.rule_id limit 1;
  insert into public.hub_members (user_id, hub_id) values (u1, v_a);
  if v_s is not null then
    select hr.rule_id into v_srule from public.hub_place_rules hr where hr.hub_id = v_s order by hr.rule_id limit 1;
    insert into public.hub_members (user_id, hub_id) values (u1, v_s);
  end if;

  -- 3 places for hub a within 15 km of the home (the nearest about 1.1 km away), 1 at about
  -- 40 km, 1 hidden (status); 2 for the sensitive hub next door.
  for i in 1..3 loop
    insert into public.places (source, source_id, name, kind, location, is_public, status, attribution, rule_ids)
    values ('osm', 'test-acd-' || i || '-' || v_tag, 'ACD Spot ' || i, (select slug from public.place_kinds order by slug limit 1),
            pg_temp.pt(-129.00, -61.00 + i * 0.01), true, 'active', '© OpenStreetMap contributors',
            array[v_rule]);
  end loop;
  insert into public.places (source, source_id, name, kind, location, is_public, status, attribution, rule_ids)
  values ('osm', 'test-acd-far-' || v_tag, 'ACD Far', (select slug from public.place_kinds order by slug limit 1), pg_temp.pt(-129.00, -60.64), true,
          'active', '© OpenStreetMap contributors', array[v_rule]),
         ('osm', 'test-acd-hid-' || v_tag, 'ACD Hidden', (select slug from public.place_kinds order by slug limit 1), pg_temp.pt(-129.00, -61.02), true,
          'hidden', '© OpenStreetMap contributors', array[v_rule]);
  if v_srule is not null then
    insert into public.places (source, source_id, name, kind, location, is_public, status, attribution, rule_ids)
    select 'osm', 'test-acd-s' || g || '-' || v_tag, 'ACD Sensitive ' || g, (select slug from public.place_kinds order by slug limit 1),
           pg_temp.pt(-129.01, -61.00 + g * 0.01), true, 'active', '© OpenStreetMap contributors', array[v_srule]
      from generate_series(1, 2) g;
  end if;
  perform set_config('test.u1', u1::text, true);
  perform set_config('test.u2', u2::text, true);
  perform set_config('test.a', v_a::text, true);
  perform set_config('test.s', coalesce(v_s::text, ''), true);
end $$;

set local role authenticated;

do $$
declare
  v_r   jsonb;
  v_row jsonb;
  v_err text;
begin
  perform pg_temp.as_user(current_setting('test.u1')::uuid);
  -- From the saved home (no point given).
  v_r := public.hub_spots_near();
  select x into v_row from jsonb_array_elements(v_r -> 'hubs') x where x ->> 0 = current_setting('test.a');
  if v_row is null or (v_row ->> 4)::integer <> 3 then
    raise exception 'FAIL hub a: want 3 spots within 15 km of home, got %', v_row;
  end if;
  if (v_row ->> 5)::integer not between 1000 and 1300 then
    raise exception 'FAIL hub a nearest distance %', v_row ->> 5;
  end if;
  if current_setting('test.s') <> ''
     and exists (select 1 from jsonb_array_elements(v_r -> 'hubs') x where x ->> 0 = current_setting('test.s')) then
    raise exception 'FAIL a sensitive hub was counted on the home screen';
  end if;
  -- A wider radius reaches the far one (asked for 80 km, capped at 50); a point elsewhere finds none.
  select x into v_row from jsonb_array_elements(public.hub_spots_near(-61.0, -129.0, 80) -> 'hubs') x
   where x ->> 0 = current_setting('test.a');
  if (v_row ->> 4)::integer <> 4 then
    raise exception 'FAIL 50 km radius: want 4, got %', v_row;
  end if;
  if (public.hub_spots_near(-61.0, -129.0, 80) ->> 'radius_km')::numeric <> 50 then
    raise exception 'FAIL the radius is not capped at 50 km';
  end if;
  if jsonb_array_length(public.hub_spots_near(-20.0, -129.0, 15) -> 'hubs') <> 0 then
    raise exception 'FAIL spots counted far from the point';
  end if;
  begin
    perform public.hub_spots_near(95, 0, 15);
    raise exception 'FAIL an invalid point was accepted';
  exception when others then
    get stacked diagnostics v_err = message_text;
    if v_err <> 'invalid_point' then raise; end if;
  end;

  perform pg_temp.as_user(current_setting('test.u2')::uuid);
  v_r := public.hub_spots_near();
  if not coalesce((v_r ->> 'no_home')::boolean, false) then
    raise exception 'FAIL no home: want no_home, got %', v_r;
  end if;
  if jsonb_array_length(public.hub_spots_near(-61.0, -129.0, 15) -> 'hubs') <> 0 then
    raise exception 'FAIL a member without hubs got hub spots';
  end if;
end $$;

reset role;

select 'any_city_day_one: all assertions passed' as result;

rollback;
