-- ============================================================================
-- Migration 87: what a restore needs and a dump does not hold
-- (schema_version 2.83).
--
-- docs/ops/backup-restore.md restores three files written by `supabase db dump`.
-- Read on Dec 23, 2026 in the CLI the workflows pin (2.122.0,
-- apps/cli/src/command-internal/pg-dump.env.ts), that tool leaves out whole
-- schemas because the platform owns them. The schema file has nothing from auth,
-- storage, realtime, cron, net, vault, extensions or supabase_migrations; the
-- data file has nothing from vault, realtime, supabase_migrations or cron. This
-- repository's migrations put five things there:
--
--   - two triggers on auth.users (handle_new_user makes the profile of every
--     sign-up; handle_user_email_change);
--   - the policies on storage.objects (avatars, chat images, evidence, legal
--     hold) and on realtime.messages (chat topics);
--   - the vault secrets the database shares with its Edge Functions and jobs;
--   - the migration history (supabase_migrations.schema_migrations). Without it
--     the next push would run every migration again, on live data;
--   - the scheduled jobs. pg_cron keeps them in cron.job, a table of its own
--     that no project role may write to, and the data file has no row of it.
--
-- So a database restored by the guide came up without them: no profile for a
-- new sign-up, no upload, every server-to-server call refused, nothing
-- scheduled. No user data was missing, and the guide said the vault secrets
-- and the jobs were inside the dump.
--
-- The worst of it is not in those schemas. A new project gives the client roles
-- (anon, authenticated, service_role) every privilege on whatever the migration
-- owner creates in public: its default privileges say so. This repository's
-- migrations take most of that away again, object by object, and migration 2
-- took anon and authenticated out of the defaults. A dump writes the grants an
-- object has and no REVOKE for a role that has none, because it assumes the
-- object is created with nobody but its owner on it. Restored into a new
-- project, every function and table of public is created under the new
-- project's defaults and keeps them. Measured on Dec 24, 2026, in the first
-- rehearsal that got that far (backup.yml, restore_drill: staging's dump
-- restored into an empty local stack): all 463 functions in public were open to
-- anonymous callers, 413 of them security definer, and all 112 tables were open
-- at table level to anon and authenticated, with only row level security left
-- and the column grants void. The source has 25 functions open to anonymous
-- callers (16 security definer) and no table they may write.
--
-- Two more things went wrong after the restore itself. public.set_project_url
-- (run for the new project by the guide and by migrate.yml) cleared every
-- stored image link, because each one still started with the address of the
-- project the copy came from. And five functions knew production by its
-- project name, so a copy of production in a new project would never have
-- started a job, checked the site or sent the first-night run again.
--
-- (The same rehearsals found faults in the files themselves, put right where
-- the backup is made, .github/scripts/restore-check.sh: the roles file held a
-- parameter grant no project role may repeat, so the restore stopped at its
-- first file; the data file held platform tables the project's role may not
-- write; and the CLI deleted every line of the schema file that starts with
-- two dashes.)
--
--   1. private.restore_extras: one row that holds, as text, how to make each of
--      those triggers and policies, who holds which privilege on every table,
--      view, sequence, column and function of public and private (and what the
--      migration owner's new objects get by default), the migration owner's
--      scheduled jobs (name, schedule, command, on or off), the list of applied
--      migrations, and a few counts of what the database had (tables,
--      functions, jobs, buckets, extensions). It is ordinary data in the
--      private schema, so every dump carries it.
--      private.restore_extras_refresh() rewrites it from the catalogs: nightly
--      (pg_cron), before each backup (backup.yml) and at the end of this file.
--      It leaves the row alone on a restored copy that has not been repaired
--      yet, where the catalogs are the wrong side; and on a repaired copy
--      until that copy is made production (5 below), because until then the
--      row is the only record of what the backup's database held, and a
--      rewrite would have the check compare the copy with itself.
--   2. private.restore_repair(): run right after a restore, in the same
--      transaction, by the migration owner. It sets every privilege back to
--      what the row holds, makes the triggers and policies this database lacks,
--      creates the generated vault secrets that are missing (or cannot be
--      read), records the migrations as applied and schedules the jobs that
--      are not here. It makes nothing that is already there and deletes
--      nothing but a generated secret that cannot be read, so on a healthy
--      database it changes nothing.
--   3. private.restore_check(): says whether this database has everything the
--      row describes, and names what it lacks. The restore check of backup.yml
--      and the guide both end with it.
--   4. public.set_project_url (rebuilt from migration 22): image links under
--      the address this database had before move to the new address, and only
--      what is still foreign after that is cleared.
--   5. meta.production_ref (the production project's name), with
--      private.is_production() for the five functions that asked (rebuilt from
--      migration 86, one line each) and private.become_production(ref), which a
--      person runs once on the copy that replaces production.
--   6. meta.schema_version 2.83.
--
-- Not brought back, by choice: the values of the old secrets. The generated
-- ones are made anew (both sides read them from the vault, so nothing else
-- changes; unsubscribe links in emails sent before the restore stop working),
-- and three are a person's to give again: the GitHub token of runbook section
-- 10, each organizer's Eventbrite connection, and import_feed_url (written by
-- migrate.yml on the next push). Copying decrypted secrets or the project's
-- vault key into the backup would bring them back, and is not done: the backup
-- would then hold credentials that act, not only data.
--
-- Idempotent. Nothing here is reachable by a client role. Verified by
-- supabase/tests/restore_support.sql, which does inside its transaction what a
-- restore does (the objects gone, the default grants back), runs the repair and
-- compares the catalogs with what they held before; a later migration that
-- adds a policy, a trigger, a grant or a vault secret, or an image column, is
-- covered or caught there. backup.yml proves the same on a real restore of each
-- backup it checks.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. The row every dump carries
-- ---------------------------------------------------------------------------
create table if not exists private.restore_extras (
  id         smallint primary key default 1,
  made_at    timestamptz not null default now(),
  objects    jsonb not null default '[]'::jsonb,
  acls       jsonb not null default '[]'::jsonb,
  migrations jsonb not null default '[]'::jsonb,
  expect     jsonb not null default '{}'::jsonb,
  pending    jsonb not null default '[]'::jsonb,
  jobs       jsonb not null default '[]'::jsonb,
  restored_at timestamptz,
  constraint restore_extras_one_row check (id = 1),
  constraint restore_extras_objects check (jsonb_typeof(objects) = 'array'),
  constraint restore_extras_acls check (jsonb_typeof(acls) = 'array'),
  constraint restore_extras_migrations check (jsonb_typeof(migrations) = 'array'),
  constraint restore_extras_expect check (jsonb_typeof(expect) = 'object'),
  constraint restore_extras_pending check (jsonb_typeof(pending) = 'array'),
  constraint restore_extras_jobs check (jsonb_typeof(jobs) = 'array')
);
-- Staging was given earlier drafts of this table by branch runs on Dec 23 and 24, 2026, before
-- the jobs column and the restored_at column existed. These statements bring that table up to
-- the definition above; on any other database they do nothing.
alter table private.restore_extras add column if not exists jobs jsonb not null default '[]'::jsonb;
alter table private.restore_extras add column if not exists restored_at timestamptz;
do $$
begin
  if not exists (select 1 from pg_catalog.pg_constraint c
                  where c.conrelid = 'private.restore_extras'::regclass and c.conname = 'restore_extras_jobs') then
    alter table private.restore_extras add constraint restore_extras_jobs check (jsonb_typeof(jobs) = 'array');
  end if;
end $$;
comment on table private.restore_extras is
  'Migration 87: one row. objects: the triggers and policies this repository''s migrations made in the auth, storage and realtime schemas, each with the statement that makes it (a schema dump leaves those schemas out). acls: who holds which privilege on each table, view, sequence, column and function of public and private, on the two schemas, and what new objects of the migration owner get by default (a dump holds no REVOKE for what a new project grants by default). jobs: the migration owner''s pg_cron jobs, each with its name, schedule, command and whether it is on (a dump has no row of cron.job, the extension''s own table). migrations: the applied migration versions (a dump leaves supabase_migrations out). expect: counts of what the database held (private.restore_counts), for private.restore_check(). pending: what the last private.restore_repair() could not make or set; while it is not empty the row is not rewritten. restored_at: when private.restore_repair() repaired this database as a restored copy (one it had restore work on); while it is set the row is not rewritten either, so that private.restore_check() goes on comparing the copy with what its backup''s database held, until private.become_production() clears it. private.restore_extras_refresh(true), by hand, rewrites the row on such a copy all the same and leaves the mark. On a copy that will never be production (a rehearsal), update private.restore_extras set restored_at = null where id = 1 ends the hold by hand. Written by private.restore_extras_refresh(), read by private.restore_repair() after a restore. No client role reaches it.';
alter table private.restore_extras enable row level security;
revoke all on private.restore_extras from public, anon, authenticated, service_role;

-- What is in the catalogs now. search_path is empty so that every name in the statements comes
-- out with its schema (public.handle_new_user(), auth.uid(), storage.foldername(name)): they must
-- mean the same in whatever session runs them after a restore.
--   policies: every policy on a table of the three schemas (the platform ships none of its own).
--   triggers: those whose function is ours (public or private); the platform's own triggers on
--             its tables call functions of its own schemas and come with the platform.
create or replace function private.restore_extras_scan()
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(o.obj order by o.ord), '[]'::jsonb)
    from (
      select format('1 %s.%s %s', n.nspname, c.relname, p.polname) as ord,
             jsonb_build_object(
               'kind', 'policy', 'schema', n.nspname, 'table', c.relname, 'name', p.polname,
               'sql', format('create policy %I on %I.%I as %s for %s to %s%s%s',
                        p.polname, n.nspname, c.relname,
                        case when p.polpermissive then 'permissive' else 'restrictive' end,
                        case p.polcmd when 'r' then 'select' when 'a' then 'insert' when 'w' then 'update'
                                      when 'd' then 'delete' else 'all' end,
                        case when p.polroles = '{0}'::oid[] then 'public'
                             else (select string_agg(quote_ident(r.rolname), ', ' order by r.rolname)
                                     from pg_catalog.pg_roles r where r.oid = any (p.polroles)) end,
                        case when p.polqual is not null
                             then ' using (' || pg_catalog.pg_get_expr(p.polqual, p.polrelid) || ')' else '' end,
                        case when p.polwithcheck is not null
                             then ' with check (' || pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid) || ')' else '' end)) as obj
        from pg_catalog.pg_policy p
        join pg_catalog.pg_class c on c.oid = p.polrelid
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
       where n.nspname in ('auth', 'storage', 'realtime')
      union all
      select format('2 %s.%s %s', n.nspname, c.relname, t.tgname),
             jsonb_build_object(
               'kind', 'trigger', 'schema', n.nspname, 'table', c.relname, 'name', t.tgname,
               'sql', pg_catalog.pg_get_triggerdef(t.oid), 'enabled', t.tgenabled::text)
        from pg_catalog.pg_trigger t
        join pg_catalog.pg_class c on c.oid = t.tgrelid
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
        join pg_catalog.pg_proc f on f.oid = t.tgfoid
        join pg_catalog.pg_namespace fn on fn.oid = f.pronamespace
       where not t.tgisinternal and t.tgparentid = 0
         and n.nspname in ('auth', 'storage', 'realtime')
         and fn.nspname in ('public', 'private')
    ) o;
