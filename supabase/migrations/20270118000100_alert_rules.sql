-- ============================================================================
-- Migration 85: alerts that fire for real problems (schema_version 2.81).
--
-- By Dec 23, 2026 the one admin had 75 unread health and collector alerts and
-- none of them pointed at anything broken:
--   * jobs_overdue fired every day. The organizer-checks job counted as overdue
--     after 2 hours and the daily jobs after 26, while GitHub started them
--     6.7 hours apart at the median and up to 17.8 (daily jobs: up to 29.7).
--   * sources_stale fired whenever the nightly read came late, for all sources
--     at once (10 to 40 of them), repeating what jobs_overdue already said.
--   * sources_failing fired daily for Piedmont Park and Park Pride although
--     every run read them. A sampled listing is never "complete", so the
--     failing streak could only grow: a day with nothing new added one and
--     nothing ever reset it.
--   * http_errors fired on 8 of 17 days for 1 to 3 failed calls (a window
--     held 22 calls on Dec 23), and looked only at the 6 hours before 13:17
--     UTC (pg_net keeps its responses about that long), so an outage at any
--     other time went unseen.
--
--   1. collector_job_stale_after (migration 63 body): organizer checks 24
--      hours, the daily jobs 36; meta.collector_job_stale_hours_<job> (1 to
--      999) overrides one without a migration, for when jobs start on time.
--   2. collector_health_snapshot (migration 63 body): a source is stale after
--      the ingest job's limit plus 12 hours (48 by default); the snapshot says
--      stale_after_hours, and each job its overdue_after_hours.
--   3. collector_ingest_events (migration 76 body,
--      20270107000100_switch_on_review_fixes.sql): a batch that brought items
--      or listed ids resets the failing streak; only an item error, or an
--      incomplete batch with nothing in it, adds one, and a retried post of
--      the same run adds nothing. Streaks left over from the old rule are
--      cleared once for sources whose last batch read something.
--   4. collector_health_alerts (migration 63 body): jobs_overdue names the
--      jobs; sources_stale names up to three sources and stays quiet while the
--      ingest job itself is overdue; sources_failing counts an item error or 7
--      empty runs in a row (the panel still lists from 3), names up to three
--      sources and repeats once per set of sources and ISO week, not daily.
--   5. ops_health_alerts (migration 77 body): http_errors needs at least 3
--      failed calls that are at least half of the calls of the last 6 hours, or
--      10 failed calls whatever the total (one function that always fails must
--      not hide behind a busy one that works), and says how many of how many
--      and the most common failure; cron_failures
--      names up to three jobs. The job now runs every hour at minute 17; a
--      notice is keyed by the UTC day of the latest failure, so the hourly run
--      does not announce yesterday's failure again after midnight.
--   6. Once: the unread notices of the four noisy kinds are marked read.
--   7. meta.schema_version 2.81 (never lowers a newer stamp).
--
-- Idempotent: safe to re-run. Checks: supabase/tests/alert_rules.sql and the
-- updated supabase/tests/collector_health.sql.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. collector_job_stale_after (migration 63 body, 20261227000100_collector_health_geocode.sql)
-- ---------------------------------------------------------------------------
create or replace function public.collector_job_stale_after(p_job text)
returns interval language sql stable set search_path = '' as $$
  -- Migration 85: was 2 hours for verify and 26 for the rest, and immutable. The defaults follow
  -- what GitHub's scheduler really does; a meta row tightens one once jobs start on time.
  select make_interval(hours => coalesce(
           (select m.value::integer from public.meta m
             where m.key = 'collector_job_stale_hours_' || p_job and m.value ~ '^[1-9][0-9]{0,2}$'),
           case p_job when 'verify' then 24 else 36 end));
$$;
comment on function public.collector_job_stale_after(text) is
  'Migration 63, 85: the age after which a job''s last run is overdue: organizer checks (verify) 24 hours, the daily jobs 36, or meta.collector_job_stale_hours_<job> (a whole number of hours, 1 to 999) when set. Internal.';

