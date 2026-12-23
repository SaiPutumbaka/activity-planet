-- backup.yml's restore check runs this inside the restore's own transaction, right after
-- data.sql (docs/ops/backup-restore.md runs `select private.restore_repair()` at this place). It
-- measures what the restored copy is open to before the repair, runs the repair, and measures
-- again. Prints three lines that start with APQ: and hold counts and object names only.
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
select 'APQ:before:' || (pg_temp.ap_open() || jsonb_build_object(
         'problems', jsonb_array_length(private.restore_check() -> 'problems')))::text;
select 'APQ:repair:' || (private.restore_repair() - 'saved_at')::text;
select 'APQ:after:' || pg_temp.ap_open()::text;