$$;
comment on function private.restore_extras_scan() is
  'Migration 87, migration owner only: the policies on tables of the auth, storage and realtime schemas and the triggers there that call a function of ours, each as {kind, schema, table, name, sql} (triggers also enabled) with every name schema-qualified. Reads the catalogs only.';

-- One list of privileges as {grantee: 'PRIVILEGE+PRIVILEGE*'} (a * marks one held with grant
-- option; PUBLIC is everyone), without the owner's own entry: an owner holds everything and no
-- restore changes that.
create or replace function private.restore_acl(p_acl aclitem[], p_owner oid)
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_object_agg(g.who, g.privs), '{}'::jsonb)
    from (select x.who, string_agg(x.priv || case when x.grantable then '*' else '' end, '+' order by x.priv) as privs
            from (select case when a.grantee = 0 then 'PUBLIC' else pg_catalog.pg_get_userbyid(a.grantee)::text end as who,
                         a.privilege_type as priv, bool_or(a.is_grantable) as grantable
                    from pg_catalog.aclexplode(p_acl) a
                   where a.grantee <> p_owner
                   group by 1, 2) x
           group by x.who) g;
$$;
comment on function private.restore_acl(aclitem[], oid) is
  'Migration 87, migration owner only: one list of privileges as {grantee: privileges joined by +, a * after one held with grant option}, without the owner''s own entry.';

-- The privileges something has now, in that form, or null when it is not in this database.
--   p_k  n schema            p_o its name
--        r table or view     p_o schema.name
--        S sequence          p_o schema.name
--        c column            p_o schema.table, p_c the column
--        f function          p_o schema.name(argument types)
--        d what a new object of the migration owner (the owner of private.restore_extras,
--          whoever calls) gets by default: p_o the schema ('' for everywhere), p_c the kind
--          (r tables, S sequences, f functions, T types)
create or replace function private.restore_acl_now(p_k text, p_o text, p_c text)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v     jsonb;
  v_rel regclass;
  v_fn  regprocedure;
  v_me  oid;
begin
  if p_k = 'n' then
    select private.restore_acl(coalesce(n.nspacl, pg_catalog.acldefault('n', n.nspowner)), n.nspowner) into v
      from pg_catalog.pg_namespace n where n.nspname = p_o;
  elsif p_k in ('r', 'S') then
    v_rel := to_regclass(p_o);
    select private.restore_acl(coalesce(c.relacl, pg_catalog.acldefault(case when c.relkind = 'S' then 's' else 'r' end::"char",
                                                                        c.relowner)), c.relowner)
      into v from pg_catalog.pg_class c where c.oid = v_rel;
  elsif p_k = 'c' then
    v_rel := to_regclass(p_o);
    select private.restore_acl(a.attacl, c.relowner) into v
      from pg_catalog.pg_attribute a join pg_catalog.pg_class c on c.oid = a.attrelid
     where a.attrelid = v_rel and a.attname = p_c and a.attnum > 0 and not a.attisdropped;
  elsif p_k = 'f' then
    v_fn := to_regprocedure(p_o);
    select private.restore_acl(coalesce(p.proacl, pg_catalog.acldefault('f', p.proowner)), p.proowner) into v
      from pg_catalog.pg_proc p where p.oid = v_fn;
  elsif p_k = 'd' and p_c in ('r', 'S', 'f', 'T') then
    select c.relowner into v_me from pg_catalog.pg_class c where c.oid = 'private.restore_extras'::regclass;
    select private.restore_acl(d.defaclacl, d.defaclrole) into v
      from pg_catalog.pg_default_acl d left join pg_catalog.pg_namespace n on n.oid = d.defaclnamespace
     where d.defaclrole = v_me and d.defaclobjtype::text = p_c and coalesce(n.nspname, '') = p_o;
    if not found then
      if p_o = '' then
        -- nothing set for everywhere: PostgreSQL's own default applies
        v := private.restore_acl(pg_catalog.acldefault(case p_c when 'S' then 's' else p_c end::"char", v_me), v_me);
      elsif exists (select 1 from pg_catalog.pg_namespace n where n.nspname = p_o) then
        v := '{}'::jsonb;   -- nothing is added in this schema
      end if;
    end if;
  end if;
  return v;
end $$;
comment on function private.restore_acl_now(text, text, text) is
  'Migration 87, migration owner only: the privileges on a schema (n), table or view (r), sequence (S), column (c), function (f), or the migration owner''s default privileges (d), as private.restore_acl gives them, or null when the object is not here.';

