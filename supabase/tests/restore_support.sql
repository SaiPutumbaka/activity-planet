-- ============================================================================
-- Staging check for migration 20270120000100_restore_support.sql (migration 87),
-- what a restore needs and a dump does not hold. One transaction, rolled back
-- at the end. It does to this database what a restore into a new project does:
-- it gives the client roles everything a new project grants by default on
-- public, drops the triggers and policies the migrations made in the auth,
-- storage and realtime schemas, deletes the generated vault secrets, removes
-- the scheduled jobs and empties the migration history, then runs
-- private.restore_repair() and compares the catalogs with what they held
-- before. Nothing leaves the transaction: the grants, the drops, the new
-- secrets, the jobs and the address change of section 7 are all undone by the
-- rollback (pg_net only sends what is committed, and pg_cron only hears of a
-- change to its jobs when it is committed), and no other session ever sees
-- them. Secret values are compared as hashes inside DO
-- blocks and never printed. Asserts in DO blocks that raise on failure. Prints
-- pass/fail lines only.
--
--   1 Static: version; no client role (and not the service role) may run the
--     new functions, the five rebuilt ones, set_project_url or read
--     private.restore_extras; the nightly schedule.
--   2 A healthy database: the row equals what the catalogs hold and lists the
--     sign-up triggers and the storage and realtime policies, every name with
--     its schema, the privileges of every table, column and function, and
--     every scheduled job; the check passes; the repair changes nothing.
--   3 The round trip: with a new project's default grants back, the objects,
--     the secrets, the jobs and the history gone, the database counts as an
--     unrepaired copy, the row is not rewritten and the check names what is
--     wrong; the repair brings back exactly what was there (privileges,
--     policies, triggers and jobs compared field by field), nine new secrets
--     and the history; a job saved as switched off comes back switched off; a
--     second run does nothing. The repaired copy is marked: its row is not
--     rewritten either (not years later, and not by a call without the word
--     true), so a table fewer than saved stays a problem and keeps the copy
--     from becoming production, until a person accepts the copy as it is (the
--     row is rewritten, the mark stays). Before the repair that word rewrites
--     nothing.
--   4 What exists is left alone: a policy with the saved name and another
--     definition is not replaced, nor a job with another schedule; with one
--     secret gone, that one is made and the other eight keep their values;
--     with one of the nine left the database is not unrepaired; with all nine
--     gone and nothing else amiss the nine are made and the database is not
--     marked as a restored copy; with all nine gone and one thing more that a
--     restore leaves behind (a policy, a trigger, a privilege, a job, a
--     recorded migration) it is, whichever that thing is; a history that
--     cannot be written is reported, stops nothing else and marks nothing;
--     secrets the vault refuses are named, stop nothing else and do not decide
--     the mark either way.
--   5 An object that cannot be made, privileges that cannot be set and a job
--     that cannot be scheduled are named, kept as pending and tried again on
--     the next run; while one is pending the row is not rewritten, with or
--     without the word true; an object whose table is not here is one of
--     them, and the check names it as a problem; a copy whose first repair
--     leaves such an object waiting is marked all the same, and stays marked
--     once the object is made; so is a copy whose only restore work is a job
--     that cannot be scheduled, a privilege that cannot be given or a policy
--     whose statement fails.
--   6 Lists that must follow the code: every *_secret a function reads from
--     the vault is one the repair makes; the image columns set_project_url
--     moves are exactly the ones with the image guard's trigger.
--   7 Image links move with the address: links under the old address move to
--     the new one and back unchanged (a hub cover whatever its path); a blocked
--     image's link is cleared, not moved; a bad address is refused; the same
--     address again moves nothing.
--   8 Which project is production: one row of meta names it and no function
--     does; the functions that asked by name follow the row; a malformed or
--     missing name is no production; become_production takes only this
--     project's own name, a hosted address and a database the check passes
--     (its refusal counts the problems and holds the first 300 characters of
--     their list), and after it this database acts as production and the
--     check says so;
--     success releases a restored copy's row, also when the row of meta
--     named this project before. (A refused call is rolled back as a
--     statement, so no test can see what it wrote first.)
-- ============================================================================
begin;

create temp table rs_lines (n serial, line text);
create temp table rs_state (k text primary key, v jsonb);
create temp table rs_secrets (stage text, name text, h text);

-- The catalogs' own account of the covered objects (never the statements the row holds).
create function pg_temp.fp() returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'policies', (select coalesce(jsonb_agg(jsonb_build_array(n.nspname, c.relname, p.polname, p.polcmd::text, p.polpermissive,
                          (select coalesce(jsonb_agg(r.rolname order by r.rolname), '["public"]'::jsonb)
                             from pg_catalog.pg_roles r where r.oid = any (p.polroles)),
                          pg_catalog.pg_get_expr(p.polqual, p.polrelid),
                          pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid))
                        order by n.nspname, c.relname, p.polname), '[]'::jsonb)
                   from pg_catalog.pg_policy p
                   join pg_catalog.pg_class c on c.oid = p.polrelid
                   join pg_catalog.pg_namespace n on n.oid = c.relnamespace
                  where n.nspname in ('auth', 'storage', 'realtime')),
    'triggers', (select coalesce(jsonb_agg(jsonb_build_array(n.nspname, c.relname, t.tgname, t.tgenabled::text,
                          pg_catalog.pg_get_triggerdef(t.oid))
                        order by n.nspname, c.relname, t.tgname), '[]'::jsonb)
                   from pg_catalog.pg_trigger t
                   join pg_catalog.pg_class c on c.oid = t.tgrelid
                   join pg_catalog.pg_namespace n on n.oid = c.relnamespace
                   join pg_catalog.pg_proc f on f.oid = t.tgfoid
                   join pg_catalog.pg_namespace fn on fn.oid = f.pronamespace
                  where not t.tgisinternal and n.nspname in ('auth', 'storage', 'realtime')
                    and fn.nspname in ('public', 'private')));
$$;

