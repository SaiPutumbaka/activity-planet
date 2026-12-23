-- backup.yml's restore check runs this inside the restore's own transaction, right after
-- data.sql, where docs/ops/backup-restore.md has its last two lines: private.restore_repair() and
-- public.set_project_url() for the new project. It measures what the restored copy is open to
-- before the repair, runs the repair, measures again, then gives the copy its own address (the
-- psql variable ap_url) and counts the stored image links under the old address and the new one.
-- Prints lines that start with APQ: and hold counts and object names only.
create function pg_temp.ap_open() returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'functions', count(*),
    'anon_functions', count(*) filter (where pg_catalog.has_function_privilege('anon', p.oid, 'execute')),
    'anon_definer', count(*) filter (where p.prosecdef and pg_catalog.has_function_privilege('anon', p.oid, 'execute')),
    'user_functions', count(*) filter (where pg_catalog.has_function_privilege('authenticated', p.oid, 'execute')))
    || (select jsonb_build_object(
          'tables', count(*),
          'anon_read', count(*) filter (where pg_catalog.has_table_privilege('anon', c.oid, 'select')),
          'anon_write', count(*) filter (where pg_catalog.has_table_privilege('anon', c.oid, 'insert, update, delete')),
          'user_write', count(*) filter (where pg_catalog.has_table_privilege('authenticated', c.oid, 'insert, update, delete')))
          from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
         where n.nspname = 'public' and c.relkind in ('r', 'p', 'v'))
    from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public';
$$;
-- Stored image links under an address: in the three columns the database guards (they must all
-- move or be cleared), and in the three it does not (a refused image's link stays).
create function pg_temp.ap_links(p_under text) returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'guarded', (select count(*)
                  from (select avatar_url as u from public.profiles
                        union all select cover_url from public.events
                        union all select cover_url from public.event_series) l
                 where left(l.u, char_length(p_under) + 1) = p_under || '/'),
    'others', (select count(*)
                 from (select cover_url as u from public.hubs
                       union all select cover_url from public.hub_chapters
                       union all select url from public.coach_photos) l
                where left(l.u, char_length(p_under) + 1) = p_under || '/'));
$$;
select 'APQ:before:' || (pg_temp.ap_open() || jsonb_build_object(
         'problems', jsonb_array_length(private.restore_check() -> 'problems')))::text;
select 'APQ:repair:' || (private.restore_repair() - 'saved_at')::text;
select 'APQ:after:' || pg_temp.ap_open()::text;
select coalesce(public.project_url(), '') as ap_old \gset
select 'APQ:links_old:' || pg_temp.ap_links(:'ap_old')::text;
select 'APQ:moved:' || public.set_project_url(:'ap_url')::text;
select 'APQ:links_left:' || pg_temp.ap_links(:'ap_old')::text;
select 'APQ:links_new:' || pg_temp.ap_links(:'ap_url')::text;