-- The privileges of everything of ours, as [{k, o, c, a}] (k, o, c as restore_acl_now takes
-- them, a the privileges). Objects that belong to an extension are left out. The migration
-- owner's default privileges are saved for every kind and place, set or not: a new project sets
-- some of its own.
create or replace function private.restore_acl_scan()
returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('k', o.k, 'o', o.o, 'c', o.c, 'a', o.a))
                            order by o.k, o.o, o.c), '[]'::jsonb)
    from (
      select 'n' as k, n.nspname::text as o, null::text as c,
             private.restore_acl(coalesce(n.nspacl, pg_catalog.acldefault('n', n.nspowner)), n.nspowner) as a
        from pg_catalog.pg_namespace n
       where n.nspname in ('public', 'private')
      union all
      select case when c.relkind = 'S' then 'S' else 'r' end, format('%I.%I', n.nspname, c.relname), null,
             private.restore_acl(coalesce(c.relacl, pg_catalog.acldefault(case when c.relkind = 'S' then 's' else 'r' end::"char",
                                                                          c.relowner)), c.relowner)
        from pg_catalog.pg_class c
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
       where n.nspname in ('public', 'private') and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
         and not exists (select 1 from pg_catalog.pg_depend d
                          where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
      union all
      select 'c', format('%I.%I', n.nspname, c.relname), a.attname::text, private.restore_acl(a.attacl, c.relowner)
        from pg_catalog.pg_attribute a
        join pg_catalog.pg_class c on c.oid = a.attrelid
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
       where n.nspname in ('public', 'private') and c.relkind in ('r', 'p', 'v', 'm', 'f')
         and a.attacl is not null and a.attnum > 0 and not a.attisdropped
         and not exists (select 1 from pg_catalog.pg_depend d
                          where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
      union all
      select 'f', p.oid::regprocedure::text, null,
             private.restore_acl(coalesce(p.proacl, pg_catalog.acldefault('f', p.proowner)), p.proowner)
        from pg_catalog.pg_proc p
        join pg_catalog.pg_namespace n on n.oid = p.pronamespace
       where n.nspname in ('public', 'private')
         and not exists (select 1 from pg_catalog.pg_depend d
                          where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
      union all
      select 'd', w.o, t.c, private.restore_acl_now('d', w.o, t.c)
        from (values (''), ('public'), ('private')) w(o)
       cross join (values ('r'), ('S'), ('f'), ('T')) t(c)
    ) o;
$$;
comment on function private.restore_acl_scan() is
  'Migration 87, migration owner only: the privileges on the public and private schemas and on every table, view, sequence, column (with privileges of its own) and function in them that belongs to no extension, and the migration owner''s default privileges there and everywhere, as [{k, o, c, a}]. Reads the catalogs only.';

-- The statements that take something from the privileges it has now (p_now) to the saved ones
-- (p_saved): one revoke and one grant for each grantee at most, and the same for a grant option.
create or replace function private.restore_acl_statements(p_k text, p_o text, p_c text, p_now jsonb, p_saved jsonb)
returns setof text language plpgsql stable set search_path = '' as $$
declare
  v_pre   text := '';
  v_on    text;
  v_col   text := '';
  v_who   text;
  v_to    text;
  v_p     text;
  v_base  text;
  v_now   text[];
  v_saved text[];
  v_rev   text[];
  v_opt   text[];
  v_gr    text[];
  v_gro   text[];
begin
  if p_k = 'n' then
    v_on := format(' on schema %I', p_o);
  elsif p_k = 'r' then
    v_on := ' on table ' || to_regclass(p_o)::text;
  elsif p_k = 'S' then
    v_on := ' on sequence ' || to_regclass(p_o)::text;
  elsif p_k = 'c' then
    v_on := ' on table ' || to_regclass(p_o)::text;
    v_col := format(' (%I)', p_c);
  elsif p_k = 'f' then
    v_on := ' on routine ' || to_regprocedure(p_o)::text;
  elsif p_k = 'd' then
    v_pre := format('alter default privileges for role %I%s ',
                    (select pg_catalog.pg_get_userbyid(c.relowner) from pg_catalog.pg_class c
                      where c.oid = 'private.restore_extras'::regclass),
                    case when p_o <> '' then format(' in schema %I', p_o) else '' end);
    v_on := ' on ' || case p_c when 'r' then 'tables' when 'S' then 'sequences' when 'f' then 'functions' when 'T' then 'types' end;
  end if;
  if v_on is null then
    return;
  end if;
  for v_who in select u.k from (select jsonb_object_keys(p_now) as k union select jsonb_object_keys(p_saved)) u order by 1 loop
    v_to := case when v_who = 'PUBLIC' then 'public' else format('%I', v_who) end;
    v_now := coalesce(string_to_array(p_now ->> v_who, '+'), '{}');
    v_saved := coalesce(string_to_array(p_saved ->> v_who, '+'), '{}');
    v_rev := '{}'; v_opt := '{}'; v_gr := '{}'; v_gro := '{}';
    foreach v_p in array v_now loop
      v_base := rtrim(v_p, '*');
      if v_p = any (v_saved) or (v_base || '*') = any (v_saved) then
        null;                                     -- saved as it is, or saved with a grant option (given below)
      elsif v_base = any (v_saved) then
        v_opt := v_opt || (v_base || v_col);      -- only the grant option goes
      else
        v_rev := v_rev || (v_base || v_col);
      end if;
    end loop;
    foreach v_p in array v_saved loop
      v_base := rtrim(v_p, '*');
      if v_p = any (v_now) or (v_p = v_base and (v_base || '*') = any (v_now)) then
        null;
      elsif v_p = v_base then
        v_gr := v_gr || (v_base || v_col);
      else
        v_gro := v_gro || (v_base || v_col);
      end if;
    end loop;
    if cardinality(v_rev) > 0 then
      return next v_pre || 'revoke ' || array_to_string(v_rev, ', ') || v_on || ' from ' || v_to;
    end if;
    if cardinality(v_opt) > 0 then
      return next v_pre || 'revoke grant option for ' || array_to_string(v_opt, ', ') || v_on || ' from ' || v_to;
    end if;
    if cardinality(v_gr) > 0 then
      return next v_pre || 'grant ' || array_to_string(v_gr, ', ') || v_on || ' to ' || v_to;
    end if;
    if cardinality(v_gro) > 0 then
      return next v_pre || 'grant ' || array_to_string(v_gro, ', ') || v_on || ' to ' || v_to || ' with grant option';
    end if;
  end loop;
end $$;
comment on function private.restore_acl_statements(text, text, text, jsonb, jsonb) is
  'Migration 87, migration owner only: the revoke and grant statements that take an object (k, o, c as private.restore_acl_now takes them) from the privileges p_now to p_saved. Runs nothing.';

-- A few counts a restored database must show again: what the schema file and the data file bring
-- back (tables, functions, policies and triggers of ours, the tables sent to Realtime, scheduled
-- jobs, buckets) and the extensions. Counts and extension names only, never a row. Objects that
-- belong to an extension are left out: their number goes with the extension's version.
create or replace function private.restore_counts()
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v jsonb;
  n bigint;
begin
  v := jsonb_build_object(
    'tables', (select count(*) from pg_catalog.pg_class c join pg_catalog.pg_namespace s on s.oid = c.relnamespace
                where s.nspname in ('public', 'private') and c.relkind in ('r', 'p')
                  and not exists (select 1 from pg_catalog.pg_depend d
                                   where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')),
    'functions', (select count(*) from pg_catalog.pg_proc p join pg_catalog.pg_namespace s on s.oid = p.pronamespace
                   where s.nspname in ('public', 'private')
                     and not exists (select 1 from pg_catalog.pg_depend d
                                      where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')),
    'policies', (select count(*) from pg_catalog.pg_policy p join pg_catalog.pg_class c on c.oid = p.polrelid
                   join pg_catalog.pg_namespace s on s.oid = c.relnamespace
                  where s.nspname in ('public', 'private')),
    'triggers', (select count(*) from pg_catalog.pg_trigger t join pg_catalog.pg_class c on c.oid = t.tgrelid
                   join pg_catalog.pg_namespace s on s.oid = c.relnamespace
                  where s.nspname in ('public', 'private') and not t.tgisinternal),
    'realtime_tables', (select count(*) from pg_catalog.pg_publication_tables t where t.pubname = 'supabase_realtime'),
    'extensions', (select coalesce(jsonb_agg(e.extname order by e.extname), '[]'::jsonb) from pg_catalog.pg_extension e));
  if to_regclass('cron.job') is not null then
    select count(*) into n from cron.job;
    v := v || jsonb_build_object('cron_jobs', n);
  end if;
  if to_regclass('storage.buckets') is not null then
    select count(*) into n from storage.buckets;
    v := v || jsonb_build_object('buckets', n);
  end if;
  return v;
end $$;
comment on function private.restore_counts() is
  'Migration 87, migration owner only: counts of tables, functions, policies and triggers in the public and private schemas (extension members left out), tables in the supabase_realtime publication, pg_cron jobs and storage buckets, and the extension names. Saved by restore_extras_refresh, compared by restore_check.';

-- The generated secrets: 32 random bytes each, made by a migration and read from the vault by
-- both sides every time (the database sends them in a header, the Edge Function checks them
-- through a *_verify_secret function), so a new value needs no other change. One exception a
-- person notices: unsubscribe links in emails sent before a restore were signed with the old
-- notify_unsubscribe_secret and stop working.
create or replace function private.restore_generated_secrets()
returns table (name text, note text) language sql immutable set search_path = '' as $$
  values ('import_feed_secret',        'Shared secret between pg_cron and the import-feed Edge Function (D-037)'),
         ('collector_secret',          'Shared secret between the collector jobs and the collector Edge Function (D-040, D-041)'),
         ('image_guard_secret',        'Shared secret between the database and the image-guard Edge Function (migration 52)'),
         ('notify_unsubscribe_secret', 'Signs the unsubscribe links in notification emails (migration 55)'),
         ('notify_worker_secret',      'Shared secret between the database and the send-notifications Edge Function (migration 55)'),
         ('stripe_dispatch_secret',    'Shared secret between the database and the stripe-checkout Edge Function (migration 60)'),
         ('recs_embed_secret',         'Shared secret between the database and the recs-embed Edge Function (migration 67)'),
         ('scorecard_secret',          'Shared secret between the database and the weekly-scorecard Edge Function (migration 67)'),
         ('account_deletion_secret',   'Shared secret between the database and the delete-account sweep (migration 77)');
$$;
comment on function private.restore_generated_secrets() is
  'Migration 87, migration owner only: the vault secrets the migrations generate (name and description). private.restore_repair() makes the missing ones; the test checks the list against the functions that read the vault.';

-- A restored copy that restore_repair() has not seen: the row is here (it came with the data)
-- and the vault holds none of the generated secrets (a dump has no vault rows), or there is no
-- vault at all. Every database built by the migrations has all of them, so this is never true
-- on a healthy one. There the catalogs lack the very things the row describes, so nothing may
-- overwrite it.
create or replace function private.restore_is_unrepaired()
returns boolean language plpgsql stable set search_path = '' as $$
begin
  if not exists (select 1 from private.restore_extras e where e.id = 1) then
    return false;
  end if;
  if to_regclass('vault.secrets') is null then
    return true;
  end if;
  return not exists (select 1 from vault.secrets s
                      where s.name in (select g.name from private.restore_generated_secrets() g));
end $$;
comment on function private.restore_is_unrepaired() is
  'Migration 87, migration owner only: true on a restored copy that private.restore_repair() has not been run on (private.restore_extras has its row and the vault holds none of the generated secrets, or there is no vault).';

-- The row is rewritten from the catalogs, except where the catalogs are the wrong side:
--   not_repaired   a restored copy before the repair: it lacks the very things the row describes;
--   pending        the repair left something unmade, and the row is where its statement is kept;
--   restored_copy  a repaired copy that is not production yet. What such a copy lacks and no
--                  repair makes (a table or an extension fewer than saved, migrations the history
--                  could not take) is known from the row alone, and the nightly run would
--                  otherwise erase it within a day. private.become_production() ends this, after
--                  its check; restore_extras_refresh(true) is a person's way to say, having read
--                  private.restore_check(), that the copy is right as it is now (after a
--                  migration newer than the backup, say). It rewrites the row and leaves the mark.
-- (The form without the argument, which staging was given by a branch run, goes first: beside the
-- one with a default it would make every call without arguments ambiguous.)
drop function if exists private.restore_extras_refresh();
create or replace function private.restore_extras_refresh(p_accept_copy boolean default false)
returns jsonb language plpgsql set search_path = '' as $$
declare
  v_objects jsonb;
  v_acls    jsonb;
  v_migs    jsonb := '[]'::jsonb;
  v_jobs    jsonb := '[]'::jsonb;
begin
  if private.restore_is_unrepaired() then
    return jsonb_build_object('kept', true, 'why', 'not_repaired');
  end if;
  if exists (select 1 from private.restore_extras e where e.id = 1 and jsonb_array_length(e.pending) > 0) then
    return jsonb_build_object('kept', true, 'why', 'pending');
  end if;
  if p_accept_copy is not true
     and exists (select 1 from private.restore_extras e where e.id = 1 and e.restored_at is not null) then
    return jsonb_build_object('kept', true, 'why', 'restored_copy');
  end if;
  v_objects := private.restore_extras_scan();
  v_acls := private.restore_acl_scan();
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    -- to_jsonb: the name column is the CLI's and may be missing on an old history table.
    execute $q$select coalesce(jsonb_agg(jsonb_build_object('version', h.version, 'name', to_jsonb(h) ->> 'name')
                                         order by h.version), '[]'::jsonb)
                 from supabase_migrations.schema_migrations h$q$ into v_migs;
  end if;
  -- The jobs of the migration owner (the owner of this table, whoever calls): the ones a restore
  -- by that role can schedule again as they were. A job without a name cannot be told from
  -- another and is left to the count in expect.
  if to_regclass('cron.job') is not null then
    select coalesce(jsonb_agg(jsonb_build_object('name', j.jobname, 'schedule', j.schedule, 'command', j.command,
                                                 'active', j.active) order by j.jobname), '[]'::jsonb)
      into v_jobs
      from cron.job j
     where j.jobname is not null
       and j.username = (select pg_catalog.pg_get_userbyid(c.relowner) from pg_catalog.pg_class c
                          where c.oid = 'private.restore_extras'::regclass);
  end if;
  insert into private.restore_extras (id, made_at, objects, acls, jobs, migrations, expect)
  values (1, now(), v_objects, v_acls, v_jobs, v_migs, private.restore_counts())
    on conflict (id) do update
       set made_at = excluded.made_at, objects = excluded.objects, acls = excluded.acls, jobs = excluded.jobs,
           migrations = excluded.migrations, expect = excluded.expect;
  return jsonb_build_object('kept', false, 'objects', jsonb_array_length(v_objects),
                            'privileges', jsonb_array_length(v_acls), 'jobs', jsonb_array_length(v_jobs),
                            'migrations', jsonb_array_length(v_migs));
end $$;
comment on function private.restore_extras_refresh(boolean) is
  'Migration 87, migration owner only (pg_cron nightly, backup.yml before it dumps): rewrites private.restore_extras from the catalogs, cron.job, the migration history and private.restore_counts(). Returns {kept: false, objects, privileges, jobs, migrations}, or {kept: true, why} with nothing written: not_repaired on a restored copy before private.restore_repair(), pending while the last repair left something unmade (run it again; to give one up, set pending to ''[]'' and, on a restored copy, then run private.restore_extras_refresh(true)), restored_copy on a repaired copy that private.become_production() has not made production yet. restore_extras_refresh(true), by hand only, rewrites the row on such a copy all the same (the copy is taken as right as it is now; the mark stays).';

-- ---------------------------------------------------------------------------
-- 2. The repair, run once after a restore
-- ---------------------------------------------------------------------------
create or replace function private.restore_repair()
returns jsonb language plpgsql set search_path = '' as $$
declare
  v_row      private.restore_extras%rowtype;
  v_restored boolean := private.restore_is_unrepaired();
  v_o        jsonb;
  v_rel      regclass;
  v_s        record;
  v_ok       boolean;
  v_pol      integer := 0;
  v_trg      integer := 0;
  v_wait     integer := 0;
  v_sec      integer := 0;
  v_mig      integer := 0;
  v_cron     integer;
  v_j        jsonb;
  v_jobs     integer := 0;
  v_bad      jsonb := '[]'::jsonb;
  v_sec_bad  text[] := '{}';
  v_hist_err text;
  v_col      text;
  v_a        jsonb;
  v_now      jsonb;
  v_stmt     text;
  v_acl      integer := 0;
  v_acl_gone integer := 0;
  v_marked   boolean;
begin
  select * into v_row from private.restore_extras e where e.id = 1;
  if not found then
    raise exception 'private.restore_extras is empty: this database was not restored from a backup made after migration 87'
      using errcode = 'no_data_found';
  end if;

  -- 0. Privileges, first: until this is done a restored copy is open (see the header). Each
  --    object whose privileges differ from the saved ones is taken back to them, all of its
  --    statements or none; one that stays different is kept in pending with the error's code.
  --    An object the row knows and this database does not have is counted and left. Columns
  --    come last: taking a privilege from a table takes the same one from each of its columns,
  --    so a column's own grants are only safe to compare once its table is done.
  for v_a in select x.value from jsonb_array_elements(v_row.acls) with ordinality x(value, n)
              order by (x.value ->> 'k' = 'c'), x.n loop
    v_now := private.restore_acl_now(v_a ->> 'k', v_a ->> 'o', v_a ->> 'c');
    if v_now is null then
      v_acl_gone := v_acl_gone + 1;
    elsif v_now <> v_a -> 'a' then
      begin
        for v_stmt in select t from private.restore_acl_statements(v_a ->> 'k', v_a ->> 'o', v_a ->> 'c', v_now, v_a -> 'a') t loop
          execute v_stmt;
        end loop;
        if private.restore_acl_now(v_a ->> 'k', v_a ->> 'o', v_a ->> 'c') is distinct from v_a -> 'a' then
          raise exception 'unchanged' using errcode = 'insufficient_privilege';
        end if;
        v_acl := v_acl + 1;
      exception when others then
        v_bad := v_bad || jsonb_build_array(jsonb_build_object(
          'kind', 'privileges', 'name', concat_ws(' ', v_a ->> 'k', v_a ->> 'o', v_a ->> 'c'), 'error', sqlstate));
      end;
    end if;
  end loop;

  -- 1. Triggers and policies: only the missing ones, each by the statement saved for it. One
  --    that cannot be made is kept in pending with the error's code, and the rest go on. So is
  --    one whose table is not in this database (counted in tables_missing too): a service of
  --    the platform makes its own tables a little after it starts (Realtime and
  --    realtime.messages), and until the object is made the row must not be rewritten from the
  --    catalogs, or the saved statement would be gone with the next nightly run.
  for v_o in select x.value from jsonb_array_elements(v_row.objects) x loop
    v_rel := to_regclass(format('%I.%I', v_o ->> 'schema', v_o ->> 'table'));
    if v_rel is null then
      v_wait := v_wait + 1;
      v_bad := v_bad || jsonb_build_array(v_o || jsonb_build_object('error', 'no table'));
    elsif v_o ->> 'kind' = 'policy' and (v_o ->> 'sql') ~ '^create policy ' then
      if not exists (select 1 from pg_catalog.pg_policy p
                      where p.polrelid = v_rel and p.polname = v_o ->> 'name') then
        begin
          execute v_o ->> 'sql';
          v_pol := v_pol + 1;
        exception when others then
          v_bad := v_bad || jsonb_build_array(v_o || jsonb_build_object('error', sqlstate));
        end;
      end if;
    elsif v_o ->> 'kind' = 'trigger' and (v_o ->> 'sql') ~ '^CREATE (CONSTRAINT )?TRIGGER ' then
      if not exists (select 1 from pg_catalog.pg_trigger t
                      where t.tgrelid = v_rel and t.tgname = v_o ->> 'name' and not t.tgisinternal) then
        begin
          execute v_o ->> 'sql';
          if v_o ->> 'enabled' in ('D', 'A', 'R') then
            execute format('alter table %s %s trigger %I', v_rel,
                           case v_o ->> 'enabled' when 'D' then 'disable' when 'A' then 'enable always'
                                                  else 'enable replica' end,
                           v_o ->> 'name');
          end if;
          v_trg := v_trg + 1;
        exception when others then
          v_bad := v_bad || jsonb_build_array(v_o || jsonb_build_object('error', sqlstate));
        end;
      end if;
    else
      v_bad := v_bad || jsonb_build_array(v_o || jsonb_build_object('error', 'not a policy or a trigger'));
    end if;
  end loop;

  -- 2. The generated secrets: made when missing. One that is there but cannot be read (a copy
  --    made by other means, with rows encrypted under another project's key) is made anew: it
  --    is of no use, and both sides read the new value from here. One that cannot be made is
  --    named with the error's code, and restore_check() names it too.
  if to_regclass('vault.secrets') is not null then
    for v_s in select g.name, g.note from private.restore_generated_secrets() g loop
      begin
        select d.decrypted_secret is not null into v_ok from vault.decrypted_secrets d where d.name = v_s.name;
        v_ok := coalesce(v_ok, false);
      exception when others then
        v_ok := false;
      end;
      if not v_ok then
        begin
          delete from vault.secrets x where x.name = v_s.name;
          perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), v_s.name, v_s.note);
          v_sec := v_sec + 1;
        exception when others then
          v_sec_bad := v_sec_bad || format('%s: %s', v_s.name, sqlstate);
        end;
      end if;
    end loop;
  end if;

  -- 3. The migration history, in the shape the Supabase CLI makes it (version, statements, name).
  --    Only versions it lacks are added. Migrations applied after the row was last written are
  --    not in it and run again on the next push; every migration here can be run twice.
  if jsonb_array_length(v_row.migrations) > 0 then
    begin
      if to_regclass('supabase_migrations.schema_migrations') is null then
        if not exists (select 1 from pg_catalog.pg_namespace n where n.nspname = 'supabase_migrations') then
          execute 'create schema supabase_migrations';
        end if;
        execute 'create table supabase_migrations.schema_migrations (version text not null primary key)';
      end if;
      foreach v_col in array array['statements text[]', 'name text'] loop
        if not exists (select 1 from pg_catalog.pg_attribute a
                        where a.attrelid = 'supabase_migrations.schema_migrations'::regclass
                          and a.attname = split_part(v_col, ' ', 1) and not a.attisdropped) then
          execute 'alter table supabase_migrations.schema_migrations add column ' || v_col;
        end if;
      end loop;
      execute $q$insert into supabase_migrations.schema_migrations (version, name)
                 select m ->> 'version', m ->> 'name' from jsonb_array_elements($1) m
                  where m ->> 'version' ~ '^[0-9]{1,20}$'
                 on conflict (version) do nothing$q$ using v_row.migrations;
      get diagnostics v_mig = row_count;
    exception when others then
      v_mig := 0;
      v_hist_err := sqlstate;
    end;
  end if;

  -- 4. The scheduled jobs. A dump has none of them (cron.job is pg_cron's own table, and no
  --    project role may write to it), so each saved job that the caller does not have here
  --    under its name is scheduled again, switched off if it was saved so; cron.schedule also
  --    tells the scheduler, when the transaction commits. A job that is here is left as it is.
  --    One that cannot be scheduled is kept in pending with the error's code.
  for v_j in select x.value from jsonb_array_elements(v_row.jobs) with ordinality x(value, n) order by x.n loop
    begin
      if not exists (select 1 from cron.job c where c.jobname = v_j ->> 'name' and c.username = current_user) then
        perform cron.schedule(v_j ->> 'name', v_j ->> 'schedule', v_j ->> 'command');
        if v_j ->> 'active' = 'false' then
          perform cron.alter_job(c.jobid, active := false)
             from cron.job c where c.jobname = v_j ->> 'name' and c.username = current_user;
        end if;
        v_jobs := v_jobs + 1;
      end if;
    exception when others then
      v_bad := v_bad || jsonb_build_array(jsonb_build_object('kind', 'job', 'name', v_j ->> 'name', 'error', sqlstate));
    end;
  end loop;
  if to_regclass('cron.job') is not null then
    select count(*) into v_cron from cron.job;
  end if;

  -- A restored copy is marked as one, so that the row outlives the nightly rewrite until the
  -- copy is made production. A restored copy is an unrepaired database on which this run had
  -- restore work: a privilege it set, a policy, a trigger or a job it made, a migration it
  -- recorded, or one of those it could not make or set (kept in pending). Every restore has
  -- such work: a dump holds no job and no history, and a new project's grants are not the
  -- saved ones. A database that lost its nine secrets some other way and holds everything else
  -- the row describes is no copy: the nine are made and nothing is held. A later run here (no
  -- longer unrepaired: the secrets exist) leaves the mark as it is.
  v_marked := v_restored and (v_acl > 0 or v_pol > 0 or v_trg > 0 or v_mig > 0 or v_jobs > 0
                              or jsonb_array_length(v_bad) > 0);
  update private.restore_extras e
     set pending = v_bad, restored_at = case when v_marked then now() else e.restored_at end
   where e.id = 1 and (v_marked or e.pending is distinct from v_bad);

  return jsonb_build_object(
    'restored_copy', v_marked, 'saved_at', v_row.made_at,
    'privileges_set', v_acl, 'privileges_not_here', v_acl_gone,
    'policies_made', v_pol, 'triggers_made', v_trg, 'tables_missing', v_wait,
    'not_made', (select coalesce(jsonb_agg(case b ->> 'kind'
                                             when 'privileges' then format('privileges of %s: %s', b ->> 'name', b ->> 'error')
                                             when 'job' then format('job %s: %s', b ->> 'name', b ->> 'error')
                                             else format('%s %s on %s.%s: %s', b ->> 'kind', b ->> 'name', b ->> 'schema',
                                                         b ->> 'table', b ->> 'error') end), '[]'::jsonb)
                   from jsonb_array_elements(v_bad) b),
    'secrets_made', v_sec, 'secrets_failed', to_jsonb(v_sec_bad),
    'migrations_recorded', v_mig, 'history_error', v_hist_err,
    'jobs_made', v_jobs, 'cron_jobs', v_cron);
end $$;
comment on function private.restore_repair() is
  'Migration 87, migration owner only, run right after a restore, in the same transaction (docs/ops/backup-restore.md): sets the privileges on everything in public and private back to the saved ones, makes the triggers and policies of private.restore_extras that are missing, the generated vault secrets that are missing or unreadable, records the saved migration versions as applied and schedules the saved pg_cron jobs that are not here. Makes nothing that exists. Returns counts and names, never a secret: {restored_copy, saved_at, privileges_set, privileges_not_here, policies_made, triggers_made, tables_missing, not_made, secrets_made, secrets_failed, migrations_recorded, history_error, jobs_made, cron_jobs}. What it could not make or set is named in not_made with the error''s code (no table: its table is not in this database yet) and kept in pending for the next run; a secret or the history that could not be written is named in secrets_failed or history_error and the rest still goes on. On a restored copy (restored_copy true: the vault held none of the generated secrets, and besides them there was a privilege to set or an object or a job to make, done or not, or a migration that this run recorded) it also sets restored_at in the row, which holds the row as the backup made it until private.become_production(). Then run private.restore_check().';

-- Does this database have everything the saved row describes? problems names what it lacks:
-- privileges that differ, objects, secrets and jobs (by name), unrecorded migrations (a number)
-- and counts that are lower than saved. notes says what a person still has to give again. Never a
-- value.
create or replace function private.restore_check()
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_row  private.restore_extras%rowtype;
  v_now  jsonb := private.restore_counts();
  v_o    jsonb;
  v_rel  regclass;
  v_s    record;
  v_k    record;
  v_ok   boolean;
  v_n    integer;
  v_bad  text[] := '{}';
  v_note text[] := '{}';
  v_a    jsonb;
  v_acl  jsonb;
  v_diff integer := 0;
  v_gone integer := 0;
  v_some text[] := '{}';
  v_jobs text[];
begin
  select * into v_row from private.restore_extras e where e.id = 1;
  if not found then
    return jsonb_build_object('ok', false, 'problems', jsonb_build_array('private.restore_extras is empty'),
                              'notes', '[]'::jsonb);
  end if;
  -- Privileges: every object the row knows has exactly the saved ones.
  for v_a in select x.value from jsonb_array_elements(v_row.acls) x loop
    v_acl := private.restore_acl_now(v_a ->> 'k', v_a ->> 'o', v_a ->> 'c');
    if v_acl is null then
      v_gone := v_gone + 1;
    elsif v_acl <> v_a -> 'a' then
      v_diff := v_diff + 1;
      if v_diff <= 5 then
        v_some := v_some || concat_ws(' ', v_a ->> 'k', v_a ->> 'o', v_a ->> 'c');
      end if;
    end if;
  end loop;
  if v_diff > 0 then
    v_bad := v_bad || format('privileges differ from the saved ones on %s objects (%s%s)', v_diff,
                             array_to_string(v_some, ', '), case when v_diff > 5 then ', ...' else '' end);
  end if;
  if v_gone > 0 then
    v_note := v_note || format('%s objects the row holds privileges for are not here', v_gone);
  end if;
  for v_o in select x.value from jsonb_array_elements(v_row.objects) x loop
    v_rel := to_regclass(format('%I.%I', v_o ->> 'schema', v_o ->> 'table'));
    if v_rel is null then
      -- A problem, not a note: the object is not there, whatever the reason. The repair makes it
      -- on its next run, once the table is.
      v_bad := v_bad || format('no table %s.%s here, so %s %s is not made (private.restore_repair() again once the table is there)',
                               v_o ->> 'schema', v_o ->> 'table', v_o ->> 'kind', v_o ->> 'name');
    elsif v_o ->> 'kind' = 'policy' then
      if not exists (select 1 from pg_catalog.pg_policy p where p.polrelid = v_rel and p.polname = v_o ->> 'name') then
        v_bad := v_bad || format('missing policy %s on %s.%s', v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');
      end if;
    elsif not exists (select 1 from pg_catalog.pg_trigger t
                       where t.tgrelid = v_rel and t.tgname = v_o ->> 'name' and not t.tgisinternal) then
      v_bad := v_bad || format('missing trigger %s on %s.%s', v_o ->> 'name', v_o ->> 'schema', v_o ->> 'table');
    end if;
  end loop;

  if to_regclass('vault.secrets') is null then
    v_bad := v_bad || 'no vault here'::text;
  else
    for v_s in select g.name from private.restore_generated_secrets() g loop
      begin
        select d.decrypted_secret is not null into v_ok from vault.decrypted_secrets d where d.name = v_s.name;
        v_ok := coalesce(v_ok, false);
      exception when others then
        v_ok := false;
      end;
      if not v_ok then
        v_bad := v_bad || ('missing or unreadable vault secret ' || v_s.name);
      end if;
    end loop;
    -- What a person gives again (never made here).
    if not exists (select 1 from vault.secrets s where s.name = 'import_feed_url') then
      v_note := v_note || 'import_feed_url is not set: public.import_set_function_url (migrate.yml writes it on a push)'::text;
    end if;
    if not exists (select 1 from vault.secrets s where s.name = 'github_actions_token') then
      v_note := v_note || 'no github_actions_token: production''s job starts need it (docs/ops/runbooks.md section 10)'::text;
    end if;
    if to_regclass('public.feed_sources') is not null then
      select count(*) into v_n from public.feed_sources f
       where f.origin = 'organizer' and f.kind = 'eventbrite' and f.organizer_id is not null
         and f.organizer_stopped_at is null
         and not exists (select 1 from vault.secrets s where s.name = 'eventbrite:' || f.organizer_id::text);
      if v_n > 0 then
        v_note := v_note || format('%s connected Eventbrite sources have no token here: their organizers connect again', v_n);
      end if;
    end if;
  end if;

  if jsonb_array_length(v_row.migrations) > 0 then
    if to_regclass('supabase_migrations.schema_migrations') is null then
      v_bad := v_bad || format('no migration history here (%s versions saved)', jsonb_array_length(v_row.migrations));
    else
      execute $q$select count(*) from jsonb_array_elements($1) m
                  where not exists (select 1 from supabase_migrations.schema_migrations h
                                     where h.version = m ->> 'version')$q$ into v_n using v_row.migrations;
      if v_n > 0 then
        v_bad := v_bad || format('%s saved migration versions are not recorded here', v_n);
      end if;
    end if;
  end if;

  -- The scheduled jobs: each saved one is the migration owner's here, under its name, with the
  -- saved schedule and command, on or off as saved.
  if jsonb_array_length(v_row.jobs) > 0 then
    if to_regclass('cron.job') is null then
      v_bad := v_bad || format('no pg_cron here (%s scheduled jobs saved)', jsonb_array_length(v_row.jobs));
    else
      select count(*), (array_agg(q.name order by q.name))[1:5] into v_n, v_jobs
        from (select j.value ->> 'name' as name
                from jsonb_array_elements(v_row.jobs) j
               where not exists (select 1 from cron.job c
                                  where c.jobname = j.value ->> 'name' and c.schedule = j.value ->> 'schedule'
                                    and c.command = j.value ->> 'command'
                                    and c.active = (j.value ->> 'active' is distinct from 'false')
                                    and c.username = (select pg_catalog.pg_get_userbyid(t.relowner)
                                                        from pg_catalog.pg_class t
                                                       where t.oid = 'private.restore_extras'::regclass))) q;
      if v_n > 0 then
        v_bad := v_bad || format('%s scheduled jobs are missing or differ from the saved ones (%s%s)', v_n,
                                 array_to_string(v_jobs, ', '), case when v_n > 5 then ', ...' else '' end);
      end if;
    end if;
  end if;

  -- Fewer than the row saved: something did not come back. More: this database has gained
  -- something since (a platform default, a job scheduled after the copy), which is only said.
  for v_k in select e.key, e.value from jsonb_each(v_row.expect) e
              where e.key <> 'extensions' and jsonb_typeof(e.value) = 'number' loop
    if not (v_now ? v_k.key) then
      v_bad := v_bad || format('%s: none here, %s saved', v_k.key, v_k.value);
    elsif (v_now ->> v_k.key)::numeric < (v_k.value #>> '{}')::numeric then
      v_bad := v_bad || format('%s: %s here, %s saved', v_k.key, v_now -> v_k.key, v_k.value);
    elsif (v_now ->> v_k.key)::numeric > (v_k.value #>> '{}')::numeric then
      v_note := v_note || format('%s: %s here, %s saved', v_k.key, v_now -> v_k.key, v_k.value);
    end if;
  end loop;
  for v_k in select x.value #>> '{}' as ext
               from jsonb_array_elements(coalesce(v_row.expect -> 'extensions', '[]'::jsonb)) x loop
    if not (v_now -> 'extensions') ? v_k.ext then
      v_bad := v_bad || ('missing extension ' || v_k.ext);
    end if;
  end loop;

  v_note := v_note || format('this database calls itself %s (public.set_project_url)',
                             coalesce((select m.value from public.meta m where m.key = 'project_url'), 'nothing'));
  if not private.is_production() then
    v_note := v_note || coalesce(
      (select format('this database is not production (production is the project %s): private.become_production makes it so', m.value)
         from public.meta m where m.key = 'production_ref'),
      'this database is not production (meta.production_ref names no project): private.become_production makes it so');
  end if;
  if v_row.restored_at is not null then
    v_note := v_note || 'this is a restored copy: the saved row stays as its backup made it until private.become_production'::text;
  end if;
  return jsonb_build_object('ok', cardinality(v_bad) = 0, 'problems', to_jsonb(v_bad), 'notes', to_jsonb(v_note),
                            'saved_at', v_row.made_at, 'unrepaired', private.restore_is_unrepaired(),
                            'pending', jsonb_array_length(v_row.pending), 'held', v_row.restored_at is not null);
end $$;
comment on function private.restore_check() is
  'Migration 87, migration owner only: compares this database with private.restore_extras. Returns {ok, problems, notes, saved_at, unrepaired, pending, held}: problems names the number of objects whose privileges differ from the saved ones (and the first five), each missing trigger, policy, generated vault secret or extension, each saved trigger or policy whose table is not here, the number of scheduled jobs that are missing or differ (and the first five), the number of unrecorded migrations and each count that is lower than saved; notes lists each count that is higher, what a person gives again (import_feed_url, the GitHub token, Eventbrite connections), the address in meta.project_url, when this database is not production, which project is, and when it is a restored copy whose row is held (held true), that it is. Names and counts only.';

-- ---------------------------------------------------------------------------
-- 3. Image links move with the project address
-- ---------------------------------------------------------------------------
-- p_url moved from under p_from to under p_to (meta.project_url must already be the new
-- address), or null when it does not move: it is not under p_from, the image guard has refused
-- its object, or (p_strict, for a column with a guard) the result is not a public object URL
-- of this project's Storage as public.is_own_storage_url knows them.
create or replace function private.moved_image_url(p_url text, p_from text, p_to text, p_strict boolean)
returns text language plpgsql stable set search_path = '' as $$
declare
  v_new    text;
  v_bucket text;
  v_path   text;
begin
  if p_url is null or p_from is null or p_to is null or left(p_url, char_length(p_from)) <> p_from then
    return null;
  end if;
  v_new := p_to || substr(p_url, char_length(p_from) + 1);
  select o.bucket, o.path into v_bucket, v_path from public.storage_object_from_url(v_new) o;
  if v_bucket is null then
    return case when p_strict then null else v_new end;
  end if;
  if exists (select 1 from public.image_hashes h
              where h.bucket = v_bucket and h.path = v_path and h.status in ('blocked', 'unreadable')) then
    return null;
  end if;
  return v_new;
end $$;
comment on function private.moved_image_url(text, text, text, boolean) is
  'Migration 87, migration owner only (public.set_project_url): p_url with the prefix p_from replaced by p_to, or null when it does not move: not under p_from, its object blocked or unreadable (image_hashes), or, with p_strict, not a public object URL of this project''s Storage.';

-- Rebuilt from migration 22. Written by migrate.yml for each project after the push (it knows the
-- project ref); also accepts a local stack URL. Only the migration owner can call it.
create or replace function public.set_project_url(p_url text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_url   text := rtrim(btrim(coalesce(p_url, '')), '/');
  -- Migration 87
  v_old   text;
  v_from  text;
  v_to    text;
  v_n     bigint;
  v_moved bigint := 0;
begin
  if v_url !~ '^https://[a-z0-9]{20}\.supabase\.co$' and v_url !~ '^http://(127\.0\.0\.1|localhost):[0-9]{2,5}$' then
    raise exception 'invalid_project_url' using errcode = 'check_violation';
  end if;
  -- Migration 87: the address this database had until now.
  select nullif(m.value, '') into v_old from public.meta m where m.key = 'project_url';
  insert into public.meta (key, value) values ('project_url', v_url)
    on conflict (key) do update set value = excluded.value, updated_at = now();
  -- Migration 87: a copy restored into another project still holds the address of the project it
  -- came from, and every stored image link starts with it. The files are copied to the same
  -- bucket and path (docs/ops/backup-restore.md), so those links move to the new address; before
  -- this they were all cleared as foreign. The six columns are the ones with the image guard's
  -- trigger; the test fails when a seventh appears. Never moved: a link to an object the image
  -- guard has refused. In the three columns that also have a guard of their own (profile photo,
  -- event and series cover) a link moves only when that guard and the column's check accept the
  -- result, so no statement here can be refused; what stays behind there is foreign and is
  -- cleared below, as before. The other three (hub, chapter, coach photo) take any link under
  -- the old address.
  if v_old is not null and v_old <> v_url then
    v_from := v_old || '/storage/v1/object/public/';
    v_to := v_url || '/storage/v1/object/public/';
    with m as (select p.id, private.moved_image_url(p.avatar_url, v_from, v_to, true) as u
                 from public.profiles p where left(p.avatar_url, char_length(v_from)) = v_from)
    update public.profiles p set avatar_url = m.u from m
     where p.id = m.id and m.u is not null and public.is_own_storage_url(m.u, 'avatars', p.id);
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;
    with m as (select e.id, private.moved_image_url(e.cover_url, v_from, v_to, true) as u
                 from public.events e where left(e.cover_url, char_length(v_from)) = v_from)
    update public.events e set cover_url = m.u from m
     where e.id = m.id and m.u is not null and m.u ~ '^https://' and char_length(m.u) <= 500;
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;
    with m as (select s.id, private.moved_image_url(s.cover_url, v_from, v_to, true) as u
                 from public.event_series s where left(s.cover_url, char_length(v_from)) = v_from)
    update public.event_series s set cover_url = m.u from m
     where s.id = m.id and m.u is not null and m.u ~ '^https://' and char_length(m.u) <= 500;
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;
    with m as (select h.id, private.moved_image_url(h.cover_url, v_from, v_to, false) as u
                 from public.hubs h where left(h.cover_url, char_length(v_from)) = v_from)
    update public.hubs h set cover_url = m.u from m where h.id = m.id and m.u is not null;
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;
    with m as (select c.id, private.moved_image_url(c.cover_url, v_from, v_to, false) as u
                 from public.hub_chapters c where left(c.cover_url, char_length(v_from)) = v_from)
    update public.hub_chapters c set cover_url = m.u from m where c.id = m.id and m.u is not null;
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;
    with m as (select c.id, private.moved_image_url(c.url, v_from, v_to, false) as u
                 from public.coach_photos c where left(c.url, char_length(v_from)) = v_from)
    update public.coach_photos c set url = m.u from m where c.id = m.id and m.u is not null;
    get diagnostics v_n = row_count;
    v_moved := v_moved + v_n;
  end if;
  return public.clear_foreign_image_urls() || jsonb_build_object('moved', v_moved);
end $$;

comment on function public.set_project_url(text) is
  'Migration owner only (migrate.yml). Stores this project''s base URL in meta.project_url, the root of the only image URLs accepted. Migration 87: image links under the address stored before (a copy restored into another project) move to the new one; then stored image URLs outside it are cleared. Returns the cleared row counts per table and moved, the number of links moved.';

-- ---------------------------------------------------------------------------
-- 4. Which project is production
-- ---------------------------------------------------------------------------
-- Five functions asked "is this production?" by looking for the production project's name
-- (gtesfiqxqontescqpllo) in this database's address. A copy of production restored into a new
-- project has another name, so it would never have started a job, checked the site or sent the
-- first-night run again, and the only way to change that was a new migration that rebuilt all
-- five. The name is now one row of meta, and one function answers the question.
insert into public.meta (key, value) values ('production_ref', 'gtesfiqxqontescqpllo')
  on conflict (key) do nothing;

create or replace function private.is_production()
returns boolean language sql stable set search_path = '' as $$
  select coalesce(
    (select public.project_url() = 'https://' || m.value || '.supabase.co'
       from public.meta m
      where m.key = 'production_ref' and m.value ~ '^[a-z0-9]{20}$'),
    false);
$$;
comment on function private.is_production() is
  'Migration 87, internal: true when this database''s address (meta.project_url) is the project meta.production_ref names. False when either is missing or malformed. A copy restored into another project is therefore not production until private.become_production says so.';

-- Makes this project production: for the copy that replaces production after a restore
-- (docs/ops/backup-restore.md). The caller names the project, and it must be this one, so the
-- call cannot land on another database by mistake; and the copy must be whole.
create or replace function private.become_production(p_ref text)
returns jsonb language plpgsql set search_path = '' as $$
declare
  v_here  text := substring(public.project_url() from '^https://([a-z0-9]{20})[.]supabase[.]co$');
  v_was   text;
  v_check jsonb;
begin
  if v_here is null then
    raise exception 'this database has no hosted project address (public.set_project_url comes first)';
  end if;
  if p_ref is distinct from v_here then
    raise exception 'this database is the project %, not %', v_here, coalesce(p_ref, 'null');
  end if;
  v_check := private.restore_check();
  if (v_check ->> 'ok') is distinct from 'true' then
    -- (An error's text is no place for the whole list: it is cut, and the count says how much
    -- of it there is.)
    raise exception 'private.restore_check() is not ok here: % (select jsonb_pretty(private.restore_check()) shows the whole list): %',
      case jsonb_array_length(v_check -> 'problems') when 1 then '1 problem'
           else jsonb_array_length(v_check -> 'problems') || ' problems' end,
      left(v_check ->> 'problems', 300);
  end if;
  select m.value into v_was from public.meta m where m.key = 'production_ref';
  insert into public.meta (key, value) values ('production_ref', v_here)
    on conflict (key) do update set value = excluded.value, updated_at = now();
  -- The copy is whole and is production now: from here on the catalogs are the right side again,
  -- and the nightly run rewrites the row.
  update private.restore_extras e set restored_at = null where e.id = 1 and e.restored_at is not null;
  return jsonb_build_object('production', v_here, 'was', v_was, 'changed', v_was is distinct from v_here);
end $$;
comment on function private.become_production(text) is
  'Migration 87, migration owner only, by hand (docs/ops/backup-restore.md): select private.become_production(''<this project''s ref>'') writes this project''s name into meta.production_ref, after which private.is_production() is true here: the database starts the jobs, checks the site and may ask for the first-night run. Refused when p_ref is not the project in meta.project_url, when there is no hosted address, or when private.restore_check() is not ok. It also clears restored_at in private.restore_extras, so the nightly private.restore_extras_refresh() rewrites the row from this database again. Returns {production, was, changed}. The project that was production before must be paused or deleted: it still calls itself production.';

-- The five functions, each from its latest body (migration 86) with that one line changed.
create or replace function private.ops_github_dispatch(p_job text, p_workflow text, p_inputs jsonb default '{}'::jsonb)
returns bigint language plpgsql security definer set search_path = '' as $$
declare
  v_token text;
  v_saved timestamptz;
  v_repo  text;
  v_id    bigint;
begin
  -- Production only: on staging a run of main would act on production.
  if not private.is_production() then  -- Migration 87: was a comparison with the production project's name
    return null;
  end if;
  if p_job is null or p_job !~ '^[a-z][a-z0-9_]{0,39}$'
     or p_workflow is null or p_workflow !~ '^[a-z0-9][a-z0-9-]{0,60}\.yml$'
     or jsonb_typeof(coalesce(p_inputs, '{}'::jsonb)) <> 'object' then
    raise exception 'ops_github_dispatch: bad job, workflow or inputs' using errcode = '22023';
  end if;
  if to_regclass('vault.decrypted_secrets') is null
     or to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null then
    return null;
  end if;
  select ds.decrypted_secret, ds.updated_at into v_token, v_saved
    from vault.decrypted_secrets ds where ds.name = 'github_actions_token' limit 1;
  -- Spaces, line ends and invisible characters around a pasted token are dropped; anything
  -- inside it that is not a plain printable character means there is no usable token
  -- (ops_token_clean; the health page then says bad_token).
  v_token := private.ops_token_clean(v_token);
  if v_token is null then
    return null;
  end if;
  if private.ops_github_refused(v_saved) then
    return null;
  end if;
  -- Nothing is queued while pg_net answers nothing: it would only go out late, all at once.
  if private.ops_sender_stuck() then
    return null;
  end if;
  v_repo := coalesce((select m.value from public.meta m where m.key = 'github_repo'), 'SaiPutumbaka/activity-planet');
  if v_repo !~ '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' then
    return null;
  end if;
  v_id := net.http_post(
    url := 'https://api.github.com/repos/' || v_repo || '/actions/workflows/' || p_workflow || '/dispatches',
    body := jsonb_build_object('ref', 'main', 'inputs', coalesce(p_inputs, '{}'::jsonb)),
    headers := jsonb_build_object(
      'Accept', 'application/vnd.github+json',
      'Authorization', 'Bearer ' || v_token,
      'X-GitHub-Api-Version', '2022-11-28',
      'User-Agent', 'activity-planet-database',
      'Content-Type', 'application/json'),
    timeout_milliseconds := 10000);
  insert into private.ops_requests (kind, target, request_id) values ('job_start', p_job, v_id);
  return v_id;
end $$;

create or replace function private.ops_job_start(p_job text)
returns bigint language plpgsql security definer set search_path = '' as $$
declare
  v_plan    jsonb;
  v_good    timestamptz;
  v_since   integer;
  v_latest  timestamptz;
begin
  -- pg_cron and the SQL editor only. Never a member.
  if (select auth.uid()) is not null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  v_plan := private.ops_job_plan(p_job);
  if v_plan is null then
    raise exception 'ops_job_start: unknown job' using errcode = '22023';
  end if;
  if not private.is_production() then  -- Migration 87: was a comparison with the production project's name
    return null;
  end if;
  if coalesce((select m.value from public.meta m where m.key = 'ops_job_starts'), 'on') = 'off'
     or coalesce((select m.value from public.meta m where m.key = 'ops_job_start_' || p_job), 'on') = 'off' then
    return null;
  end if;
  perform private.ops_requests_settle();
  if not coalesce((v_plan ->> 'due')::boolean, false) then
    return null;
  end if;
  -- One start per job in 5 minutes; a job GitHub did not accept (no such workflow, bad inputs)
  -- waits 24 hours.
  if private.ops_job_held(p_job) then
    return null;
  end if;
  -- Starts that change nothing are spaced out: when the job's 3 latest accepted starts all came
  -- after its last good recorded run, the next waits 6 hours. A daily job is never held back by
  -- this; a broken half-hourly one is not started 48 times a day.
  select max(j.finished_at) into v_good
    from public.collector_job_runs j
   where j.job = (v_plan ->> 'runs_as') and j.outcome in ('ok', 'partial');
  select count(*)::integer, max(t.requested_at) into v_since, v_latest
    from private.ops_requests t
   where t.kind = 'job_start' and t.target = p_job and t.outcome = 'ok'
     and t.requested_at > coalesce(v_good, '-infinity'::timestamptz);
  if v_since >= 3 and v_latest > now() - interval '6 hours' then
    return null;
  end if;
  return private.ops_github_dispatch(p_job, v_plan ->> 'workflow', v_plan -> 'inputs');
end $$;

create or replace function public.collector_first_night_dispatch()
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_last  timestamptz;
  v_id    bigint;   -- Migration 86
begin
  -- Production only: on staging a run of main would collect production's regions.
  if not private.is_production() then  -- Migration 87: was a comparison with the production project's name
    return null;
  end if;
  -- Migration 86: the same switches as the timed starts, and the same wait after GitHub did
  -- not accept a start (404 or 422), judged on the answers that are in by now.
  if coalesce((select m.value from public.meta m where m.key = 'ops_job_starts'), 'on') = 'off'
     or coalesce((select m.value from public.meta m where m.key = 'ops_job_start_first_night'), 'on') = 'off' then
    return null;
  end if;
  perform private.ops_requests_settle();
  if private.ops_job_held('first_night') then
    return null;
  end if;
  -- At most one dispatch every 5 minutes: one run collects every new region.
  select nullif(m.value, '')::timestamptz into v_last from public.meta m where m.key = 'first_night_dispatched_at';
  if v_last is not null and v_last > now() - interval '5 minutes' then
    return null;
  end if;
  v_id := private.ops_github_dispatch('first_night', 'collector-ingest.yml',
                                      jsonb_build_object('region', 'new', 'region_limit', '5'));
  if v_id is not null then
    insert into public.meta (key, value) values ('first_night_dispatched_at', now()::text)
      on conflict (key) do update set value = excluded.value, updated_at = now();
  end if;
  return v_id;
end $$;

create or replace function private.ops_uptime_check()
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_round   timestamptz;
  v_t       record;
  v_o1      text;
  v_o2      text;
  v_has1    boolean;
  v_has2    boolean;
  v_failed  integer := 0;
  v_waiting integer := 0;
  v_asked   integer := 0;
  v_id      bigint;
begin
  if (select auth.uid()) is not null then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Production only: one database watching the site is enough.
  if not private.is_production() then  -- Migration 87: was a comparison with the production project's name
    return 'not_production';
  end if;
  if coalesce((select m.value from public.meta m where m.key = 'ops_uptime_check'), 'on') = 'off' then
    return 'off';
  end if;
  if to_regprocedure('net.http_get(text,jsonb,jsonb,integer)') is null then
    return 'no_pg_net';
  end if;
  perform private.ops_requests_settle();
  -- A round lasts 10 minutes at most; the schedule gives it four calls a minute apart.
  select max(t.round_at) into v_round
    from private.ops_requests t
   where t.kind = 'uptime' and t.round_at > now() - interval '10 minutes';
  if v_round is null then
    v_round := now();
    for v_t in select g.target, g.url from private.ops_uptime_targets() g loop
      v_id := net.http_get(url := v_t.url,
                           headers := jsonb_build_object('User-Agent', 'activity-planet-uptime/1'),
                           timeout_milliseconds := 20000);
      insert into private.ops_requests (kind, target, request_id, attempt, round_at)
      values ('uptime', v_t.target, v_id, 1, v_round);
    end loop;
    return 'asked';
  end if;
  for v_t in select g.target, g.url from private.ops_uptime_targets() g loop
    select true, t.outcome into v_has1, v_o1 from private.ops_requests t
     where t.kind = 'uptime' and t.round_at = v_round and t.target = v_t.target and t.attempt = 1
     order by t.id limit 1;
    select true, t.outcome into v_has2, v_o2 from private.ops_requests t
     where t.kind = 'uptime' and t.round_at = v_round and t.target = v_t.target and t.attempt = 2
     order by t.id limit 1;
    if v_has1 is not true then
      null;                               -- not asked in this round: nothing to say about it
    elsif v_o1 is null then
      v_waiting := v_waiting + 1;         -- the first answer is not in yet
    elsif v_o1 <> 'failed' then
      null;                               -- answered 200 (or lost, which is not the site's doing)
    elsif v_has2 is not true then
      -- Failed once: ask again, so that one slow start is not an outage.
      v_id := net.http_get(url := v_t.url,
                           headers := jsonb_build_object('User-Agent', 'activity-planet-uptime/1'),
                           timeout_milliseconds := 20000);
      insert into private.ops_requests (kind, target, request_id, attempt, round_at)
      values ('uptime', v_t.target, v_id, 2, v_round);
      v_asked := v_asked + 1;
    elsif v_o2 is null then
      v_waiting := v_waiting + 1;
    elsif v_o2 = 'failed' then
      v_failed := v_failed + 1;
    end if;
  end loop;
  if v_asked > 0 then
    return 'asked_again';
  end if;
  if v_waiting > 0 then
    return 'waiting';
  end if;
  if v_failed > 0 then
    -- One notice per six hours however often this is reached (ops_uptime_alert's own key).
    perform public.ops_uptime_alert(v_failed);
    return 'down';
  end if;
  return 'ok';
end $$;

create or replace function private.ops_starts_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_prod  boolean := private.is_production();  -- Migration 87: was a comparison with the production project's name
  v_has   boolean := false;
  v_good  boolean := false;
  v_saved timestamptz;
  v_round timestamptz;
  v_ok      integer := 0;
  v_failed  integer := 0;
  v_waiting integer := 0;
  v_lost    integer := 0;
begin
  -- Whether a token is saved, when, and whether it can be used (ops_token_clean, the check the
  -- sender makes). The value is read for that check only and is never returned.
  if to_regclass('vault.decrypted_secrets') is not null then
    begin
      select true, ds.updated_at, private.ops_token_clean(ds.decrypted_secret) is not null
        into v_has, v_saved, v_good
        from vault.decrypted_secrets ds where ds.name = 'github_actions_token' limit 1;
    exception when others then
      -- A secret that cannot be read (a copy of the database under another key, for one) is a
      -- token that cannot be used. The rest of the health page must still load, and the error
      -- text goes nowhere.
      v_has := true; v_good := false; v_saved := null;
    end;
  end if;
  -- The latest uptime round: each target by its latest answer.
  select max(t.round_at) into v_round from private.ops_requests t where t.kind = 'uptime';
  select (count(*) filter (where x.outcome = 'ok'))::integer, (count(*) filter (where x.outcome = 'failed'))::integer,
         (count(*) filter (where x.outcome is null))::integer, (count(*) filter (where x.outcome = 'lost'))::integer
    into v_ok, v_failed, v_waiting, v_lost
    from (select distinct on (t.target) t.outcome
            from private.ops_requests t
           where t.kind = 'uptime' and t.round_at = v_round
           order by t.target, t.attempt desc, t.id desc) x;
  return jsonb_build_object(
    'state', case when not v_prod then 'not_production'
                  when coalesce((select m.value from public.meta m where m.key = 'ops_job_starts'), 'on') = 'off' then 'off'
                  when v_has is not true then 'no_token'
                  when v_good is not true then 'bad_token'
                  when private.ops_github_refused(v_saved) then 'refused'
                  when private.ops_sender_stuck() then 'stuck'
                  else 'on' end,
    'last', (select jsonb_build_object('job', t.target, 'at', t.requested_at, 'outcome', t.outcome, 'status', t.status_code)
               from private.ops_requests t
              where t.kind = 'job_start'
              order by t.requested_at desc, t.id desc limit 1),
    'uptime', jsonb_build_object(
      'state', case when not v_prod then 'not_production'
                    when coalesce((select m.value from public.meta m where m.key = 'ops_uptime_check'), 'on') = 'off' then 'off'
                    else 'on' end,
      'at', v_round, 'ok', v_ok, 'failed', v_failed, 'waiting', v_waiting, 'lost', v_lost,
      -- Said here whatever the starter's state (which says no_token first): while no tracked
      -- call gets an answer the uptime check sees nothing, and its latest round only "waits".
      'stuck', v_prod and private.ops_sender_stuck()));
end $$;

-- ---------------------------------------------------------------------------
-- 5. Schedule, first write, privileges and version stamp
-- ---------------------------------------------------------------------------
-- Nightly, before the backup's nominal 03:41 UTC; backup.yml asks again right before it dumps.
do $$
begin
  if to_regclass('cron.job') is null then
    raise notice 'pg_cron is not installed; restore-extras-refresh not scheduled';
  else
    if exists (select 1 from cron.job where jobname = 'restore-extras-refresh') then
      perform cron.unschedule('restore-extras-refresh');
    end if;
    perform cron.schedule('restore-extras-refresh', '33 3 * * *', 'select private.restore_extras_refresh()');
  end if;
end $$;

revoke all on function private.restore_extras_scan() from public, anon, authenticated, service_role;
revoke all on function private.restore_acl(aclitem[], oid) from public, anon, authenticated, service_role;
revoke all on function private.restore_acl_now(text, text, text) from public, anon, authenticated, service_role;
revoke all on function private.restore_acl_scan() from public, anon, authenticated, service_role;
revoke all on function private.restore_acl_statements(text, text, text, jsonb, jsonb) from public, anon, authenticated, service_role;
revoke all on function private.restore_counts() from public, anon, authenticated, service_role;
revoke all on function private.restore_generated_secrets() from public, anon, authenticated, service_role;
revoke all on function private.restore_is_unrepaired() from public, anon, authenticated, service_role;
revoke all on function private.restore_extras_refresh(boolean) from public, anon, authenticated, service_role;
revoke all on function private.restore_repair() from public, anon, authenticated, service_role;
revoke all on function private.restore_check() from public, anon, authenticated, service_role;
revoke all on function private.moved_image_url(text, text, text, boolean) from public, anon, authenticated, service_role;
revoke all on function public.set_project_url(text) from public, anon, authenticated, service_role;
revoke all on function private.is_production() from public, anon, authenticated, service_role;
revoke all on function private.become_production(text) from public, anon, authenticated, service_role;
revoke all on function private.ops_github_dispatch(text, text, jsonb) from public, anon, authenticated, service_role;
revoke all on function private.ops_job_start(text) from public, anon, authenticated, service_role;
revoke all on function public.collector_first_night_dispatch() from public, anon, authenticated, service_role;
revoke all on function private.ops_uptime_check() from public, anon, authenticated, service_role;
revoke all on function private.ops_starts_status() from public, anon, authenticated, service_role;

-- The first row. After the schedule above, so the count of jobs it saves has this one.
select private.restore_extras_refresh();

insert into public.meta (key, value) values ('schema_version', '2.83')
  on conflict (key) do update set value = excluded.value, updated_at = now()
  where string_to_array(public.meta.value, '.')::int[] < array[2, 83];