-- The catalogs' own account of the privileges, one row for each object: every grantee (the
-- owner too), privilege and grant option, read with aclexplode. Not what the row holds.
create function pg_temp.acl_objects() returns table (k text, ident text, acl jsonb) language sql stable set search_path = '' as $$
  with me as (select c.relowner as oid from pg_catalog.pg_class c where c.oid = 'public.meta'::regclass),
  o as (
    select 'n' as k, n.nspname::text as ident, coalesce(n.nspacl, pg_catalog.acldefault('n', n.nspowner)) as acl
      from pg_catalog.pg_namespace n where n.nspname in ('public', 'private')
    union all
    select case when c.relkind = 'S' then 'S' else 'r' end, format('%I.%I', n.nspname, c.relname),
           coalesce(c.relacl, pg_catalog.acldefault(case when c.relkind = 'S' then 's' else 'r' end::"char", c.relowner))
      from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where n.nspname in ('public', 'private') and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
       and not exists (select 1 from pg_catalog.pg_depend d
                        where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
    union all
    select 'c', format('%I.%I.%I', n.nspname, c.relname, a.attname), a.attacl
      from pg_catalog.pg_attribute a join pg_catalog.pg_class c on c.oid = a.attrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where n.nspname in ('public', 'private') and a.attacl is not null and a.attnum > 0 and not a.attisdropped
    union all
    select 'f', p.oid::regprocedure::text, coalesce(p.proacl, pg_catalog.acldefault('f', p.proowner))
      from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
     where n.nspname in ('public', 'private')
       and not exists (select 1 from pg_catalog.pg_depend d
                        where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
    union all
    select 'd', coalesce(n.nspname, '') || ' ' || d.defaclobjtype::text, d.defaclacl
      from pg_catalog.pg_default_acl d left join pg_catalog.pg_namespace n on n.oid = d.defaclnamespace
     where d.defaclrole = (select oid from me) and (d.defaclnamespace = 0 or n.nspname in ('public', 'private')))
  select o.k, o.ident,
         coalesce((select jsonb_agg(distinct jsonb_build_array(
                             case when x.grantee = 0 then 'PUBLIC' else pg_catalog.pg_get_userbyid(x.grantee)::text end,
                             x.privilege_type, x.is_grantable))
                     from pg_catalog.aclexplode(o.acl) x), '[]'::jsonb)
    from o;
$$;
create temp table rs_acl (stage text, k text, ident text, acl jsonb);
-- The objects whose privileges differ between two stages (an object in one stage only counts,
-- unless it has no privileges there: a default that was never set).
create function pg_temp.acl_changed(p_a text, p_b text) returns integer language sql as $$
  select count(*)::int
    from (select * from rs_acl where stage = p_a) a
    full join (select * from rs_acl where stage = p_b) b on b.k = a.k and b.ident = a.ident
   where coalesce(a.acl, '[]'::jsonb) <> coalesce(b.acl, '[]'::jsonb);
$$;

-- pg_cron's own account of its jobs. Without the ids a job scheduled again equals the one it
-- replaces; with them, nothing may have been scheduled again.
create function pg_temp.jobs(p_ids boolean) returns jsonb language plpgsql stable as $$
declare
  v jsonb := '[]'::jsonb;
begin
  if to_regclass('cron.job') is not null then
    select coalesce(jsonb_agg(jsonb_build_array(j.jobname, j.schedule, j.command, j.active, j.username, j.database,
                                                case when p_ids then j.jobid end)
                              order by j.jobname, j.username, j.schedule, j.command, j.jobid), '[]'::jsonb)
      into v from cron.job j;
  end if;
  return v;
end $$;
create function pg_temp.has_problem(p_check jsonb, p_like text) returns boolean language sql as $$
  select exists (select 1 from jsonb_array_elements_text(p_check -> 'problems') x where x like p_like);
$$;

-- A number or a true/false of a result. A key that is missing fails here: read as null it
-- would pass every comparison below without a word.
create function pg_temp.n(p jsonb, p_key text) returns integer language plpgsql as $$
begin
  if p is null or jsonb_typeof(p -> p_key) is distinct from 'number' then
    raise exception 'FAIL the result has no number %: %', p_key, p;
  end if;
  return (p ->> p_key)::integer;
end $$;
create function pg_temp.b(p jsonb, p_key text) returns boolean language plpgsql as $$
begin
  if p is null or jsonb_typeof(p -> p_key) is distinct from 'boolean' then
    raise exception 'FAIL the result has no true or false %: %', p_key, p;
  end if;
  return (p ->> p_key)::boolean;
end $$;

-- Fixtures for section 7, made while the sign-up trigger is still here.
do $$
declare
  u1 uuid := gen_random_uuid();
  u2 uuid := gen_random_uuid();
  v_tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
begin
  insert into auth.users (id, instance_id, aud, role, email, created_at, updated_at)
  select u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'rs-' || substr(u::text, 1, 8) || '-' || v_tag || '@example.com', now(), now()
    from unnest(array[u1, u2]) as u;
  update public.profile_private set birth_date = date '1990-05-05' where user_id in (u1, u2);
  update public.profiles set onboarding_completed_at = now(), guidelines_accepted_at = now(), first_name = 'Tester'
   where id in (u1, u2);
  if (select count(*) from public.profiles where id in (u1, u2)) <> 2 then
    raise exception 'setup: the sign-up trigger made no profiles';
  end if;
  perform set_config('t.u1', u1::text, true);
  perform set_config('t.u2', u2::text, true);
end $$;

-- ---------------------------------------------------------------------------
-- 1. Static
-- ---------------------------------------------------------------------------
do $$
declare
  v_fn   text;
  v_role text;
begin
  if (select string_to_array(value, '.')::int[] from public.meta where key = 'schema_version') < array[2, 83] then
    raise exception 'FAIL 1 schema_version is older than 2.83';
  end if;
  foreach v_fn in array array[
    'private.restore_extras_scan()', 'private.restore_counts()', 'private.restore_generated_secrets()',
    'private.restore_acl(aclitem[], oid)', 'private.restore_acl_now(text, text, text)', 'private.restore_acl_scan()',
    'private.restore_acl_statements(text, text, text, jsonb, jsonb)',
    'private.restore_is_unrepaired()', 'private.restore_extras_refresh(boolean)', 'private.restore_repair()',
    'private.restore_check()', 'private.moved_image_url(text, text, text, boolean)', 'public.set_project_url(text)',
    'public.clear_foreign_image_urls()', 'private.is_production()', 'private.become_production(text)',
    'private.ops_github_dispatch(text, text, jsonb)', 'private.ops_job_start(text)',
    'public.collector_first_night_dispatch()', 'private.ops_uptime_check()', 'private.ops_starts_status()'] loop
    foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
      if has_function_privilege(v_role, v_fn, 'execute') then
        raise exception 'FAIL 1 % may run %', v_role, v_fn;
      end if;
    end loop;
    if exists (select 1 from pg_proc p, aclexplode(p.proacl) a
                where p.oid = v_fn::regprocedure and a.grantee = 0 and a.privilege_type = 'EXECUTE') then
      raise exception 'FAIL 1 everyone may run %', v_fn;
    end if;
    if not exists (select 1 from pg_proc p where p.oid = v_fn::regprocedure
                      and 'search_path=""' = any (coalesce(p.proconfig, '{}'))) then
      raise exception 'FAIL 1 % has no empty search_path', v_fn;
    end if;
  end loop;
  -- The private ones run with the caller's rights: only the migration owner has any there.
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'private' and p.proname like 'restore\_%' and p.prosecdef) then
    raise exception 'FAIL 1 a restore function runs with its owner''s rights';
  end if;
  if not (select c.relrowsecurity from pg_class c where c.oid = 'private.restore_extras'::regclass)
     or has_table_privilege('anon', 'private.restore_extras', 'select')
     or has_table_privilege('authenticated', 'private.restore_extras', 'select')
     or has_table_privilege('authenticated', 'private.restore_extras', 'update')
     or has_table_privilege('service_role', 'private.restore_extras', 'select')
     or has_table_privilege('service_role', 'private.restore_extras', 'update') then
    raise exception 'FAIL 1 private.restore_extras is open to a client role';
  end if;
  if to_regclass('cron.job') is not null
     and (select count(*) from cron.job j
           where j.jobname = 'restore-extras-refresh' and j.schedule = '33 3 * * *' and j.active
             and j.command = 'select private.restore_extras_refresh()') <> 1 then
    raise exception 'FAIL 1 the nightly refresh is not scheduled as the migration sets it';
  end if;
  insert into rs_lines (line) values ('1 static: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 2. A healthy database
-- ---------------------------------------------------------------------------
do $$
declare
  v_r    jsonb;
  v_row  private.restore_extras%rowtype;
  v_fp   jsonb := pg_temp.fp();
  v_sql  text;
  v_n    integer;
  v_jobs jsonb;
begin
  -- One job is switched off for the whole test, so that the row, the round trip and the check
  -- all meet a job that is not on (every job the migrations schedule is on).
  if to_regclass('cron.job') is not null then
    perform cron.alter_job(j.jobid, active := false)
       from (select c.jobid from cron.job c
              where c.username = current_user and c.jobname <> 'restore-extras-refresh'
              order by c.jobname limit 1) j;
    if (select count(*) from cron.job c where not c.active) <> 1 then
      raise exception 'setup: exactly one job should be switched off now';
    end if;
  end if;
  v_jobs := pg_temp.jobs(true);
  -- The row is emptied first: everything it holds below is what this refresh wrote.
  update private.restore_extras
     set made_at = now() - interval '1 day', objects = '[]'::jsonb, acls = '[]'::jsonb, jobs = '[]'::jsonb,
         migrations = '[]'::jsonb, expect = '{}'::jsonb
   where id = 1;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not false then
    raise exception 'FAIL 2 the row was not rewritten on a healthy database: %', v_r;
  end if;
  select * into v_row from private.restore_extras where id = 1;
  if v_row.made_at is distinct from now() then
    raise exception 'FAIL 2 the row does not say when it was written';
  end if;
  if v_row.objects is distinct from private.restore_extras_scan() or jsonb_array_length(v_row.objects) <> pg_temp.n(v_r, 'objects') then
    raise exception 'FAIL 2 the row does not hold what the catalogs hold';
  end if;
  if v_row.expect is distinct from private.restore_counts() or jsonb_array_length(v_row.pending) is distinct from 0 then
    raise exception 'FAIL 2 the saved counts differ from the counts now, or something is pending';
  end if;
  -- The privileges: the row holds what a scan gives now, one entry for every object the
  -- catalogs' own account has (and the twelve default privileges, set or not).
  insert into rs_acl select 'before', a.k, a.ident, a.acl from pg_temp.acl_objects() a;
  if v_row.acls is distinct from private.restore_acl_scan() or jsonb_array_length(v_row.acls) <> pg_temp.n(v_r, 'privileges') then
    raise exception 'FAIL 2 the row does not hold the privileges the catalogs hold';
  end if;
  if (select count(*) from jsonb_array_elements(v_row.acls) a where a ->> 'k' <> 'd')
       <> (select count(*) from rs_acl where stage = 'before' and k <> 'd')
     or (select count(*) from jsonb_array_elements(v_row.acls) a where a ->> 'k' = 'd') <> 12
     or exists (select 1 from rs_acl b where b.stage = 'before' and b.k <> 'd'
                 and not exists (select 1 from jsonb_array_elements(v_row.acls) a
                                  where a ->> 'k' = b.k
                                    and (a ->> 'o') || coalesce('.' || quote_ident(a ->> 'c'), '') = b.ident)) then
    raise exception 'FAIL 2 the row and the catalogs count different objects with privileges';
  end if;
  -- What every database built by the migrations has: nobody but the owner may run the
  -- functions of this migration, no client role holds anything on its table, and what the
  -- migration owner creates in public is not given to anon or authenticated (migration 2).
  if (select a -> 'a' from jsonb_array_elements(v_row.acls) a where a ->> 'k' = 'f' and a ->> 'o' = 'public.set_project_url(text)')
       is distinct from '{}'::jsonb
     or (select a -> 'a' from jsonb_array_elements(v_row.acls) a where a ->> 'k' = 'f' and a ->> 'o' = 'private.restore_repair()')
       is distinct from '{}'::jsonb
     or (select a -> 'a' from jsonb_array_elements(v_row.acls) a where a ->> 'k' = 'r' and a ->> 'o' = 'private.restore_extras')
       is distinct from '{}'::jsonb
     or exists (select 1 from jsonb_array_elements(v_row.acls) a
                 where a ->> 'k' = 'd' and a ->> 'o' = 'public' and ((a -> 'a') ? 'anon' or (a -> 'a') ? 'authenticated' or (a -> 'a') ? 'PUBLIC'))
     or not exists (select 1 from jsonb_array_elements(v_row.acls) a
                     where a ->> 'k' = 'n' and a ->> 'o' = 'public' and (a -> 'a' ->> 'authenticated') = 'USAGE') then
    raise exception 'FAIL 2 the privileges in the row are not what the migrations set';
  end if;
  -- The scheduled jobs: the row holds each job of the migration owner by name, with its
  -- schedule, command and state; pg_cron's own table is the other account. And every job this
  -- database has is one the row can carry: the migration owner's, with a name.
  if to_regclass('cron.job') is not null then
    if (select coalesce(jsonb_agg(jsonb_build_array(x ->> 'name', x ->> 'schedule', x ->> 'command', (x ->> 'active')::boolean)
                                  order by x ->> 'name'), '[]'::jsonb)
          from jsonb_array_elements(v_row.jobs) x)
         is distinct from
       (select coalesce(jsonb_agg(jsonb_build_array(j.jobname, j.schedule, j.command, j.active) order by j.jobname), '[]'::jsonb)
          from cron.job j
         where j.jobname is not null
           and j.username = (select pg_get_userbyid(c.relowner) from pg_class c where c.oid = 'public.meta'::regclass))
       or jsonb_array_length(v_row.jobs) <> pg_temp.n(v_r, 'jobs')
       or not exists (select 1 from jsonb_array_elements(v_row.jobs) x
                       where x ->> 'name' = 'restore-extras-refresh' and x ->> 'schedule' = '33 3 * * *'
                         and x ->> 'command' = 'select private.restore_extras_refresh()' and x ->> 'active' = 'true') then
      raise exception 'FAIL 2 the row does not hold the scheduled jobs pg_cron has';
    end if;
    if jsonb_array_length(v_row.jobs) <> (select count(*) from cron.job) then
      raise exception 'FAIL 2 % of the % scheduled jobs are not the migration owner''s or have no name: a backup cannot carry them',
        (select count(*) from cron.job) - jsonb_array_length(v_row.jobs), (select count(*) from cron.job);
    end if;
  end if;
  -- As many entries as the catalogs' own account has, of each kind.
  if (select count(*) from jsonb_array_elements(v_row.objects) o where o ->> 'kind' = 'policy')
       <> jsonb_array_length(v_fp -> 'policies')
     or (select count(*) from jsonb_array_elements(v_row.objects) o where o ->> 'kind' = 'trigger')
       <> jsonb_array_length(v_fp -> 'triggers') then
    raise exception 'FAIL 2 the row and the catalogs count different objects';
  end if;
  -- What every database built by the migrations has there.
  select o ->> 'sql' into v_sql from jsonb_array_elements(v_row.objects) o
   where o ->> 'kind' = 'trigger' and o ->> 'schema' = 'auth' and o ->> 'table' = 'users'
     and o ->> 'name' = 'on_auth_user_created';
  if v_sql is null or v_sql !~ '^CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth\.users FOR EACH ROW EXECUTE FUNCTION public\.handle_new_user\(\)$' then
    raise exception 'FAIL 2 the sign-up trigger is not in the row as expected';
  end if;
  if not exists (select 1 from jsonb_array_elements(v_row.objects) o
                  where o ->> 'kind' = 'trigger' and o ->> 'name' = 'on_auth_user_email_changed'
                    and o ->> 'sql' like '% ON auth.users %EXECUTE FUNCTION public.handle_user_email_change()') then
    raise exception 'FAIL 2 the email change trigger is not in the row';
  end if;
  select o ->> 'sql' into v_sql from jsonb_array_elements(v_row.objects) o
   where o ->> 'kind' = 'policy' and o ->> 'schema' = 'storage' and o ->> 'table' = 'objects'
     and o ->> 'name' = 'avatars_insert_own_folder';
  if v_sql is null
     or v_sql not like 'create policy avatars_insert_own_folder on storage.objects as permissive for insert to authenticated with check (%' then
    raise exception 'FAIL 2 the avatars insert policy is not in the row as expected';
  end if;
  select count(*) into v_n from jsonb_array_elements(v_row.objects) o
   where o ->> 'kind' = 'policy' and o ->> 'schema' = 'storage' and o ->> 'table' = 'objects';
  if v_n < 10 then
    raise exception 'FAIL 2 only % storage policies are in the row', v_n;
  end if;
  if not exists (select 1 from jsonb_array_elements(v_row.objects) o
                  where o ->> 'kind' = 'policy' and o ->> 'schema' = 'realtime' and o ->> 'table' = 'messages'
                    and o ->> 'name' = 'chat_topics_read')
     or not exists (select 1 from jsonb_array_elements(v_row.objects) o
                     where o ->> 'kind' = 'policy' and o ->> 'name' = 'chat_images_insert') then
    raise exception 'FAIL 2 the chat policies are not in the row';
  end if;
  -- Every function a statement calls is named with its schema: no bare uid() or is_moderator().
  if exists (select 1 from jsonb_array_elements(v_row.objects) o
              where o ->> 'sql' ~ '(^|[^.a-z_])(uid|role|jwt|foldername|is_moderator|handle_new_user)\(') then
    raise exception 'FAIL 2 a statement in the row calls a function without its schema';
  end if;
  -- The history as the CLI keeps it.
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select count(*) from supabase_migrations.schema_migrations' into v_n;
    if v_n = 0 or jsonb_array_length(v_row.migrations) <> v_n or pg_temp.n(v_r, 'migrations') <> v_n then
      raise exception 'FAIL 2 the row lists % migrations, the history has %', jsonb_array_length(v_row.migrations), v_n;
    end if;
  end if;
  if private.restore_is_unrepaired() then
    raise exception 'FAIL 2 a healthy database counts as an unrepaired copy';
  end if;
  v_r := private.restore_check();
  if pg_temp.b(v_r, 'ok') is not true or jsonb_array_length(v_r -> 'problems') <> 0
     or pg_temp.b(v_r, 'unrepaired') or pg_temp.n(v_r, 'pending') <> 0 then
    raise exception 'FAIL 2 the check finds problems on a healthy database: %', v_r -> 'problems';
  end if;
  if not exists (select 1 from jsonb_array_elements_text(v_r -> 'notes') x where x like 'this database calls itself %') then
    raise exception 'FAIL 2 the check does not say which address the database has';
  end if;

  insert into rs_secrets select 'before', d.name, md5(d.decrypted_secret) from vault.decrypted_secrets d
   where d.name in (select g.name from private.restore_generated_secrets() g);
  if (select count(*) from rs_secrets where stage = 'before') <> 9 then
    raise exception 'FAIL 2 this database has % of the nine generated secrets', (select count(*) from rs_secrets);
  end if;
  v_r := private.restore_repair();
  if pg_temp.b(v_r, 'restored_copy') or pg_temp.n(v_r, 'policies_made') <> 0 or pg_temp.n(v_r, 'triggers_made') <> 0
     or pg_temp.n(v_r, 'privileges_set') <> 0 or pg_temp.n(v_r, 'privileges_not_here') <> 0
     or pg_temp.n(v_r, 'tables_missing') <> 0 or jsonb_array_length(v_r -> 'not_made') <> 0
     or pg_temp.n(v_r, 'secrets_made') <> 0 or jsonb_array_length(v_r -> 'secrets_failed') <> 0
     or pg_temp.n(v_r, 'migrations_recorded') <> 0 or v_r ->> 'history_error' is not null
     or pg_temp.n(v_r, 'jobs_made') <> 0 or pg_temp.jobs(true) <> v_jobs then
    raise exception 'FAIL 2 the repair changed a healthy database: %', v_r - 'saved_at';
  end if;
  insert into rs_acl select 'healthy', a.k, a.ident, a.acl from pg_temp.acl_objects() a;
  if pg_temp.acl_changed('before', 'healthy') <> 0 then
    raise exception 'FAIL 2 the repair changed privileges on a healthy database';
  end if;
  if pg_temp.fp() <> v_fp
     or exists (select 1 from rs_secrets b
                 where not exists (select 1 from vault.decrypted_secrets d
                                    where d.name = b.name and md5(d.decrypted_secret) = b.h)) then
    raise exception 'FAIL 2 the repair touched an object or a secret of a healthy database';
  end if;
  -- A count lower than the row saved is a problem, a higher one only a note; a lost extension is a problem.
  update private.restore_extras
     set expect = expect || jsonb_build_object('tables', (expect ->> 'tables')::int + 1,
                                               'functions', (expect ->> 'functions')::int - 1,
                                               'extensions', (expect -> 'extensions') || '["rs_no_such_extension"]'::jsonb)
   where id = 1;
  v_r := private.restore_check();
  if pg_temp.b(v_r, 'ok') is not false or jsonb_array_length(v_r -> 'problems') <> 2
     or not pg_temp.has_problem(v_r, format('tables: %s here, %s saved', (v_row.expect ->> 'tables')::int, (v_row.expect ->> 'tables')::int + 1))
     or not pg_temp.has_problem(v_r, 'missing extension rs_no_such_extension')
     or not exists (select 1 from jsonb_array_elements_text(v_r -> 'notes') x
                     where x = format('functions: %s here, %s saved', (v_row.expect ->> 'functions')::int, (v_row.expect ->> 'functions')::int - 1)) then
    raise exception 'FAIL 2 the check does not tell a lower count from a higher one: %', v_r -> 'problems';
  end if;
  update private.restore_extras set expect = v_row.expect where id = 1;
  insert into rs_state values ('fp', v_fp), ('counts', private.restore_counts()), ('objects', v_row.objects),
                              ('migrations', v_row.migrations), ('acls', v_row.acls), ('jobs', v_row.jobs);
  insert into rs_lines (line) values ('2 a healthy database: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 3. The round trip
-- ---------------------------------------------------------------------------
do $$
declare
  v_objects jsonb := (select v from rs_state where k = 'objects');
  v_migs    jsonb := (select v from rs_state where k = 'migrations');
  v_fp      jsonb := (select v from rs_state where k = 'fp');
  v_o       jsonb;
  v_r       jsonb;
  n_pol     integer;
  n_trg     integer;
  n_hist    integer := 0;
  n_jobs    integer := 0;
  n_acl     integer;
  v_made    timestamptz;
  v_mark    timestamptz;
  v_kind    text;
  v_c       jsonb;
  v_jobs    jsonb := pg_temp.jobs(false);
  v_name    text;
  v_id      bigint;
begin
  select count(*) filter (where o ->> 'kind' = 'policy'), count(*) filter (where o ->> 'kind' = 'trigger')
    into n_pol, n_trg from jsonb_array_elements(v_objects) o;
  -- (The row's time is put a day back first, as section 2 does: all of this is one transaction
  -- with one clock, and a row written again at that time could not be told from one left alone.)
  update private.restore_extras set made_at = made_at - interval '1 day' where id = 1 returning made_at into v_made;

  -- What a restore into a new project does to the privileges: everything in public is created
  -- again under the new project's defaults, which give the three client roles all of it, and
  -- the dump holds no REVOKE for them.
  foreach v_kind in array array['tables', 'functions', 'sequences'] loop
    execute format('grant all on all %s in schema public to anon, authenticated, service_role', v_kind);
    execute format('alter default privileges for role %I in schema public grant all on %s to anon, authenticated, service_role',
                   (select pg_get_userbyid(c.relowner) from pg_class c where c.oid = 'public.meta'::regclass), v_kind);
  end loop;
  -- (And the other way, which no restore does but a repair must also undo: a saved grant gone.)
  select a into v_c from jsonb_array_elements((select v from rs_state where k = 'acls')) a
   where a ->> 'k' = 'c' and (a -> 'a') ? 'authenticated' order by a ->> 'o', a ->> 'c' limit 1;
  if v_c is null then raise exception 'setup: no column with a grant of its own'; end if;
  execute format('revoke all (%I) on table %s from authenticated', v_c ->> 'c', to_regclass(v_c ->> 'o'));
  execute 'revoke usage on schema private from authenticated';
  -- (And a privilege that is saved, now held with the right to pass it on.)
  execute 'grant usage on schema private to service_role with grant option';
  insert into rs_acl select 'open', a.k, a.ident, a.acl from pg_temp.acl_objects() a;
  n_acl := pg_temp.acl_changed('before', 'open');
  if n_acl < 10 or not has_function_privilege('anon', 'public.set_project_url(text)', 'execute')
     or not has_table_privilege('anon', 'public.profiles', 'delete') then
    raise exception 'setup: the default grants did not come back (% objects changed)', n_acl;
  end if;

  -- What a restore into a new project leaves out.
  for v_o in select x.value from jsonb_array_elements(v_objects) x loop
    execute format('drop %s %I on %I.%I', v_o ->> 'kind', v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');
  end loop;
  delete from vault.secrets s where s.name in (select g.name from private.restore_generated_secrets() g);
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'delete from supabase_migrations.schema_migrations';
    n_hist := jsonb_array_length(v_migs);
  end if;
  if jsonb_array_length(pg_temp.fp() -> 'policies') <> 0 or jsonb_array_length(pg_temp.fp() -> 'triggers') <> 0 then
    raise exception 'FAIL 3 setup: the objects are still here';
  end if;
  -- (The scheduled jobs too: a dump has no row of cron.job.)
  if to_regclass('cron.job') is not null then
    select count(*) into n_jobs from cron.job j where j.username = current_user and j.jobname is not null;
    perform cron.unschedule(j.jobname) from cron.job j where j.username = current_user and j.jobname is not null;
    if n_jobs = 0 or exists (select 1 from cron.job) then
      raise exception 'FAIL 3 setup: the scheduled jobs are still here (% were the caller''s)', n_jobs;
    end if;
  end if;

  if not private.restore_is_unrepaired() then
    raise exception 'FAIL 3 a copy without the generated secrets does not count as unrepaired';
  end if;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'not_repaired'
     or (select objects from private.restore_extras where id = 1) is distinct from v_objects
     or (select acls from private.restore_extras where id = 1) is distinct from (select v from rs_state where k = 'acls')
     or (select jobs from private.restore_extras where id = 1) is distinct from (select v from rs_state where k = 'jobs')
     or (select made_at from private.restore_extras where id = 1) is distinct from v_made then
    raise exception 'FAIL 3 the row was rewritten on an unrepaired copy: %', v_r;
  end if;
  -- Nor by the form a person accepts a copy with: before the repair there is nothing to accept.
  v_r := private.restore_extras_refresh(true);
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'not_repaired'
     or (select objects from private.restore_extras where id = 1) is distinct from v_objects
     or (select made_at from private.restore_extras where id = 1) is distinct from v_made then
    raise exception 'FAIL 3 the accepting form rewrote the row of an unrepaired copy: %', v_r;
  end if;
  v_r := private.restore_check();
  if pg_temp.b(v_r, 'ok') is not false or pg_temp.b(v_r, 'unrepaired') is not true
     or not pg_temp.has_problem(v_r, format('privileges differ from the saved ones on %s objects (%%', n_acl))
     or not pg_temp.has_problem(v_r, 'missing trigger on_auth_user_created on auth.users')
     or not pg_temp.has_problem(v_r, 'missing policy avatars_insert_own_folder on storage.objects')
     or not pg_temp.has_problem(v_r, 'missing policy chat_topics_read on realtime.messages')
     or not pg_temp.has_problem(v_r, 'missing or unreadable vault secret collector_secret')
     or (select count(*) from jsonb_array_elements_text(v_r -> 'problems') x where x like 'missing or unreadable vault secret %') <> 9
     or (select count(*) from jsonb_array_elements_text(v_r -> 'problems') x where x like 'missing policy %') <> n_pol
     or (select count(*) from jsonb_array_elements_text(v_r -> 'problems') x where x like 'missing trigger %') <> n_trg then
    raise exception 'FAIL 3 the check does not name what is missing';
  end if;
  if n_hist > 0 and not pg_temp.has_problem(v_r, n_hist || ' saved migration versions are not recorded here') then
    raise exception 'FAIL 3 the check does not count the unrecorded migrations';
  end if;
  if n_jobs > 0 and (not pg_temp.has_problem(v_r, format('%s scheduled jobs are missing or differ from the saved ones (%%', n_jobs))
                     or not pg_temp.has_problem(v_r, format('cron\_jobs: 0 here, %s saved', n_jobs))) then
    raise exception 'FAIL 3 the check does not count the jobs that are not scheduled: %', v_r -> 'problems';
  end if;

  v_r := private.restore_repair();
  if pg_temp.b(v_r, 'restored_copy') is not true
     or pg_temp.n(v_r, 'privileges_set') < n_acl or pg_temp.n(v_r, 'privileges_not_here') <> 0
     or pg_temp.n(v_r, 'policies_made') <> n_pol or pg_temp.n(v_r, 'triggers_made') <> n_trg
     or pg_temp.n(v_r, 'tables_missing') <> 0 or jsonb_array_length(v_r -> 'not_made') <> 0
     or pg_temp.n(v_r, 'secrets_made') <> 9 or jsonb_array_length(v_r -> 'secrets_failed') <> 0
     or pg_temp.n(v_r, 'migrations_recorded') <> n_hist or v_r ->> 'history_error' is not null
     or pg_temp.n(v_r, 'jobs_made') <> n_jobs or pg_temp.n(v_r, 'cron_jobs') is distinct from nullif(n_jobs, 0) then
    raise exception 'FAIL 3 the repair reports other numbers than what was taken away (% privileges, % policies, % triggers, % migrations, % jobs): %',
      n_acl, n_pol, n_trg, n_hist, n_jobs, v_r - 'saved_at';
  end if;
  -- The copy is marked as a restored one, and the check says that its row is held, in these
  -- words and no more. (The mark is then moved thirty years back: everything here is one
  -- transaction with one clock, and a later step that set it anew could not be told from one
  -- that left it. Years, because the hold has no end of its own: the nightly statement below
  -- must still be refused, however old the mark.)
  update private.restore_extras set restored_at = restored_at - interval '30 years' where id = 1 returning restored_at into v_mark;
  if v_mark is null or v_mark is distinct from now() - interval '30 years'
     or pg_temp.b(private.restore_check(), 'held') is not true
     or not exists (select 1 from jsonb_array_elements_text(private.restore_check() -> 'notes') x
                     where x = 'this is a restored copy: the saved row stays as its backup made it until private.become_production') then
    raise exception 'FAIL 3 the repair did not mark the restored copy, or the check does not say so in its own words';
  end if;
  -- Every job is scheduled again as it was: name, schedule, command, state, owner and database.
  if pg_temp.jobs(false) <> v_jobs then
    raise exception 'FAIL 3 the scheduled jobs are not what they were (% now, % before)',
      jsonb_array_length(pg_temp.jobs(false)), jsonb_array_length(v_jobs);
  end if;
  -- Every privilege is again exactly what it was: each grantee, privilege and grant option of
  -- every table, column, sequence and function, the two schemas and the defaults. (The repair
  -- sets more objects than the n_acl that were changed: taking the table-level grants away
  -- again takes the columns' own grants with them, and those are then given back.)
  insert into rs_acl select 'repaired', a.k, a.ident, a.acl from pg_temp.acl_objects() a;
  if pg_temp.acl_changed('before', 'repaired') <> 0 then
    raise exception 'FAIL 3 % objects do not have the privileges they had (first: %)', pg_temp.acl_changed('before', 'repaired'),
      (select a.k || ' ' || a.ident from rs_acl a join rs_acl b on b.stage = 'repaired' and b.k = a.k and b.ident = a.ident
        where a.stage = 'before' and a.acl <> b.acl
       union all
       select a.k || ' ' || a.ident || ' (gone)' from rs_acl a
        where a.stage = 'before' and a.acl <> '[]'::jsonb
          and not exists (select 1 from rs_acl b where b.stage = 'repaired' and b.k = a.k and b.ident = a.ident)
       order by 1 limit 1);
  end if;
  if has_function_privilege('anon', 'public.set_project_url(text)', 'execute')
     or has_function_privilege('authenticated', 'public.set_project_url(text)', 'execute')
     or has_function_privilege('service_role', 'public.set_project_url(text)', 'execute')
     or has_table_privilege('anon', 'public.profiles', 'delete')
     or not has_schema_privilege('authenticated', 'private', 'usage')
     or not has_schema_privilege('service_role', 'private', 'usage')
     or has_schema_privilege('service_role', 'private', 'usage with grant option')
     or private.restore_acl_scan() is distinct from (select v from rs_state where k = 'acls') then
    raise exception 'FAIL 3 a privilege a restore gives back is still there, or a saved one is not';
  end if;
  -- A saved right to pass a privilege on is given too, and only that changes (the row is made
  -- to say so for one schema, then put back).
  update private.restore_extras
     set acls = (select jsonb_agg(case when a ->> 'k' = 'n' and a ->> 'o' = 'private'
                                       then jsonb_set(a, '{a,service_role}', '"USAGE*"') else a end order by n)
                   from jsonb_array_elements(acls) with ordinality x(a, n))
   where id = 1;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'privileges_set') <> 1 or jsonb_array_length(v_r -> 'not_made') <> 0
     or not has_schema_privilege('service_role', 'private', 'usage with grant option') then
    raise exception 'FAIL 3 a saved grant option was not given: %', v_r - 'saved_at';
  end if;
  update private.restore_extras set acls = (select v from rs_state where k = 'acls') where id = 1;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'privileges_set') <> 1 or jsonb_array_length(v_r -> 'not_made') <> 0
     or has_schema_privilege('service_role', 'private', 'usage with grant option')
     or not has_schema_privilege('service_role', 'private', 'usage')
     or private.restore_acl_scan() is distinct from (select v from rs_state where k = 'acls') then
    raise exception 'FAIL 3 a grant option that is not saved was not taken back: %', v_r - 'saved_at';
  end if;
  -- The job that was off came back off (the comparison above). Switched on, it is no longer
  -- what the row saved, and the check says so; then it is put back.
  if n_jobs > 0 then
    select j.jobid, j.jobname into v_id, v_name from cron.job j where j.username = current_user and not j.active;
    if v_name is null or (select x ->> 'active' from jsonb_array_elements((select v from rs_state where k = 'jobs')) x
                           where x ->> 'name' = v_name) is distinct from 'false' then
      raise exception 'FAIL 3 the job that was switched off is not off, or was not saved as off';
    end if;
    perform cron.alter_job(v_id, active := true);
    if pg_temp.b(private.restore_check(), 'ok')
       or not pg_temp.has_problem(private.restore_check(), format('1 scheduled jobs are missing or differ from the saved ones (%s)', v_name)) then
      raise exception 'FAIL 3 the check does not name a job that is on and saved as off';
    end if;
    perform cron.alter_job(v_id, active := false);
    if pg_temp.jobs(false) <> v_jobs then
      raise exception 'FAIL 3 setup: the jobs are not back as they were';
    end if;
  end if;
  -- The catalogs hold again exactly what they held: every policy's command, roles and both
  -- expressions, every trigger's definition and state.
  if pg_temp.fp() <> v_fp then
    raise exception 'FAIL 3 the catalogs differ from before: % policies and % triggers now, % and % before',
      jsonb_array_length(pg_temp.fp() -> 'policies'), jsonb_array_length(pg_temp.fp() -> 'triggers'),
      jsonb_array_length(v_fp -> 'policies'), jsonb_array_length(v_fp -> 'triggers');
  end if;
  insert into rs_secrets select 'after', d.name, md5(d.decrypted_secret) from vault.decrypted_secrets d
   where d.name in (select g.name from private.restore_generated_secrets() g)
     and d.decrypted_secret ~ '^[0-9a-f]{64}$';
  if (select count(*) from rs_secrets where stage = 'after') <> 9
     or exists (select 1 from rs_secrets a join rs_secrets b on b.name = a.name and b.stage = 'before'
                 where a.stage = 'after' and a.h = b.h)
     or (select count(distinct h) from rs_secrets where stage = 'after') <> 9 then
    raise exception 'FAIL 3 the nine secrets are not nine new values of 32 random bytes';
  end if;
  if n_hist > 0 then
    execute 'select count(*) from supabase_migrations.schema_migrations h
              where h.version in (select m ->> ''version'' from jsonb_array_elements($1) m)
                and h.name is not distinct from (select m ->> ''name'' from jsonb_array_elements($1) m
                                                  where m ->> ''version'' = h.version)'
       into n_hist using v_migs;
    if n_hist <> jsonb_array_length(v_migs) then
      raise exception 'FAIL 3 the history has % of the % saved versions with their names', n_hist, jsonb_array_length(v_migs);
    end if;
    execute 'select count(*) from supabase_migrations.schema_migrations' into n_hist;
    if n_hist <> jsonb_array_length(v_migs) then
      raise exception 'FAIL 3 the history has rows the row never listed';
    end if;
  end if;
  if private.restore_is_unrepaired() or private.restore_counts() <> (select v from rs_state where k = 'counts') then
    raise exception 'FAIL 3 still an unrepaired copy, or the counts changed';
  end if;
  v_r := private.restore_check();
  if pg_temp.b(v_r, 'ok') is not true or pg_temp.b(v_r, 'unrepaired') then
    raise exception 'FAIL 3 the check finds problems after the repair: %', v_r -> 'problems';
  end if;
  -- A new sign-up gets its profile again.
  declare
    u3 uuid := gen_random_uuid();
  begin
    insert into auth.users (id, instance_id, aud, role, email, created_at, updated_at)
    values (u3, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
            'rs-' || substr(u3::text, 1, 8) || '@example.com', now(), now());
    if not exists (select 1 from public.profiles where id = u3) then
      raise exception 'FAIL 3 a sign-up after the repair has no profile';
    end if;
  end;

  -- Again: nothing to do.
  v_r := private.restore_repair();
  if pg_temp.b(v_r, 'restored_copy') or pg_temp.n(v_r, 'policies_made') <> 0 or pg_temp.n(v_r, 'triggers_made') <> 0
     or pg_temp.n(v_r, 'privileges_set') <> 0 or pg_temp.n(v_r, 'jobs_made') <> 0
     or pg_temp.n(v_r, 'secrets_made') <> 0 or pg_temp.n(v_r, 'migrations_recorded') <> 0
     or jsonb_array_length(v_r -> 'not_made') <> 0 or pg_temp.fp() <> v_fp then
    raise exception 'FAIL 3 a second repair did something: %', v_r - 'saved_at';
  end if;
  -- The repaired copy keeps the row its backup made, and a second repair leaves the mark. What
  -- the copy lacks and no repair makes (here: one table fewer than saved) is known from the row
  -- alone: the nightly rewrite must not erase it, or the check would compare the copy with itself.
  -- (The row's four lists are emptied with it, which the check has nothing against: accepting
  -- the copy below must write every column.)
  if (select restored_at from private.restore_extras where id = 1) is distinct from v_mark then
    raise exception 'FAIL 3 a second repair changed the mark of a restored copy';
  end if;
  update private.restore_extras
     set expect = jsonb_set(expect, '{tables}', to_jsonb((expect ->> 'tables')::integer + 1)),
         objects = '[]'::jsonb, acls = '[]'::jsonb, jobs = '[]'::jsonb, migrations = '[]'::jsonb
   where id = 1;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'restored_copy'
     or (select made_at from private.restore_extras where id = 1) is distinct from v_made
     or pg_temp.b(private.restore_check(), 'ok')
     or not pg_temp.has_problem(private.restore_check(), format('tables: %s here, %s saved', private.restore_counts() ->> 'tables',
                                                                (private.restore_counts() ->> 'tables')::integer + 1)) then
    raise exception 'FAIL 3 the nightly rewrite erased what a repaired copy lacks: % %', v_r, private.restore_check() -> 'problems';
  end if;
  -- (Only the word true accepts a copy: no value at all does not.)
  v_r := private.restore_extras_refresh(null);
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'restored_copy'
     or (select made_at from private.restore_extras where id = 1) is distinct from v_made then
    raise exception 'FAIL 3 the row of a held copy was rewritten without the word true: %', v_r;
  end if;
  begin
    perform private.become_production(substring(public.project_url() from '^https://([a-z0-9]{20})[.]supabase[.]co$'));
    raise exception 'FAIL 3 a copy with a table fewer than its backup became production';
  exception when others then
    -- (One problem, counted as one, with the statement that shows the whole list.)
    if sqlerrm not like 'private.restore\_check() is not ok here: 1 problem (select jsonb\_pretty(private.restore\_check()) shows the whole list): %tables:%' then
      raise;
    end if;
  end;
  -- A person who has read the check says the copy is right as it is: the row is rewritten from
  -- the catalogs, and stays held afterwards.
  v_r := private.restore_extras_refresh(true);
  if pg_temp.b(v_r, 'kept') is not false or (select objects from private.restore_extras where id = 1) is distinct from v_objects
     or (select jobs from private.restore_extras where id = 1) is distinct from (select v from rs_state where k = 'jobs')
     or (select acls from private.restore_extras where id = 1) is distinct from (select v from rs_state where k = 'acls')
     or (select migrations from private.restore_extras where id = 1) is distinct from (select v from rs_state where k = 'migrations')
     or (select restored_at from private.restore_extras where id = 1) is distinct from v_mark
     or (select made_at from private.restore_extras where id = 1) is distinct from now()
     or not pg_temp.b(private.restore_check(), 'ok') or pg_temp.b(private.restore_check(), 'held') is not true then
    raise exception 'FAIL 3 the row is not rewritten (or differs, or lost its mark) when the copy is accepted: %', v_r;
  end if;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'restored_copy' then
    raise exception 'FAIL 3 an accepted copy is no longer held: %', v_r;
  end if;
  -- The sections below are about a database that is not a restored copy (8 takes the mark up again).
  update private.restore_extras set restored_at = null where id = 1;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not false or pg_temp.b(private.restore_check(), 'held') is not false then
    raise exception 'FAIL 3 the row is not rewritten on a database that is not a restored copy: %', v_r;
  end if;
  insert into rs_lines (line) values ('3 the round trip: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 4. What exists is left alone
-- ---------------------------------------------------------------------------
do $$
declare
  v_objects jsonb := (select v from rs_state where k = 'objects');
  v_o       jsonb;
  v_r       jsonb;
  v_id      bigint;
  v_name    text;
  v_sched   text;
  v_kind    text;
  v_t       jsonb;
  v_field   text;
  v_ver     text;
  v_def     text;
begin
  select o into v_o from jsonb_array_elements(v_objects) o
   where o ->> 'kind' = 'policy' and o ->> 'name' = 'avatars_insert_own_folder';
  execute format('drop policy %I on %I.%I', v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');
  execute format('create policy %I on %I.%I for select to authenticated using (false)',
                 v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'policies_made') <> 0
     or not exists (select 1 from pg_policy p
                     where p.polrelid = format('%I.%I', v_o ->> 'schema', v_o ->> 'table')::regclass
                       and p.polname = v_o ->> 'name' and p.polcmd = 'r'
                       and pg_get_expr(p.polqual, p.polrelid) = 'false') then
    raise exception 'FAIL 4 the repair replaced a policy that was there';
  end if;
  -- Back to the saved one for the sections below.
  execute format('drop policy %I on %I.%I', v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'policies_made') <> 1 or pg_temp.fp() <> (select v from rs_state where k = 'fp') then
    raise exception 'FAIL 4 the one missing policy was not made alone';
  end if;

  -- A job that is here under its name with another schedule is not replaced either, and the
  -- check says that it differs.
  if to_regclass('cron.job') is not null then
    select j.jobid, j.jobname, j.schedule into v_id, v_name, v_sched from cron.job j
     where j.username = current_user order by j.jobname limit 1;
    perform cron.alter_job(v_id, schedule := '1 1 1 1 *');
    v_r := private.restore_repair();
    if pg_temp.n(v_r, 'jobs_made') <> 0 or jsonb_array_length(v_r -> 'not_made') <> 0
       or (select j.schedule from cron.job j where j.jobid = v_id) is distinct from '1 1 1 1 *' then
      raise exception 'FAIL 4 the repair replaced a job that was there: %', v_r - 'saved_at';
    end if;
    v_r := private.restore_check();
    if pg_temp.b(v_r, 'ok') or jsonb_array_length(v_r -> 'problems') <> 1
       or not pg_temp.has_problem(v_r, format('1 scheduled jobs are missing or differ from the saved ones (%s)', v_name)) then
      raise exception 'FAIL 4 the check does not name the job that differs: %', v_r -> 'problems';
    end if;
    perform cron.alter_job(v_id, schedule := v_sched);
    if not pg_temp.b(private.restore_check(), 'ok') then
      raise exception 'FAIL 4 setup: the job is not back on its schedule';
    end if;
  end if;

  -- One generated secret gone: not a restored copy (the row is still rewritten), the check names
  -- it, the repair makes that one and leaves the other eight as they are.
  delete from rs_secrets;
  insert into rs_secrets select 'eight', d.name, md5(d.decrypted_secret) from vault.decrypted_secrets d
   where d.name in (select g.name from private.restore_generated_secrets() g) and d.name <> 'scorecard_secret';
  delete from vault.secrets where name = 'scorecard_secret';
  if private.restore_is_unrepaired() or pg_temp.b(private.restore_extras_refresh(), 'kept') then
    raise exception 'FAIL 4 one missing secret makes this an unrepaired copy';
  end if;
  v_r := private.restore_check();
  if pg_temp.b(v_r, 'ok') or jsonb_array_length(v_r -> 'problems') <> 1
     or not pg_temp.has_problem(v_r, 'missing or unreadable vault secret scorecard_secret') then
    raise exception 'FAIL 4 the check does not name the one missing secret: %', v_r -> 'problems';
  end if;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'secrets_made') <> 1 or pg_temp.b(v_r, 'restored_copy')
     or (select count(*) from rs_secrets b join vault.decrypted_secrets d on d.name = b.name and md5(d.decrypted_secret) = b.h) <> 8
     or not exists (select 1 from vault.decrypted_secrets d where d.name = 'scorecard_secret' and d.decrypted_secret ~ '^[0-9a-f]{64}$')
     or not pg_temp.b(private.restore_check(), 'ok') then
    raise exception 'FAIL 4 the repair did not make the one missing secret alone: %', v_r - 'saved_at';
  end if;

  -- All nine gone from a database that is otherwise whole: every privilege, object, job and
  -- recorded migration of the row is here, so this was no restore. Until the repair has run it
  -- counts as unrepaired and its row is kept. The repair makes the nine and finds nothing else
  -- to do: it marks nothing, and the nightly statement rewrites the row again. (Unrepaired means
  -- none of the nine: with one of them left the database is not. And an entry of the row for an
  -- object that is not here is nothing to set, so it is no restore work either.)
  delete from vault.secrets s
   where s.name in (select g.name from private.restore_generated_secrets() g) and s.name <> 'scorecard_secret';
  if private.restore_is_unrepaired() then
    raise exception 'FAIL 4 a database that still has one of the nine secrets counts as unrepaired';
  end if;
  delete from vault.secrets s where s.name in (select g.name from private.restore_generated_secrets() g);
  update private.restore_extras
     set acls = acls || jsonb_build_array(jsonb_build_object('k', 'f', 'o', 'public.rs_no_such_function()', 'a', '{}'::jsonb))
   where id = 1;
  if not private.restore_is_unrepaired() or private.restore_extras_refresh() ->> 'why' is distinct from 'not_repaired' then
    raise exception 'FAIL 4 a database without the nine secrets does not count as unrepaired';
  end if;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'secrets_made') <> 9 or pg_temp.b(v_r, 'restored_copy') is not false
     or pg_temp.n(v_r, 'privileges_set') <> 0 or pg_temp.n(v_r, 'privileges_not_here') <> 1
     or pg_temp.n(v_r, 'policies_made') <> 0 or pg_temp.n(v_r, 'triggers_made') <> 0
     or pg_temp.n(v_r, 'jobs_made') <> 0 or pg_temp.n(v_r, 'migrations_recorded') <> 0
     or jsonb_array_length(v_r -> 'not_made') <> 0 or v_r ->> 'history_error' is not null then
    raise exception 'FAIL 4 the repair of nine lost secrets did other work, or calls this a restored copy: %', v_r - 'saved_at';
  end if;
  if (select restored_at from private.restore_extras where id = 1) is not null
     or pg_temp.b(private.restore_check(), 'held') is not false or not pg_temp.b(private.restore_check(), 'ok')
     or pg_temp.b(private.restore_extras_refresh(), 'kept') is not false then
    raise exception 'FAIL 4 lost secrets alone left this database held as a restored copy';
  end if;

  -- With the nine gone and one thing more that a restore leaves behind, it is a copy, whichever
  -- that thing is: each kind of restore work alone sets the mark. (What the repair cannot make
  -- is the sixth kind: section 5.) After each, the mark is taken off by hand and the row is
  -- rewritten, as on a database that will never be production.
  select o into v_t from jsonb_array_elements(v_objects) o where o ->> 'kind' = 'trigger' order by o ->> 'name' limit 1;
  if v_t is null then raise exception 'setup: no saved trigger'; end if;
  foreach v_kind in array array['policy', 'trigger', 'privilege', 'job', 'migration'] loop
    v_field := case v_kind when 'policy' then 'policies_made' when 'trigger' then 'triggers_made'
                           when 'privilege' then 'privileges_set' when 'job' then 'jobs_made'
                           else 'migrations_recorded' end;
    if v_kind = 'policy' then
      execute format('drop policy %I on %I.%I', v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');
      -- (This one stands for the restore of a backup that a held copy made of itself: the row
      -- comes with that copy's mark. It is an unrepaired copy like any other, and marked anew.)
      update private.restore_extras set restored_at = now() - interval '1 year' where id = 1;
    elsif v_kind = 'trigger' then
      execute format('drop trigger %I on %I.%I', v_t ->> 'name', v_t ->> 'schema', v_t ->> 'table');
    elsif v_kind = 'privilege' then
      execute 'grant execute on function public.set_project_url(text) to anon';
    elsif v_kind = 'job' then
      continue when to_regclass('cron.job') is null;
      perform cron.unschedule(v_name);
    else
      continue when to_regclass('supabase_migrations.schema_migrations') is null
                 or jsonb_array_length((select migrations from private.restore_extras where id = 1)) = 0;
      execute 'delete from supabase_migrations.schema_migrations
                where version = (select max(version) from supabase_migrations.schema_migrations)';
    end if;
    delete from vault.secrets s where s.name in (select g.name from private.restore_generated_secrets() g);
    v_r := private.restore_repair();
    if pg_temp.n(v_r, v_field) <> 1 or pg_temp.n(v_r, 'secrets_made') <> 9 or jsonb_array_length(v_r -> 'not_made') <> 0
       or (pg_temp.n(v_r, 'policies_made') + pg_temp.n(v_r, 'triggers_made') + pg_temp.n(v_r, 'privileges_set')
           + pg_temp.n(v_r, 'jobs_made') + pg_temp.n(v_r, 'migrations_recorded')) <> 1 then
      raise exception 'FAIL 4 setup: the one missing % was not the repair''s only work besides the secrets: %', v_kind, v_r - 'saved_at';
    end if;
    if pg_temp.b(v_r, 'restored_copy') is not true or (select restored_at from private.restore_extras where id = 1) is distinct from now()
       or private.restore_extras_refresh() ->> 'why' is distinct from 'restored_copy' then
      raise exception 'FAIL 4 a copy without the nine secrets and without one % is not marked as a restored copy: %', v_kind, v_r - 'saved_at';
    end if;
    update private.restore_extras set restored_at = null where id = 1;
    if pg_temp.b(private.restore_extras_refresh(), 'kept') is not false or not pg_temp.b(private.restore_check(), 'ok')
       or pg_temp.fp() <> (select v from rs_state where k = 'fp') then
      raise exception 'FAIL 4 setup: not back to a healthy, unmarked database after the missing %', v_kind;
    end if;
  end loop;

  -- A history that cannot be written is reported with the error's code and stops nothing else.
  -- A version that was not recorded is no restore work done: with the nine gone and this alone
  -- the database is not marked. (Here: a rule on the history table that refuses the one missing
  -- version.) The check says that a saved version is not recorded, and with the rule gone again
  -- the next run records it.
  if to_regclass('supabase_migrations.schema_migrations') is not null
     and jsonb_array_length((select migrations from private.restore_extras where id = 1)) > 0 then
    execute 'select max(version) from supabase_migrations.schema_migrations' into v_ver;
    execute 'delete from supabase_migrations.schema_migrations where version = $1' using v_ver;
    execute format('alter table supabase_migrations.schema_migrations add constraint rs_no_history check (version <> %L) not valid', v_ver);
    delete from vault.secrets s where s.name in (select g.name from private.restore_generated_secrets() g);
    v_r := private.restore_repair();
    if v_r ->> 'history_error' is distinct from '23514' or pg_temp.n(v_r, 'migrations_recorded') <> 0
       or pg_temp.n(v_r, 'secrets_made') <> 9 or jsonb_array_length(v_r -> 'secrets_failed') <> 0
       or jsonb_array_length(v_r -> 'not_made') <> 0
       or (pg_temp.n(v_r, 'policies_made') + pg_temp.n(v_r, 'triggers_made') + pg_temp.n(v_r, 'privileges_set')
           + pg_temp.n(v_r, 'jobs_made')) <> 0 then
      raise exception 'FAIL 4 a history that cannot be written is not reported with its code, or stopped the rest: %', v_r - 'saved_at';
    end if;
    if pg_temp.b(v_r, 'restored_copy') is not false or (select restored_at from private.restore_extras where id = 1) is not null then
      raise exception 'FAIL 4 a version that could not be recorded marked the database as a restored copy: %', v_r - 'saved_at';
    end if;
    v_r := private.restore_check();
    if pg_temp.b(v_r, 'ok') or jsonb_array_length(v_r -> 'problems') <> 1
       or not pg_temp.has_problem(v_r, '1 saved migration versions are not recorded here') then
      raise exception 'FAIL 4 the check does not say that one saved version is not recorded: %', v_r -> 'problems';
    end if;
    -- (The jobs come after the history: with one of them gone too, the next run makes it.)
    if to_regclass('cron.job') is not null then
      perform cron.unschedule('restore-extras-refresh');
      v_r := private.restore_repair();
      if v_r ->> 'history_error' is distinct from '23514' or pg_temp.n(v_r, 'jobs_made') <> 1 then
        raise exception 'FAIL 4 a history that cannot be written kept a job from being made: %', v_r - 'saved_at';
      end if;
    end if;
    execute 'alter table supabase_migrations.schema_migrations drop constraint rs_no_history';
    v_r := private.restore_repair();
    if pg_temp.n(v_r, 'migrations_recorded') <> 1 or v_r ->> 'history_error' is not null
       or pg_temp.b(v_r, 'restored_copy') is not false or not pg_temp.b(private.restore_check(), 'ok')
       or pg_temp.b(private.restore_extras_refresh(), 'kept') is not false
       or pg_temp.fp() <> (select v from rs_state where k = 'fp') then
      raise exception 'FAIL 4 the version was not recorded once the history took it: %', v_r - 'saved_at';
    end if;
  end if;

  -- Secrets that cannot be made are named with the error's code and stop nothing else, and the
  -- mark does not hang on them: it asks what the restore left to do, not whether the vault took
  -- the nine. (The vault refuses a secret without a description. For the two runs below the
  -- list of the nine gives the same names and no descriptions: the function is written again
  -- in place, which keeps its owner and its privileges, and put back word for word before
  -- anything else is asked. Nothing else of the repair is changed.)
  v_def := pg_catalog.pg_get_functiondef('private.restore_generated_secrets()'::regprocedure);
  execute format('create or replace function private.restore_generated_secrets() returns table (name text, note text) '
                 || 'language sql immutable set search_path = '''' as %L',
                 (select 'values ' || string_agg(format('(%L, null::text)', g.name), ', ')
                    from private.restore_generated_secrets() g));
  delete from vault.secrets s where s.name in (select g.name from private.restore_generated_secrets() g);
  -- With nothing else amiss: the nine are named, none is made, and the database is not marked.
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'secrets_made') <> 0 or jsonb_array_length(v_r -> 'secrets_failed') <> 9
     or exists (select 1 from jsonb_array_elements_text(v_r -> 'secrets_failed') x where x !~ '^[a-z_]+_secret: [0-9A-Z]{5}$') then
    raise exception 'FAIL 4 setup: the vault took a secret without a description, or the repair does not name the nine it could not make: %', v_r - 'saved_at';
  end if;
  if pg_temp.b(v_r, 'restored_copy') is not false or (select restored_at from private.restore_extras where id = 1) is not null
     or jsonb_array_length(v_r -> 'not_made') <> 0 then
    raise exception 'FAIL 4 secrets that could not be made marked the database as a restored copy: %', v_r - 'saved_at';
  end if;
  -- With one thing more that a restore leaves behind (here one the repair cannot do either, a
  -- job with a schedule pg_cron does not take): marked, although no secret was made.
  update private.restore_extras
     set jobs = jobs || jsonb_build_array(jsonb_build_object('name', 'rs-no-such-schedule', 'schedule', 'every now and then',
                                                             'command', 'select 1', 'active', true))
   where id = 1;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'secrets_made') <> 0 or jsonb_array_length(v_r -> 'secrets_failed') <> 9
     or jsonb_array_length(v_r -> 'not_made') <> 1
     or pg_temp.b(v_r, 'restored_copy') is not true or (select restored_at from private.restore_extras where id = 1) is null then
    raise exception 'FAIL 4 a copy on which no secret could be made is not marked as a restored copy: %', v_r - 'saved_at';
  end if;
  -- (The history comes after the secrets: a version gone from it is recorded all the same. In a
  -- run of its own, for a recorded version marks the copy too and would hide the case above.)
  if v_ver is not null then
    execute 'delete from supabase_migrations.schema_migrations where version = $1' using v_ver;
    v_r := private.restore_repair();
    if pg_temp.n(v_r, 'migrations_recorded') <> 1 or jsonb_array_length(v_r -> 'secrets_failed') <> 9 then
      raise exception 'FAIL 4 secrets that could not be made kept a version from being recorded: %', v_r - 'saved_at';
    end if;
  end if;
  -- The list as it is again, the job out of the row, the mark off: the next run makes the nine.
  execute v_def;
  update private.restore_extras set jobs = (select v from rs_state where k = 'jobs'), restored_at = null where id = 1;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'secrets_made') <> 9 or jsonb_array_length(v_r -> 'secrets_failed') <> 0
     or jsonb_array_length(v_r -> 'not_made') <> 0 or pg_temp.b(v_r, 'restored_copy') is not false
     or not pg_temp.b(private.restore_check(), 'ok') or pg_temp.b(private.restore_extras_refresh(), 'kept') is not false
     or pg_temp.fp() <> (select v from rs_state where k = 'fp') then
    raise exception 'FAIL 4 not back to a healthy database after the secrets that could not be made: %', v_r - 'saved_at';
  end if;
  insert into rs_lines (line) values ('4 what exists is left alone: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 5. An object that cannot be made
-- ---------------------------------------------------------------------------
do $$
declare
  v_objects jsonb := (select v from rs_state where k = 'objects');
  v_broken  jsonb;
  v_o       jsonb;
  v_r       jsonb;
  v_kind    text;
begin
  select o into v_o from jsonb_array_elements(v_objects) o
   where o ->> 'kind' = 'policy' and o ->> 'name' = 'chat_images_insert';
  -- The row as a damaged backup would hold it: one statement that cannot run (a schema that
  -- is not here), one entry that is neither kind, one for a table this database does not have.
  select jsonb_agg(case when o = v_o
                        then o || jsonb_build_object('sql', format(
                               'create policy %I on %I.%I for select to authenticated using (rs_no_such_schema.nope())',
                               o ->> 'name', o ->> 'schema', o ->> 'table'))
                        else o end)
         || jsonb_build_array(
              jsonb_build_object('kind', 'view', 'schema', 'storage', 'table', 'objects', 'name', 'rs_view', 'sql', 'select 1'),
              jsonb_build_object('kind', 'policy', 'schema', 'storage', 'table', 'rs_no_such_table', 'name', 'rs_p',
                                 'sql', 'create policy rs_p on storage.rs_no_such_table for select to public using (true)'))
    into v_broken from jsonb_array_elements(v_objects) o;
  -- And privileges the same way: a grant to a role that is not here (two for one function: none
  -- of that function's statements may stay), and an entry for a function that is not here. And
  -- a job with a schedule pg_cron does not take.
  update private.restore_extras
     set objects = v_broken,
         jobs = jobs || jsonb_build_array(jsonb_build_object('name', 'rs-no-such-schedule', 'schedule', 'every now and then',
                                                             'command', 'select 1', 'active', true)),
         acls = acls || jsonb_build_array(
           jsonb_build_object('k', 'f', 'o', 'public.set_project_url(text)',
                              'a', jsonb_build_object('authenticated', 'EXECUTE', 'rs_no_such_role', 'EXECUTE')),
           jsonb_build_object('k', 'f', 'o', 'public.rs_no_such_function()', 'a', '{}'::jsonb))
   where id = 1;
  execute format('drop policy %I on %I.%I', v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');

  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'policies_made') <> 0 or pg_temp.n(v_r, 'tables_missing') <> 1
     or pg_temp.n(v_r, 'privileges_set') <> 0 or pg_temp.n(v_r, 'privileges_not_here') <> 1
     or pg_temp.n(v_r, 'jobs_made') <> 0 or jsonb_array_length(v_r -> 'not_made') <> 5
     or not exists (select 1 from jsonb_array_elements_text(v_r -> 'not_made') x
                     where x = 'policy rs_p on storage.rs_no_such_table: no table')
     or not exists (select 1 from jsonb_array_elements_text(v_r -> 'not_made') x
                     where x ~ '^job rs-no-such-schedule: [0-9A-Z]{5}$')
     or exists (select 1 from cron.job j where j.jobname = 'rs-no-such-schedule')
     or not exists (select 1 from jsonb_array_elements_text(v_r -> 'not_made') x
                     where x = 'policy chat_images_insert on storage.objects: 3F000')
     or not exists (select 1 from jsonb_array_elements_text(v_r -> 'not_made') x
                     where x = 'view rs_view on storage.objects: not a policy or a trigger')
     or not exists (select 1 from jsonb_array_elements_text(v_r -> 'not_made') x
                     where x = 'privileges of f public.set_project_url(text): 42704')
     or (select jsonb_array_length(pending) from private.restore_extras where id = 1) is distinct from 5 then
    raise exception 'FAIL 5 what cannot be made or set is not reported and kept: %', v_r - 'saved_at';
  end if;
  -- The grant that could be given went with the one that could not: all of an object or none.
  if has_function_privilege('authenticated', 'public.set_project_url(text)', 'execute') then
    raise exception 'FAIL 5 half of an object''s privileges were set';
  end if;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'pending'
     or (select objects from private.restore_extras where id = 1) is distinct from v_broken then
    raise exception 'FAIL 5 the row was rewritten while an object is pending: %', v_r;
  end if;
  -- (The accepting form too: what is pending has its statement in the row and nowhere else.)
  v_r := private.restore_extras_refresh(true);
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'pending'
     or (select objects from private.restore_extras where id = 1) is distinct from v_broken then
    raise exception 'FAIL 5 the accepting form rewrote the row while an object is pending: %', v_r;
  end if;
  v_r := private.restore_check();
  if pg_temp.b(v_r, 'ok') is not false or pg_temp.n(v_r, 'pending') <> 5
     or not pg_temp.has_problem(v_r, '1 scheduled jobs are missing or differ from the saved ones (rs-no-such-schedule)')
     or not pg_temp.has_problem(v_r, 'privileges differ from the saved ones on 1 objects (f public.set_project_url(text))')
     or not exists (select 1 from jsonb_array_elements_text(v_r -> 'notes') x
                     where x = '1 objects the row holds privileges for are not here')
     or not pg_temp.has_problem(v_r, 'missing policy chat_images_insert on storage.objects')
     or not pg_temp.has_problem(v_r, 'no table storage.rs_no_such_table here, so policy rs_p is not made (private.restore_repair() again once the table is there)')
     or exists (select 1 from jsonb_array_elements_text(v_r -> 'notes') x where x like 'no table %') then
    raise exception 'FAIL 5 the check does not show the pending object and the missing table';
  end if;

  -- The cause put right (here: the row), the next run makes it and nothing is pending.
  update private.restore_extras
     set objects = v_objects, acls = (select v from rs_state where k = 'acls'), jobs = (select v from rs_state where k = 'jobs')
   where id = 1;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'policies_made') <> 1 or jsonb_array_length(v_r -> 'not_made') <> 0
     or pg_temp.n(v_r, 'tables_missing') <> 0
     or (select jsonb_array_length(pending) from private.restore_extras where id = 1) is distinct from 0
     or pg_temp.fp() <> (select v from rs_state where k = 'fp') then
    raise exception 'FAIL 5 the next run did not make the pending object: %', v_r - 'saved_at';
  end if;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not false or (private.restore_check() ->> 'ok')::boolean is not true then
    raise exception 'FAIL 5 not back to a healthy database';
  end if;

  -- What cannot be made is restore work whatever the reason, not only for want of a table: a
  -- copy that was never repaired is marked too when its one piece of restore work is a job that
  -- cannot be scheduled, a privilege that cannot be given or a policy whose statement fails.
  -- (The entry leaves the row again by hand, and the mark with it; the next run then has nothing
  -- waiting, and the row is rewritten.)
  foreach v_kind in array array['job', 'privileges', 'policy'] loop
    update private.restore_extras
       set jobs = jobs || case when v_kind <> 'job' then '[]'::jsonb else jsonb_build_array(
             jsonb_build_object('name', 'rs-no-such-schedule', 'schedule', 'every now and then',
                                'command', 'select 1', 'active', true)) end,
           acls = acls || case when v_kind <> 'privileges' then '[]'::jsonb else jsonb_build_array(
             jsonb_build_object('k', 'f', 'o', 'public.set_project_url(text)',
                                'a', jsonb_build_object('rs_no_such_role', 'EXECUTE'))) end,
           objects = objects || case when v_kind <> 'policy' then '[]'::jsonb else jsonb_build_array(
             jsonb_build_object('kind', 'policy', 'schema', 'storage', 'table', 'objects', 'name', 'rs_p',
                                'sql', 'create policy rs_p on storage.objects for select to public using (rs_no_such_schema.nope())')) end
     where id = 1;
    delete from vault.secrets s where s.name in (select g.name from private.restore_generated_secrets() g);
    v_r := private.restore_repair();
    if pg_temp.n(v_r, 'tables_missing') <> 0 or jsonb_array_length(v_r -> 'not_made') <> 1
       or not exists (select 1 from jsonb_array_elements_text(v_r -> 'not_made') x
                       where x like v_kind || ' %'
                         and x ~ '^(job rs-no-such-schedule: [0-9A-Z]{5}|privileges of f public[.]set_project_url[(]text[)]: 42704|policy rs_p on storage[.]objects: 3F000)$')
       or pg_temp.n(v_r, 'secrets_made') <> 9
       or (pg_temp.n(v_r, 'policies_made') + pg_temp.n(v_r, 'triggers_made') + pg_temp.n(v_r, 'privileges_set')
           + pg_temp.n(v_r, 'jobs_made') + pg_temp.n(v_r, 'migrations_recorded')) <> 0 then
      raise exception 'FAIL 5 setup: the % that cannot be made was not the repair''s only work besides the secrets: %', v_kind, v_r - 'saved_at';
    end if;
    if pg_temp.b(v_r, 'restored_copy') is not true or (select restored_at from private.restore_extras where id = 1) is null then
      raise exception 'FAIL 5 a copy whose only restore work is a % that cannot be made is not marked: %', v_kind, v_r - 'saved_at';
    end if;
    update private.restore_extras
       set jobs = (select v from rs_state where k = 'jobs'), acls = (select v from rs_state where k = 'acls'),
           objects = v_objects, restored_at = null
     where id = 1;
    v_r := private.restore_repair();
    if jsonb_array_length(v_r -> 'not_made') <> 0 or pg_temp.b(v_r, 'restored_copy') is not false
       or (select jsonb_array_length(pending) from private.restore_extras where id = 1) is distinct from 0
       or pg_temp.b(private.restore_extras_refresh(), 'kept') is not false
       or (private.restore_check() ->> 'ok')::boolean is not true
       or pg_temp.fp() <> (select v from rs_state where k = 'fp') then
      raise exception 'FAIL 5 not back to a healthy database after the % that cannot be made: %', v_kind, v_r - 'saved_at';
    end if;
  end loop;

  -- A missing table alone holds the row and fails the check: nothing else is wrong here, the
  -- saved statement must outlive the nightly run, and the object is made once its table is.
  -- (The table is in a schema of the test's own: on the hosted platform the migration owner may
  -- not make a table in storage, and the repair asks only whether the named table is there.)
  -- This is the guide's own case on a new hosted project (Realtime makes realtime.messages a
  -- little after the project starts), so it is staged as a restore has it: on a copy that was
  -- never repaired, the nine secrets gone. The first repair leaves the object waiting and must
  -- mark the copy all the same; the mark must still be there after the repair that makes it.
  update private.restore_extras
     set objects = objects || jsonb_build_array(
           jsonb_build_object('kind', 'policy', 'schema', 'rs_late', 'table', 't', 'name', 'rs_late',
                              'sql', 'create policy rs_late on rs_late.t for select to public using (true)'))
   where id = 1;
  delete from vault.secrets s where s.name in (select g.name from private.restore_generated_secrets() g);
  if not private.restore_is_unrepaired() or (select restored_at from private.restore_extras where id = 1) is not null then
    raise exception 'FAIL 5 setup: not an unrepaired, unmarked copy';
  end if;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'policies_made') <> 0 or pg_temp.n(v_r, 'tables_missing') <> 1
     or (v_r -> 'not_made') is distinct from '["policy rs_late on rs_late.t: no table"]'::jsonb
     or (select jsonb_array_length(pending) from private.restore_extras where id = 1) is distinct from 1 then
    raise exception 'FAIL 5 a missing table alone is not kept as pending: %', v_r - 'saved_at';
  end if;
  if pg_temp.b(v_r, 'restored_copy') is not true or pg_temp.n(v_r, 'secrets_made') <> 9
     or (select restored_at from private.restore_extras where id = 1) is null then
    raise exception 'FAIL 5 a copy whose first repair leaves an object waiting is not marked: %', v_r - 'saved_at';
  end if;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not true or v_r ->> 'why' is distinct from 'pending'
     or not exists (select 1 from private.restore_extras e, jsonb_array_elements(e.objects) o
                     where e.id = 1 and o ->> 'name' = 'rs_late') then
    raise exception 'FAIL 5 the row forgot an object whose table is not here yet: %', v_r;
  end if;
  v_r := private.restore_check();
  if pg_temp.b(v_r, 'ok') is not false or jsonb_array_length(v_r -> 'problems') <> 1
     or not pg_temp.has_problem(v_r, 'no table rs_late.t here, so policy rs_late is not made (private.restore_repair() again once the table is there)') then
    raise exception 'FAIL 5 a missing table alone does not fail the check: %', v_r -> 'problems';
  end if;
  begin
    perform private.become_production(substring(public.project_url() from '^https://([a-z0-9]{20})[.]supabase[.]co$'));
    raise exception 'FAIL 5 a copy that still waits for a table became production';
  exception when others then
    if sqlerrm not like 'private.restore_check() is not ok here:%' then raise; end if;
  end;
  -- The table arrives (as the platform's service would make it): the next run makes the object.
  create schema rs_late;
  create table rs_late.t (id integer);
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'policies_made') <> 1 or pg_temp.n(v_r, 'tables_missing') <> 0
     or jsonb_array_length(v_r -> 'not_made') <> 0
     or (select jsonb_array_length(pending) from private.restore_extras where id = 1) is distinct from 0
     or not exists (select 1 from pg_catalog.pg_policy p where p.polrelid = 'rs_late.t'::regclass and p.polname = 'rs_late')
     or (private.restore_check() ->> 'ok')::boolean is not true then
    raise exception 'FAIL 5 the object was not made once its table was there: %', v_r - 'saved_at';
  end if;
  -- The copy is still a restored one: the repair that had nothing left waiting took no mark away.
  if pg_temp.b(v_r, 'restored_copy') is not false or (select restored_at from private.restore_extras where id = 1) is null
     or private.restore_extras_refresh() ->> 'why' is distinct from 'restored_copy'
     or pg_temp.b(private.restore_check(), 'held') is not true then
    raise exception 'FAIL 5 the copy lost its mark with the repair that made the waiting object: %', v_r - 'saved_at';
  end if;
  -- The test's table goes again, and with it its policy; the mark is taken off by hand (the
  -- sections below are about a database that is not a restored copy): the row is rewritten
  -- from the catalogs.
  drop schema rs_late cascade;
  update private.restore_extras set restored_at = null where id = 1;
  v_r := private.restore_extras_refresh();
  if pg_temp.b(v_r, 'kept') is not false or (private.restore_check() ->> 'ok')::boolean is not true
     or exists (select 1 from private.restore_extras e, jsonb_array_elements(e.objects) o
                 where e.id = 1 and o ->> 'name' = 'rs_late') then
    raise exception 'FAIL 5 not back to a healthy database after the late table';
  end if;
  insert into rs_lines (line) values ('5 an object that cannot be made: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 6. Lists that must follow the code
-- ---------------------------------------------------------------------------
do $$
declare
  v_name text;
  v_cols text;
begin
  -- A function that reads a generated secret names it as a literal ending in _secret, itself or
  -- for the helper it reads through. Every such literal in the database's functions is one the
  -- repair makes, and every one the repair makes is read somewhere and is in the vault.
  select string_agg(distinct m[1], ', ') into v_name
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace,
         regexp_matches(p.prosrc, '''([a-z][a-z0-9_]*_secret)''', 'g') m
   where n.nspname in ('public', 'private')
     and m[1] not in (select g.name from private.restore_generated_secrets() g);
  if v_name is not null then
    raise exception 'FAIL 6 a function names a secret the repair does not make: % (a new vault secret goes into private.restore_generated_secrets)', v_name;
  end if;
  select string_agg(g.name, ', ') into v_name from private.restore_generated_secrets() g
   where not exists (select 1 from vault.secrets s where s.name = g.name)
      or not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                      where n.nspname in ('public', 'private') and p.proname <> 'restore_generated_secrets'
                        and position('''' || g.name || '''' in p.prosrc) > 0);
  if v_name is not null or (select count(*) from private.restore_generated_secrets()) <> 9 then
    raise exception 'FAIL 6 the repair makes a secret this database does not have or no function reads: %', v_name;
  end if;
  -- The image columns: the ones with the image guard's trigger, and set_project_url moves each.
  select string_agg(n.nspname || '.' || c.relname || '.' ||
                    convert_from(substring(t.tgargs from 1 for octet_length(t.tgargs) - 1), 'utf8'), ' '
                    order by c.relname)
    into v_cols
    from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
   where t.tgfoid = 'public.image_guard_on_reference()'::regprocedure and not t.tgisinternal;
  if v_cols is distinct from 'public.coach_photos.url public.event_series.cover_url public.events.cover_url public.hub_chapters.cover_url public.hubs.cover_url public.profiles.avatar_url' then
    raise exception 'FAIL 6 the image columns changed: % (public.set_project_url must move the new one too)', v_cols;
  end if;
  if exists (select 1 from unnest(array['update public.profiles p set avatar_url', 'update public.events e set cover_url',
                                        'update public.event_series s set cover_url', 'update public.hubs h set cover_url',
                                        'update public.hub_chapters c set cover_url', 'update public.coach_photos c set url']) x
              where position(x in (select p.prosrc from pg_proc p where p.oid = 'public.set_project_url(text)'::regprocedure)) = 0) then
    raise exception 'FAIL 6 public.set_project_url does not move one of the six image columns';
  end if;
  insert into rs_lines (line) values ('6 lists that must follow the code: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 7. Image links move with the address
-- ---------------------------------------------------------------------------
do $$
declare
  u1      uuid := current_setting('t.u1')::uuid;
  u2      uuid := current_setting('t.u2')::uuid;
  v_old   text := public.project_url();
  v_new   text := 'https://aaaaaaaaaaaaaaaaaaaa.supabase.co';
  v_tail  text := '/storage/v1/object/public/';
  v_hub   uuid;
  v_hub2  uuid;
  v_odd   text := 'avatars/shared/Hub cover (1).jpg';
  v_event uuid;
  v_r     jsonb;
  v_n     bigint;
begin
  if v_old is null or v_old = v_new then
    raise exception 'setup: this database has no address of its own';
  end if;
  select h.id into v_hub from public.hubs h join public.hub_categories c on c.slug = h.category_slug
   where h.is_active and not c.is_sensitive and coalesce(h.min_age, 0) < 21 order by h.slug limit 1;
  select h.id into v_hub2 from public.hubs h where h.is_active and h.id <> v_hub order by h.slug limit 1;
  if v_hub is null or v_hub2 is null then raise exception 'setup: no two hubs'; end if;

  update public.profiles set avatar_url = v_old || v_tail || 'avatars/' || u1 || '/a.jpg' where id = u1;
  update public.profiles set avatar_url = v_old || v_tail || 'avatars/' || u2 || '/b.jpg' where id = u2;
  update public.hubs set cover_url = v_old || v_tail || 'avatars/' || u1 || '/hub.jpg' where id = v_hub;
  -- A hub cover has no guard of its own: one whose path the guards would not take moves as well.
  update public.hubs set cover_url = v_old || v_tail || v_odd where id = v_hub2;
  insert into public.events (hub_id, host_id, title, starts_at, ends_at, location_hint, approx_point, cover_url)
  values (v_hub, u1, 'RS plan with a cover', now() + interval '1 day', now() + interval '1 day 2 hours', 'Here',
          extensions.ST_SetSRID(extensions.ST_MakePoint(-140.61, -61.61), 4326)::extensions.geography,
          v_old || v_tail || 'avatars/' || u1 || '/cover.jpg')
  returning id into v_event;
  -- The second person's photo is one the image guard has refused.
  update public.image_hashes set status = 'blocked', blocked_at = now()
   where bucket = 'avatars' and path = u2 || '/b.jpg';
  get diagnostics v_n = row_count;
  if v_n <> 1 then raise exception 'setup: the image guard recorded no object for the second photo'; end if;

  -- A bad address is refused and changes nothing.
  begin
    perform public.set_project_url('https://example.com');
    raise exception 'FAIL 7 an address that is no project was taken';
  exception when check_violation then
    if sqlerrm <> 'invalid_project_url' then raise; end if;
  end;
  -- The same address again: nothing moves, nothing is cleared.
  v_r := public.set_project_url(v_old);
  if pg_temp.n(v_r, 'moved') <> 0 or pg_temp.n(v_r, 'profiles') <> 0 or pg_temp.n(v_r, 'events') <> 0
     or (select avatar_url from public.profiles where id = u2) is null then
    raise exception 'FAIL 7 the same address moved or cleared something: %', v_r;
  end if;

  -- The address of another project, as after a restore.
  v_r := public.set_project_url(v_new);
  if public.project_url() is distinct from v_new or pg_temp.n(v_r, 'moved') < 4 or pg_temp.n(v_r, 'profiles') < 1 then
    raise exception 'FAIL 7 the new address: %', v_r;
  end if;
  if (select cover_url from public.hubs where id = v_hub2) is distinct from v_new || v_tail || v_odd then
    raise exception 'FAIL 7 a hub cover with a path of its own did not move';
  end if;
  if (select avatar_url from public.profiles where id = u1) is distinct from v_new || v_tail || 'avatars/' || u1 || '/a.jpg'
     or (select cover_url from public.hubs where id = v_hub) is distinct from v_new || v_tail || 'avatars/' || u1 || '/hub.jpg'
     or (select cover_url from public.events where id = v_event) is distinct from v_new || v_tail || 'avatars/' || u1 || '/cover.jpg' then
    raise exception 'FAIL 7 a link did not move to the new address';
  end if;
  if (select avatar_url from public.profiles where id = u2) is not null then
    raise exception 'FAIL 7 the link to a blocked image was kept';
  end if;
  -- Nothing is left under the old address in the columns that are cleared when foreign.
  if exists (select 1 from public.profiles p where left(p.avatar_url, char_length(v_old)) = v_old)
     or exists (select 1 from public.events e where e.kind <> 'imported' and left(e.cover_url, char_length(v_old)) = v_old) then
    raise exception 'FAIL 7 a link still has the old address';
  end if;

  -- And back: the same links as at the start.
  v_r := public.set_project_url(v_old);
  if public.project_url() is distinct from v_old or pg_temp.n(v_r, 'moved') < 4
     or (select cover_url from public.hubs where id = v_hub2) is distinct from v_old || v_tail || v_odd
     or (select avatar_url from public.profiles where id = u1) is distinct from v_old || v_tail || 'avatars/' || u1 || '/a.jpg'
     or (select cover_url from public.hubs where id = v_hub) is distinct from v_old || v_tail || 'avatars/' || u1 || '/hub.jpg'
     or (select cover_url from public.events where id = v_event) is distinct from v_old || v_tail || 'avatars/' || u1 || '/cover.jpg'
     or (select avatar_url from public.profiles where id = u2) is not null then
    raise exception 'FAIL 7 the links did not come back unchanged: %', v_r;
  end if;
  insert into rs_lines (line) values ('7 image links move with the address: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 8. Which project is production
-- ---------------------------------------------------------------------------
do $$
declare
  v_url   text := public.project_url();
  v_here  text := substring(public.project_url() from '^https://([a-z0-9]{20})[.]supabase[.]co$');
  v_ref   text := (select value from public.meta where key = 'production_ref');
  v_other text := 'zzzzzzzzzzzzzzzzzzzz';
  v_r     jsonb;
  v_n     integer;
  n_bad   integer;
  v_jobs  jsonb;
  v_list  text;
  v_t     text;
  v_state text;
begin
  if v_ref is null or v_ref !~ '^[a-z0-9]{20}$' then
    raise exception 'FAIL 8 meta.production_ref does not name a project';
  end if;
  if v_here is null then
    raise exception 'FAIL 8 this test needs a hosted address in meta.project_url';
  end if;

  -- The question has one place: no function names a project in its body. (A later migration
  -- that compares the address with a project's name again fails here.)
  select count(*) into v_n
    from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'private')
     and (p.prosrc like '%' || v_ref || '%' or p.prosrc like '%' || v_here || '%');
  if v_n > 0 then
    raise exception 'FAIL 8 % functions name a project in their body; they must ask private.is_production()', v_n;
  end if;

  -- The answer follows the two rows and nothing else.
  if private.is_production() is distinct from (v_here = v_ref) then
    raise exception 'FAIL 8 is_production() is wrong for this database';
  end if;
  update public.meta set value = v_other where key = 'production_ref';
  if private.is_production() then
    raise exception 'FAIL 8 production although another project is named';
  end if;
  update public.meta set value = 'https://' || v_other || '.supabase.co' where key = 'project_url';
  if not private.is_production() then
    raise exception 'FAIL 8 the named project is not production';
  end if;
  -- The functions that asked by name now follow the row: under the other name they take the
  -- production side (the uptime check gets as far as its own switch, the start as far as its
  -- argument check), and with the address back they do not.
  insert into public.meta (key, value) values ('ops_uptime_check', 'off')
    on conflict (key) do update set value = excluded.value;
  if private.ops_uptime_check() is distinct from 'off' then
    raise exception 'FAIL 8 the uptime check does not follow meta.production_ref';
  end if;
  begin
    perform private.ops_github_dispatch('rs_test', 'not a workflow', '{}'::jsonb);
    raise exception 'FAIL 8 the start did not reach its argument check on production';
  exception when invalid_parameter_value then null;
  end;
  if private.ops_starts_status() ->> 'state' = 'not_production' then
    raise exception 'FAIL 8 the starts panel does not follow meta.production_ref';
  end if;
  update public.meta set value = v_url where key = 'project_url';
  if private.is_production() or private.ops_uptime_check() is distinct from 'not_production'
     or private.ops_github_dispatch('rs_test', 'not a workflow', '{}'::jsonb) is not null
     or private.ops_job_start('verify') is not null or public.collector_first_night_dispatch() is not null
     or private.ops_starts_status() ->> 'state' is distinct from 'not_production' then
    raise exception 'FAIL 8 a database that is not production acts as production';
  end if;
  -- Malformed or missing: not production, even when the address says the same thing.
  update public.meta set value = 'Not-A-Project' where key = 'production_ref';
  update public.meta set value = 'https://Not-A-Project.supabase.co' where key = 'project_url';
  if private.is_production() then
    raise exception 'FAIL 8 a malformed name counts';
  end if;
  update public.meta set value = v_url where key = 'project_url';
  delete from public.meta where key = 'production_ref';
  if private.is_production() then
    raise exception 'FAIL 8 production with no name saved';
  end if;
  if not exists (select 1 from jsonb_array_elements_text(private.restore_check() -> 'notes') x
                  where x like 'this database is not production (meta.production_ref names no project)%') then
    raise exception 'FAIL 8 the check does not say that no project is named';
  end if;
  insert into public.meta (key, value) values ('production_ref', v_other);
  if not exists (select 1 from jsonb_array_elements_text(private.restore_check() -> 'notes') x
                  where x like 'this database is not production (production is the project ' || v_other || ')%') then
    raise exception 'FAIL 8 the check does not say which project is production';
  end if;

  -- become_production: only for this project, by name, with a hosted address, and whole.
  foreach v_t in array array[v_other, v_ref || 'x', ''] loop
    begin
      perform private.become_production(v_t);
      raise exception 'FAIL 8 become_production took the name of another project';
    exception when raise_exception then
      if sqlerrm like 'FAIL %' then raise; end if;
    end;
  end loop;
  begin
    perform private.become_production(null);
    raise exception 'FAIL 8 become_production took no name';
  exception when raise_exception then
    if sqlerrm like 'FAIL %' then raise; end if;
  end;
  update public.meta set value = 'http://127.0.0.1:54321' where key = 'project_url';
  foreach v_t in array array[v_here, null] loop
    begin
      perform private.become_production(v_t);
      raise exception 'FAIL 8 become_production ran without a hosted address';
    exception when raise_exception then
      if sqlerrm like 'FAIL %' then raise; end if;
    end;
  end loop;
  if (select value from public.meta where key = 'production_ref') is distinct from v_other then
    raise exception 'FAIL 8 become_production without a hosted address changed the name';
  end if;
  update public.meta set value = v_url where key = 'project_url';
  -- (A restored copy, as the repair marks it: the row is held until this project is production.)
  update private.restore_extras set restored_at = now() where id = 1;
  -- Not whole: one scheduled job gone, and a saved one with a very long name that was never
  -- here. The check then has more than one problem (the two jobs, and one job fewer than saved)
  -- and a list of more than 300 characters. The refusal says how many problems there are and
  -- holds the first 300 characters of the list, no more and no fewer.
  select jobs into v_jobs from private.restore_extras where id = 1;
  update private.restore_extras
     set jobs = jobs || jsonb_build_array(jsonb_build_object('name', 'rs-' || repeat('long-name-', 40), 'schedule', '5 4 * * *',
                                                             'command', 'select 1', 'active', true))
   where id = 1;
  perform cron.unschedule('restore-extras-refresh');
  n_bad := jsonb_array_length(private.restore_check() -> 'problems');
  v_list := private.restore_check() ->> 'problems';
  if n_bad < 2 or length(v_list) <= 300 then
    raise exception 'setup: the missing jobs are % problems in % characters, not several in more than 300', n_bad, length(v_list);
  end if;
  begin
    perform private.become_production(v_here);
    raise exception 'FAIL 8 become_production ran on a database the check faults';
  exception when raise_exception then
    if sqlerrm like 'FAIL %' then raise; end if;
    if sqlerrm not like format('private.restore\_check() is not ok here: %s problems (select jsonb\_pretty(private.restore\_check()) shows the whole list): %%scheduled jobs%%', n_bad) then
      raise exception 'FAIL 8 become_production refused for another reason, or without the count and the way to the whole list: %', sqlerrm;
    end if;
    if substring(sqlerrm from position('shows the whole list): ' in sqlerrm) + length('shows the whole list): '))
       is distinct from left(v_list, 300) then
      raise exception 'FAIL 8 the refusal does not hold the first 300 characters of the list: % characters follow its fixed words',
        length(substring(sqlerrm from position('shows the whole list): ' in sqlerrm) + length('shows the whole list): ')));
    end if;
  end;
  -- (PostgreSQL rolls a refused call back as a statement, here with the block that caught it:
  -- nothing the function wrote before it raised can outlive it. So this is the section's own
  -- setup, read again, and the hold on it; it says nothing about the order of the function's work.)
  if (select value from public.meta where key = 'production_ref') is distinct from v_other
     or (select restored_at from private.restore_extras where id = 1) is null
     or private.restore_extras_refresh() ->> 'why' is distinct from 'restored_copy' then
    raise exception 'FAIL 8 setup: after the refusal the name or the held row is not what this section set';
  end if;
  -- (The long-named job leaves the row again: it was never one of this database's.)
  update private.restore_extras set jobs = v_jobs where id = 1;
  v_r := private.restore_repair();
  if pg_temp.n(v_r, 'jobs_made') <> 1 or not pg_temp.b(private.restore_check(), 'ok') then
    raise exception 'FAIL 8 the job did not come back: %', v_r - 'saved_at';
  end if;
  -- Whole, named, hosted: this project is production from here on.
  v_r := private.become_production(v_here);
  if v_r ->> 'production' is distinct from v_here or v_r ->> 'was' is distinct from v_other
     or not pg_temp.b(v_r, 'changed') or not private.is_production() then
    raise exception 'FAIL 8 become_production did not make this project production: %', v_r;
  end if;
  if exists (select 1 from jsonb_array_elements_text(private.restore_check() -> 'notes') x
              where x like 'this database is not production%' or x like 'this is a restored copy%') then
    raise exception 'FAIL 8 the check still says this database is not production, or a held copy';
  end if;
  -- Production is no restored copy any more: the row is rewritten from this database again.
  if (select restored_at from private.restore_extras where id = 1) is not null
     or pg_temp.b(private.restore_check(), 'held') is not false
     or pg_temp.b(private.restore_extras_refresh(), 'kept') is not false then
    raise exception 'FAIL 8 become_production did not release the row of a restored copy';
  end if;
  v_state := private.ops_starts_status() ->> 'state';
  if v_state = 'not_production' or private.ops_uptime_check() is distinct from 'off' then
    raise exception 'FAIL 8 production does not act as production (starts: %)', v_state;
  end if;
  v_r := private.become_production(v_here);
  if pg_temp.b(v_r, 'changed') or v_r ->> 'was' is distinct from v_here then
    raise exception 'FAIL 8 a second become_production changed something: %', v_r;
  end if;
  -- A restored copy that the row of meta already names (a restore into the same project): it is
  -- held like any other until the call, however old its mark, and the check says so; the call
  -- changes no name, and releases the row all the same.
  update private.restore_extras set restored_at = '-infinity' where id = 1;
  if private.restore_extras_refresh() ->> 'why' is distinct from 'restored_copy'
     or pg_temp.b(private.restore_check(), 'held') is not true
     or not exists (select 1 from jsonb_array_elements_text(private.restore_check() -> 'notes') x
                     where x = 'this is a restored copy: the saved row stays as its backup made it until private.become_production') then
    raise exception 'FAIL 8 a copy that production_ref already names is not held, or the check does not say so';
  end if;
  v_r := private.become_production(v_here);
  if pg_temp.b(v_r, 'changed') or (select restored_at from private.restore_extras where id = 1) is not null
     or pg_temp.b(private.restore_extras_refresh(), 'kept') is not false then
    raise exception 'FAIL 8 become_production did not release the row of a copy that production_ref already names: %', v_r;
  end if;
  insert into rs_lines (line) values ('8 one row says which project is production: ok');
end $$;

select line as restore_support from (
  select 0 as n, 'restore_support: all assertions passed' as line
  union all
  select n, line from rs_lines) x
order by n;

rollback;