-- ---------------------------------------------------------------------------
-- 2. collector_health_snapshot (migration 63 body, same file)
-- ---------------------------------------------------------------------------
create or replace function public.collector_health_snapshot()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_day date := (now() at time zone 'UTC')::date;
begin
  return jsonb_build_object(
    'generated_at', now(),
    -- Migration 85: the age after which a source counts as stale, for the panel's wording.
    'stale_after_hours', (extract(epoch from (public.collector_job_stale_after('ingest') + interval '12 hours')) / 3600)::integer,
    'sources', coalesce((select jsonb_agg(jsonb_build_object('lane', s.lane, 'state', s.state, 'count', s.n)
                                          order by s.lane, s.state)
                           from (select coalesce(f.lane, 'none') as lane,
                                        case when f.origin = 'organizer' then 'organizer'
                                             when f.discovery_status = 'probation' then 'probation'
                                             when f.enabled then 'enabled' else 'off' end as state,
                                        count(*)::integer as n
                                   from public.feed_sources f where f.collector
                                  group by 1, 2) s), '[]'::jsonb),
    'stale', coalesce((select jsonb_agg(jsonb_build_object('slug', f.slug, 'name', f.name, 'lane', f.lane,
                                                           'hours', floor(extract(epoch from (now() - coalesce(f.collector_seen_at, f.created_at))) / 3600)::integer)
                                        order by f.collector_seen_at nulls first, f.slug)
                         from (select * from public.feed_sources f
                                where f.collector and f.enabled
                                  -- Migration 85: two missed nightly reads (the ingest job's own limit plus 12 hours), not 26 hours.
                                  and coalesce(f.collector_seen_at, f.created_at) < now() - (public.collector_job_stale_after('ingest') + interval '12 hours')
                                order by f.collector_seen_at nulls first, f.slug limit 100) f), '[]'::jsonb),
    'failing', coalesce((select jsonb_agg(jsonb_build_object('slug', f.slug, 'name', f.name, 'lane', f.lane,
                                                             'streak', f.collector_fail_streak,
                                                             'error', case when f.last_error is not null then 'item_error'
                                                                           else 'read_failed' end)
                                          order by f.collector_fail_streak desc, f.slug)
                           from (select * from public.feed_sources f
                                  where f.collector and f.enabled
                                    and (f.collector_fail_streak >= 3 or f.last_error is not null)
                                  order by f.collector_fail_streak desc, f.slug limit 100) f), '[]'::jsonb),
    'jobs', (select jsonb_object_agg(j.job,
                       -- Migration 85: overdue_after_hours is the limit in use for the job.
                       (case when r.finished_at is null then jsonb_build_object('last_run', null, 'overdue', false)
                             else jsonb_build_object('last_run', r.finished_at, 'outcome', r.outcome,
                                                     'overdue', r.finished_at < now() - public.collector_job_stale_after(j.job)) end)
                       || jsonb_build_object('overdue_after_hours',
                                             (extract(epoch from public.collector_job_stale_after(j.job)) / 3600)::integer))
               from unnest(array['ingest', 'discovery', 'verify', 'places_extract', 'places_files']) j(job)
               left join lateral (select x.finished_at, x.outcome from public.collector_job_runs x
                                   where x.job = j.job order by x.finished_at desc limit 1) r on true),
    'regions', jsonb_build_object(
       'total', (select count(*) from public.collector_regions),
       'behind', (select count(*) from public.collector_regions r
                   where r.last_collected_at is null or r.last_collected_at < now() - interval '48 hours')),
    'gate', (select jsonb_build_object('passed', g.passed, 'at', g.created_at,
                                       'age_days', floor(extract(epoch from (now() - g.created_at)) / 86400)::integer,
                                       'expired', g.created_at < now() - interval '30 days')
               from public.source_discovery_gates g order by g.created_at desc limit 1),
    'discovery_7d', coalesce((select jsonb_object_agg(p.outcome, p.n)
                                from (select pr.outcome, count(*)::integer as n from public.source_probe_results pr
                                       where pr.created_at > now() - interval '7 days' group by pr.outcome) p), '{}'::jsonb),
    'geocoding', jsonb_build_object(
       'upcoming', (select count(*) from public.event_imports ei join public.events e on e.id = ei.event_id
                     where ei.is_primary and e.kind = 'imported' and e.status = 'published' and e.starts_at > now()),
       'on_centroid', (select count(*) from public.event_imports ei join public.events e on e.id = ei.event_id
                        where ei.is_primary and ei.point_source = 'area_centroid' and e.kind = 'imported'
                          and e.status = 'published' and e.starts_at > now()),
       'geocoded', (select count(*) from public.event_imports ei join public.events e on e.id = ei.event_id
                     where ei.is_primary and ei.point_source = 'geocoded' and e.kind = 'imported'
                       and e.status = 'published' and e.starts_at > now()),
       'cache_ok', (select count(*) from public.venue_geocodes g where g.status = 'ok' and g.expires_at > now()),
       'cache_miss', (select count(*) from public.venue_geocodes g where g.status = 'miss' and g.expires_at > now()),
       'checked_7d', (select count(*) from public.venue_geocodes g where g.checked_at > now() - interval '7 days'),
       'nominatim', coalesce((select m.value from public.meta m where m.key = 'collector_geocode_nominatim'), 'on')),
    'budgets', coalesce((select jsonb_object_agg(b.source, jsonb_build_object('used', b.used,
                                   'cap', public.collector_api_budget_cap(regexp_replace(b.source, '_calls$', ''))))
                           from public.collector_budget b where b.day = v_day), '{}'::jsonb),
    'removals_open', (select count(*) from public.listing_removal_requests lr where lr.status = 'open'),
    'claims', jsonb_build_object(
       'pending', (select count(*) from public.organizer_claims c where c.status = 'pending'),
       'verified_unreviewed', (select count(*) from public.organizer_claims c where c.status = 'verified' and c.reviewed_at is null)));
end $$;
comment on function public.collector_health_snapshot() is
  'Migration 63, 85: the body of mod_collector_health, for it and collector_health_alerts. stale lists enabled sources not read for stale_after_hours (the ingest job''s overdue limit plus 12 hours); each job carries overdue_after_hours. Internal.';
comment on function public.mod_collector_health() is
  'Migration 63, 85, moderators (/admin/health, Events): {generated_at, stale_after_hours, sources [{lane, state enabled | off | probation | organizer, count}], stale [{slug, name, lane, hours}] (enabled, not seen for stale_after_hours: the ingest job''s overdue limit plus 12 hours, 48 by default), failing [{slug, name, lane, streak, error item_error | read_failed}] (streak 3 or more, or an item error; never the error text), jobs {job: {last_run, outcome, overdue, overdue_after_hours}} (collector_job_stale_after: 36 hours, verify 24, or the meta override), regions {total, behind} (not collected for 48 hours), gate {passed, at, age_days, expired (30 days)}, discovery_7d {outcome: count}, geocoding {upcoming, on_centroid, geocoded, cache_ok, cache_miss, checked_7d, nominatim}, budgets {source: {used, cap}} (today, UTC), removals_open, claims {pending, verified_unreviewed}}. Errors: not_authenticated, forbidden.';

-- ---------------------------------------------------------------------------
-- 3. collector_ingest_events (migration 76 body, 20270107000100_switch_on_review_fixes.sql)
-- ---------------------------------------------------------------------------
create or replace function public.collector_ingest_events(
  p_source   jsonb,
  p_items    jsonb,
  p_complete boolean default true,
  p_enable   boolean default false,
  p_run_id   text default null,
  p_seen     jsonb default null
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_slug     text;
  v_kind     text;
  v_url      text;
  v_name     text;
  v_attr     text;
  v_home     text;
  v_lane     text;
  v_on       boolean;
  v_hubs     text[];
  v_hub      uuid;
  v_lat      double precision;
  v_lng      double precision;
  v_point    extensions.geography;
  v_radius   smallint;
  v_label    text;
  v_tz       text;
  v_row      public.feed_sources%rowtype;
  v_created  boolean := false;
  v_res      jsonb;
  -- Migration 38
  v_licensed boolean;
  v_repeat   boolean := false;
  v_enabled  boolean;
  v_items    jsonb;
  v_listed   integer;   -- Migration 85
begin
  if p_source is null or jsonb_typeof(p_source) <> 'object' then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'source';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' then
    raise exception 'items_invalid' using errcode = 'check_violation';
  end if;
  if jsonb_array_length(p_items) > 2000 then
    raise exception 'batch_too_large' using errcode = 'check_violation';
  end if;
  -- Migration 38: run id and seen ids.
  if p_run_id is not null and p_run_id !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,99}$' then
    raise exception 'run_id_invalid' using errcode = 'check_violation';
  end if;
  if p_seen is not null and jsonb_typeof(p_seen) <> 'null' then
    if jsonb_typeof(p_seen) <> 'array' or jsonb_array_length(p_seen) > 2000
       or exists (select 1 from jsonb_array_elements(p_seen) s
                   where jsonb_typeof(s.value) <> 'string' or char_length(s.value #>> '{}') not between 1 and 200) then
      raise exception 'items_invalid' using errcode = 'check_violation', hint = 'seen';
    end if;
  end if;

  v_slug := p_source ->> 'slug';
  if v_slug is null or v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or char_length(v_slug) not between 3 and 60 then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'slug';
  end if;
  v_kind := p_source ->> 'kind';
  -- Migration 62: eventbrite (organizer-connected accounts).
  if v_kind is null or v_kind not in ('ics', 'rss', 'jsonld', 'localist', 'socrata', 'arcgis', 'ticketmaster', 'seatgeek',
                                      'eventbrite') then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'kind';
  end if;
  v_url := p_source ->> 'url';
  if v_url is null or v_url !~ '^https://' or char_length(v_url) > 500 then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'url';
  end if;
  v_name := btrim(coalesce(p_source ->> 'name', ''));
  if char_length(v_name) not between 2 and 80 then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'name';
  end if;
  v_attr := btrim(coalesce(p_source ->> 'attribution', ''));
  if char_length(v_attr) not between 10 and 300 then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'attribution';
  end if;
  v_home := nullif(btrim(coalesce(p_source ->> 'homepage_url', '')), '');
  if v_home is not null and (v_home !~ '^https://' or char_length(v_home) > 500) then
    v_home := null;
  end if;
  v_lane := p_source ->> 'lane';
  if v_lane is null or v_lane not in ('api', 'feed', 'page') then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'lane';
  end if;
  if jsonb_typeof(p_source -> 'enabled') <> 'boolean' then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'enabled';
  end if;
  v_on := (p_source ->> 'enabled')::boolean;
  -- Migration 38: images are kept only when the seed says they are licensed.
  -- Migration 39: false, not null, when the source does not say (feed_sources.images_licensed is not null).
  v_licensed := coalesce(jsonb_typeof(p_source -> 'images_licensed') = 'boolean' and (p_source ->> 'images_licensed')::boolean, false);

  if p_source ? 'hubs' and jsonb_typeof(p_source -> 'hubs') <> 'null' then
    if jsonb_typeof(p_source -> 'hubs') <> 'array' or jsonb_array_length(p_source -> 'hubs') > 5
       or exists (select 1 from jsonb_array_elements(p_source -> 'hubs') h
                   where jsonb_typeof(h.value) <> 'string' or h.value #>> '{}' !~ '^[a-z0-9]+(-[a-z0-9]+)*$'
                      or char_length(h.value #>> '{}') > 80) then
      raise exception 'source_invalid' using errcode = 'check_violation', hint = 'hubs';
    end if;
    v_hubs := array(select h.value #>> '{}' from jsonb_array_elements(p_source -> 'hubs') with ordinality h(value, o) order by h.o);
  else
    v_hubs := '{}';
  end if;
  -- The first hub tag that is an active 18+ hub; rules still win over it (import_pick_hub).
  select h.id into v_hub
    from unnest(v_hubs) with ordinality t(slug, o)
    join public.hubs h on h.slug = t.slug and h.is_active and h.min_age = 18
   order by t.o
   limit 1;

  if jsonb_typeof(p_source -> 'region') = 'object' then
    v_lat := case when jsonb_typeof(p_source #> '{region,lat}') = 'number' then (p_source #>> '{region,lat}')::double precision end;
    v_lng := case when jsonb_typeof(p_source #> '{region,lng}') = 'number' then (p_source #>> '{region,lng}')::double precision end;
    if v_lat between -90 and 90 and v_lng between -180 and 180 and not (v_lat = 0 and v_lng = 0) then
      v_point := extensions.ST_SetSRID(extensions.ST_MakePoint(v_lng, v_lat), 4326)::extensions.geography;
    end if;
    if jsonb_typeof(p_source #> '{region,radius_km}') = 'number' then
      v_radius := least(200, greatest(1, round((p_source #>> '{region,radius_km}')::numeric)))::smallint;
    end if;
    v_label := public.import_clip(nullif(btrim(coalesce(p_source #>> '{region,label}', '')), ''), 120);
    v_tz := nullif(btrim(coalesce(p_source #>> '{region,timezone}', '')), '');
    if v_tz is not null and not exists (select 1 from pg_catalog.pg_timezone_names z where z.name = v_tz) then
      raise exception 'source_invalid' using errcode = 'check_violation', hint = 'timezone';
    end if;
  end if;

  select * into v_row from public.feed_sources where slug = v_slug for update;
  if found and not v_row.collector then
    raise exception 'source_not_collector' using errcode = 'check_violation';
  end if;
  -- Migration 62: organizer rows are made only by connect_organizer_feed and the Eventbrite connection.
  if not found and v_slug ~ '^org-' then
    raise exception 'source_invalid' using errcode = 'check_violation', hint = 'slug';
  end if;

  if not found then
    insert into public.feed_sources
      (slug, kind, url, name, attribution, homepage_url, enabled, default_hub_id, collector, lane,
       region_point, region_radius_km, region_label, region_timezone, hub_tags, collector_seen_at,
       collector_last_run_id, images_licensed)
    values
      -- Migration 46: p_enable never turns on a discovered source (disc- slug); the lifecycle does.
      -- Migration 75: a source Sai approved (meta.collector_enable_on_create) is created on too,
      -- but only when its own seed is on (v_on).
      (v_slug, v_kind, v_url, v_name, v_attr, v_home,
       (coalesce(p_enable, false) or private.collector_enable_on_create(v_kind, v_slug)) and v_on and v_slug !~ '^disc-',
       v_hub, true, v_lane,
       v_point, v_radius, v_label, v_tz, v_hubs, now(),
       p_run_id, v_licensed);
    v_created := true;
  else
    -- Migration 38: the same run posting the source again is a retry.
    v_repeat := p_run_id is not null and v_row.collector_last_run_id is not distinct from p_run_id;
    -- Migration 62: an organizer row keeps its URL, name, attribution, homepage and the owner's image
    -- licence; any claimed row keeps the owner's default hub.
    if v_row.origin = 'organizer' then
      v_url := v_row.url;
      v_name := v_row.name;
      v_attr := v_row.attribution;
      v_home := v_row.homepage_url;
      v_licensed := v_row.images_licensed;
    end if;
    -- Migration 38: enabled is not in this update (its trigger reschedules every import-feed job).
    update public.feed_sources
       set kind = v_kind, url = v_url, name = v_name, attribution = v_attr, homepage_url = v_home,
           default_hub_id = coalesce(v_row.organizer_hub_id, v_hub), lane = v_lane, region_point = v_point, region_radius_km = v_radius,
           region_label = v_label, region_timezone = v_tz, hub_tags = v_hubs, collector_seen_at = now(),
           collector_last_run_id = coalesce(p_run_id, collector_last_run_id), images_licensed = v_licensed,
           organizer_refresh_requested_at = null   -- Migration 62
     where id = v_row.id;
    -- Migration 38: written only when it changes.
    v_enabled := case when not v_on then false
                      -- Migration 62: stopped by the owner, or an organizer row without a verified owner.
                      when v_row.organizer_stopped_at is not null then false
                      when v_row.origin = 'organizer' and (v_row.organizer_id is null or v_row.denylisted) then false
                      -- Migration 62: a connected feed is switched on by its first good run (a complete read with items).
                      when v_row.origin = 'organizer' and not v_row.enabled then
                        coalesce(p_complete, false) and not v_repeat and jsonb_array_length(p_items) > 0
                      when v_row.origin = 'organizer' then v_row.enabled
                      -- Migration 46: a discovered source stays as the lifecycle set it.
                      when v_slug ~ '^disc-' or v_row.discovery_status is not null then v_row.enabled
                      when coalesce(p_enable, false) then not v_row.denylisted
                      else v_row.enabled end;
    if v_enabled is distinct from v_row.enabled then
      update public.feed_sources set enabled = v_enabled where id = v_row.id;
    end if;
  end if;
  select * into v_row from public.feed_sources where slug = v_slug;

  if not v_row.enabled then
    -- Migration 63: a source that is off has no streak.
    if v_row.collector_fail_streak <> 0 then
      update public.feed_sources set collector_fail_streak = 0 where id = v_row.id;
    end if;
    return jsonb_build_object('source', v_slug, 'enabled', false, 'created', v_created,
                              'complete', coalesce(p_complete, false), 'total', jsonb_array_length(p_items),
                              'repeat_run', v_repeat);
  end if;

  -- Migration 38: D-040 item rules (excerpt of at most 300 characters; images only when
  -- licensed), then the seen ids as seen_only items.
  select coalesce(jsonb_agg(
           case when jsonb_typeof(x.value) = 'object' then
             (case when v_licensed then x.value else x.value - 'cover_url' end) - 'seen_only'
             || case when jsonb_typeof(x.value -> 'description') = 'string'
                     then jsonb_build_object('description', left(x.value ->> 'description', 300))
                     else '{}'::jsonb end
           else x.value end
           order by x.o), '[]'::jsonb)
    into v_items
    from jsonb_array_elements(p_items) with ordinality x(value, o);
  if p_seen is not null and jsonb_typeof(p_seen) = 'array' then
    v_items := v_items || coalesce((select jsonb_agg(jsonb_build_object('external_id', s.value #>> '{}', 'seen_only', true) order by s.o)
                                      from jsonb_array_elements(p_seen) with ordinality s(value, o)), '[]'::jsonb);
  end if;

  perform set_config('app.import_partial_run',
    case when coalesce(p_complete, false) and not v_repeat then 'off' else 'on' end, true);
  begin
    v_res := public.import_upsert_batch(v_slug, v_items);
  exception when others then
    perform set_config('app.import_partial_run', 'off', true);
    raise;
  end;
  perform set_config('app.import_partial_run', 'off', true);

  -- Migration 63: failing streak. A batch that read nothing or hit an item error adds one.
  -- Migration 85: "read nothing" is an incomplete batch with no items and no listed ids, and a
  -- batch that brought items or listed ids resets the streak like a complete one. A sampled
  -- listing is never complete (collect.ts), so under the old rule its streak could only grow:
  -- Piedmont Park and Park Pride showed as failing in December 2026 while every run read them.
  -- A retry of the same run's post (v_repeat: the first try committed and its answer was lost)
  -- adds nothing, so one bad night is one, not two.
  v_listed := jsonb_array_length(p_items)
              + case when jsonb_typeof(p_seen) = 'array' then jsonb_array_length(p_seen) else 0 end;
  if (v_res ->> 'first_error') is not null or (not coalesce(p_complete, false) and v_listed = 0) then
    if not v_repeat then
      update public.feed_sources set collector_fail_streak = least(collector_fail_streak + 1, 1000) where id = v_row.id;
    end if;
  elsif v_listed > 0 or (coalesce(p_complete, false) and not v_repeat) then
    update public.feed_sources set collector_fail_streak = 0 where id = v_row.id and collector_fail_streak <> 0;
  end if;

  return v_res || jsonb_build_object('enabled', true, 'created', v_created, 'complete', coalesce(p_complete, false),
                                     'repeat_run', v_repeat);
end $$;

comment on column public.feed_sources.collector_fail_streak is
  'Migration 63, 85: collector runs in a row that read nothing (an incomplete batch with no items and no listed ids) or hit an item error; a retry of the same run adds nothing; a batch with items or listed ids, or a complete one, resets it. 3 or more is failing on the health panel; 7 or more, or an item error, sends the sources_failing alert.';

-- Once per database in effect (a second run finds nothing): streaks left by the old rule, for
-- sources whose last batch read something and had no item error (on production Dec 23: Piedmont
-- Park 7, Park Pride 6 and one more at 2), and for sources that are off (migration 63: a source
-- that is off has no streak; seven rejected sources kept a 1 from their last read).
update public.feed_sources f
   set collector_fail_streak = 0
 where f.collector and f.collector_fail_streak <> 0
   and (not f.enabled
        or (f.last_error is null
            and case when jsonb_typeof(f.last_stats -> 'total') = 'number' then (f.last_stats ->> 'total')::numeric else 0 end > 0));

-- ---------------------------------------------------------------------------
-- 4. collector_health_alerts (migration 63 body, 20261227000100_collector_health_geocode.sql)
-- ---------------------------------------------------------------------------
create or replace function public.collector_health_alerts()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  h      jsonb := public.collector_health_snapshot();
  v_day  text := to_char((now() at time zone 'UTC')::date, 'YYYY-MM-DD');
  v_kind text;
  v_cnt  integer;
  v_mod  uuid;
  v_n    integer := 0;
  v_id   uuid;
  v_alerts jsonb := '{}'::jsonb;
  -- Migration 85
  v_week  text := to_char(now() at time zone 'UTC', 'IYYY"-W"IW');
  v_names text;
  v_sig   text;
  v_a     jsonb;
begin
  -- Someone who is no longer a moderator loses unread alerts.
  delete from public.notifications n
   where n.kind = 'collector_alert' and n.read_at is null
     and not exists (select 1 from public.user_roles r where r.user_id = n.user_id and r.role in ('moderator', 'admin'));

  -- Migration 85: each alert is {count, names, key}. names says what is wrong (job ids, or up to
  -- three source names); key is the part of the dedupe key that decides how often it repeats.
  select count(*)::integer, string_agg(j.key, ', ' order by j.key) into v_cnt, v_names
    from jsonb_each(h -> 'jobs') j where (j.value ->> 'overdue')::boolean;
  if v_cnt > 0 then
    v_alerts := v_alerts || jsonb_build_object('jobs_overdue',
      jsonb_build_object('count', v_cnt, 'names', v_names, 'key', v_day));
  end if;

  -- Migration 85: while the ingest job itself is overdue, jobs_overdue already says why nothing
  -- was read, so the list of every source adds nothing.
  v_cnt := jsonb_array_length(h -> 'stale');
  if v_cnt > 0 and not coalesce((h #>> '{jobs,ingest,overdue}')::boolean, false) then
    select string_agg(x.name, ', ' order by x.o) into v_names
      from (select left(coalesce(nullif(s.value ->> 'name', ''), s.value ->> 'slug'), 60) as name, s.o
              from jsonb_array_elements(h -> 'stale') with ordinality s(value, o)
             order by s.o limit 3) x;
    v_alerts := v_alerts || jsonb_build_object('sources_stale',
      jsonb_build_object('count', v_cnt, 'names', v_names, 'key', v_day));
  end if;

  -- Migration 85: an item error, or 7 runs in a row that read nothing (the panel lists a source
  -- from 3). One notice per set of sources and ISO week instead of one a day.
  select count(*)::integer,
         string_agg(x.name, ', ' order by x.o) filter (where x.o <= 3),
         md5(string_agg(x.slug, ',' order by x.slug))
    into v_cnt, v_names, v_sig
    from (select f.value ->> 'slug' as slug,
                 left(coalesce(nullif(f.value ->> 'name', ''), f.value ->> 'slug'), 60) as name,
                 row_number() over (order by (f.value ->> 'streak')::integer desc, f.value ->> 'slug') as o
            from jsonb_array_elements(h -> 'failing') f
           where (f.value ->> 'streak')::integer >= 7 or f.value ->> 'error' = 'item_error') x;
  if v_cnt > 0 then
    v_alerts := v_alerts || jsonb_build_object('sources_failing',
      jsonb_build_object('count', v_cnt, 'names', v_names, 'key', v_week || ':' || left(v_sig, 8)));
  end if;

  if coalesce((h #>> '{gate,expired}')::boolean, false) then
    v_alerts := v_alerts || jsonb_build_object('gate_expired', jsonb_build_object('count', 1, 'key', v_day));
  end if;
  if extract(hour from (now() at time zone 'UTC')) < 12 then
    v_cnt := (select count(*) from jsonb_each(h -> 'budgets') b
               where (b.value ->> 'cap') is not null and (b.value ->> 'used')::int >= (b.value ->> 'cap')::int);
    if v_cnt > 0 then
      v_alerts := v_alerts || jsonb_build_object('budget_spent', jsonb_build_object('count', v_cnt, 'key', v_day));
    end if;
  end if;

  for v_kind, v_a in select a.key, a.value from jsonb_each(v_alerts) a loop
    for v_mod in select distinct r.user_id from public.user_roles r
                   join public.profiles p on p.id = r.user_id and p.status = 'active' and p.deleted_at is null
                  where r.role in ('moderator', 'admin') loop
      v_id := public.enqueue_notification(v_mod, 'collector_alert',
                                          'collector_alert:' || v_kind || ':' || (v_a ->> 'key') || ':' || v_mod::text,
                                          null, null, null, null,
                                          jsonb_strip_nulls(jsonb_build_object('alert', v_kind, 'count', (v_a ->> 'count')::integer,
                                                                               'names', v_a ->> 'names')));
      if v_id is not null then
        v_n := v_n + 1;
      end if;
    end loop;
  end loop;
  return v_n;
end $$;
comment on function public.collector_health_alerts() is
  'Migration 63, 85, pg_cron collector-health-alerts hourly at minute 23: from the health snapshot, the alerts jobs_overdue (names: the job ids), sources_stale (names: up to three sources; not while the ingest job is overdue), sources_failing (an item error or 7 empty runs in a row; names: up to three sources), gate_expired and budget_spent (a daily budget used up before 12:00 UTC), each sent to every active moderator as an in-app collector_alert, payload {alert, count, names}. Dedupe key collector_alert:<alert>:<period>:<moderator>, where the period is the UTC day, or for sources_failing the ISO week and a hash of the failing set. Unread alerts of people who are no longer moderators are deleted. Returns the notices added.';

-- ---------------------------------------------------------------------------
-- 5. ops_health_alerts (migration 77 body, 20270109000100_launch_audit_ops.sql)
-- ---------------------------------------------------------------------------
create or replace function private.ops_http_alert_due(p_total integer, p_failed integer)
returns boolean language sql immutable set search_path = '' as $$
  -- Half of the window, or 10 on their own: one function that fails every time must not hide
  -- behind another that is called often and works.
  select coalesce(p_failed, 0) >= 3
         and (coalesce(p_failed, 0) * 2 >= coalesce(p_total, 0) or coalesce(p_failed, 0) >= 10);
$$;
comment on function private.ops_http_alert_due(integer, integer) is
  'Migration 85, internal: whether failed outbound calls are worth an alert: at least 3 that are at least half of the calls in the window, or 10 whatever the total (pg_net does not keep which function a call was for, so one function that always fails could otherwise hide behind a busy one that works). One to three failures among twenty are retried by the next tick and say nothing.';

create or replace function public.ops_health_alerts()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_day    text := to_char((now() at time zone 'UTC')::date, 'YYYY-MM-DD');
  v_http   integer := 0;
  v_cron   integer := 0;
  v_alerts jsonb := '{}'::jsonb;
  v_kind   text;
  v_n      integer := 0;
  -- Migration 85
  v_total  integer := 0;
  v_top    text;
  v_jobs   text;
  v_a      jsonb;
  v_http_day text;
  v_cron_day text;
begin
  if to_regclass('net._http_response') is not null then
    -- Migration 85: pg_net keeps a response for about 6 hours, so that is the window (the old
    -- "1 day" never saw more). total and the most common failure go into the notice. The UTC day
    -- of the latest failure is the notice's key: the job now runs hourly, and failures from
    -- before midnight must not be announced again after it.
    execute $q$select count(*)::integer,
                      (count(*) filter (where r.timed_out or r.error_msg is not null or r.status_code >= 400))::integer,
                      to_char(max(r.created) filter (where r.timed_out or r.error_msg is not null or r.status_code >= 400)
                                at time zone 'UTC', 'YYYY-MM-DD'),
                      (select x.what
                         from (select case when f.timed_out then 'timeout'
                                           when f.status_code >= 400 then f.status_code::text
                                           else 'error' end as what, count(*) as n
                                 from net._http_response f
                                where f.created > now() - interval '6 hours'
                                  and (f.timed_out or f.error_msg is not null or f.status_code >= 400)
                                group by 1 order by 2 desc, 1 limit 1) x)
                 from net._http_response r
                where r.created > now() - interval '6 hours'$q$ into v_total, v_http, v_http_day, v_top;
  end if;
  if to_regclass('cron.job_run_details') is not null then
    -- Migration 85: and which jobs (their pg_cron names, up to three, most failures first), and
    -- the UTC day of the latest failed run as the key (see above).
    execute $q$select count(*)::integer,
                      to_char(max(d.start_time) at time zone 'UTC', 'YYYY-MM-DD'),
                      (select string_agg(x.jobname, ', ' order by x.n desc, x.jobname)
                         from (select coalesce(j.jobname, 'job ' || d2.jobid) as jobname, count(*) as n
                                 from cron.job_run_details d2 left join cron.job j on j.jobid = d2.jobid
                                where d2.start_time > now() - interval '1 day' and d2.status = 'failed'
                                group by 1 order by 2 desc, 1 limit 3) x)
                 from cron.job_run_details d
                where d.start_time > now() - interval '1 day' and d.status = 'failed'$q$ into v_cron, v_cron_day, v_jobs;
  end if;
  -- Migration 85: was "any failed call".
  if private.ops_http_alert_due(v_total, v_http) then
    v_alerts := v_alerts || jsonb_build_object('http_errors',
      jsonb_build_object('count', v_http, 'total', v_total, 'top', v_top, 'key', v_http_day));
  end if;
  if v_cron > 0 then
    v_alerts := v_alerts || jsonb_build_object('cron_failures',
      jsonb_build_object('count', v_cron, 'names', left(v_jobs, 200), 'key', v_cron_day));
  end if;
  if not exists (select 1 from public.events e
                  where e.status = 'published' and e.starts_at > now() and e.moderation_state is null) then
    v_alerts := v_alerts || jsonb_build_object('no_upcoming_events', jsonb_build_object('count', 1));
  end if;
  for v_kind, v_a in select a.key, a.value from jsonb_each(v_alerts) a loop
    -- key is not part of the notice.
    v_n := v_n + private.notify_moderators('ops_alert', 'ops_alert:' || v_kind || ':' || coalesce(v_a ->> 'key', v_day),
                                           jsonb_strip_nulls(jsonb_build_object('alert', v_kind) || (v_a - 'key')));
  end loop;
  return v_n;
end $$;
comment on function public.ops_health_alerts() is
  'Migration 77, 85, pg_cron ops-health-alerts hourly at minute 17: http_errors when at least 3 pg_net calls of the last 6 hours failed (timeout, error or HTTP 400 and over) and they are at least half of the calls, or when 10 failed (payload count, total, top: timeout, error or the status code); cron_failures for failed pg_cron runs of the last day (payload count, names: up to three job names); no_upcoming_events when no published plan lies ahead. Each goes to every active moderator and admin at most once a UTC day: the day of the latest failure for the first two, so a failure before midnight is not announced again after it. Returns the notices added.';

-- Every hour instead of once a day at 13:17 UTC, so an outage at any hour is inside the 6 hours
-- pg_net remembers. The dedupe key still allows one notice per alert and UTC day (the day of
-- the latest failure).
do $$
begin
  if to_regclass('cron.job') is null then
    raise notice 'pg_cron is not installed; ops-health-alerts not rescheduled';
    return;
  end if;
  if exists (select 1 from cron.job where jobname = 'ops-health-alerts') then
    perform cron.unschedule('ops-health-alerts');
  end if;
  perform cron.schedule('ops-health-alerts', '17 * * * *', 'select public.ops_health_alerts()');
end $$;

-- ---------------------------------------------------------------------------
-- 6. Once: the backlog the old rules left
-- ---------------------------------------------------------------------------
-- Only on the first run (the stamp below is still older than 2.81): the unread notices of the
-- four kinds whose rules changed are marked read. Nothing is deleted; a problem that is still
-- there comes back under the new rules within the hour.
do $$
begin
  if coalesce((select string_to_array(m.value, '.')::int[] from public.meta m where m.key = 'schema_version'),
              array[0, 0]) < array[2, 81] then
    update public.notifications n
       set read_at = now()
     where n.read_at is null
       and ((n.kind = 'collector_alert' and n.payload ->> 'alert' in ('jobs_overdue', 'sources_stale', 'sources_failing'))
            or (n.kind = 'ops_alert' and n.payload ->> 'alert' = 'http_errors'));
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Privileges (explicit) and version stamp (last; never lowers a newer stamp)
-- ---------------------------------------------------------------------------
revoke all on function private.ops_http_alert_due(integer, integer) from public, anon, authenticated;
-- Rebuilt.
revoke all on function public.collector_job_stale_after(text) from public, anon, authenticated;
revoke all on function public.collector_health_snapshot() from public, anon, authenticated;
revoke all on function public.collector_health_alerts() from public, anon, authenticated;
grant execute on function public.collector_health_alerts() to service_role;
revoke all on function public.collector_ingest_events(jsonb, jsonb, boolean, boolean, text, jsonb) from public, anon, authenticated;
grant execute on function public.collector_ingest_events(jsonb, jsonb, boolean, boolean, text, jsonb) to service_role;
revoke all on function public.ops_health_alerts() from public, anon, authenticated;
grant execute on function public.ops_health_alerts() to service_role;

insert into public.meta (key, value) values ('schema_version', '2.81')
  on conflict (key) do update set value = excluded.value, updated_at = now()
  where string_to_array(public.meta.value, '.')::int[] < array[2, 81];
