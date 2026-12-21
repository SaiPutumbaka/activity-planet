-- ============================================================================
-- Staging check for migration 20270116000100_organizer_signups.sql
-- (migration 83), organizer sign-ups from the site's /organizers page. One
-- transaction: throwaway accounts and sign-ups on invented addresses
-- (aptest-<tag>@example.com); asserts in DO blocks that raise on failure, then
-- rolls everything back. Prints pass/fail lines only, never names or emails.
--
--   1 Static: version, RLS, table and function grants, the cron job.
--   2 submit_organizer_signup (service role, the site's route): validation,
--     the repeat answer, 3 a day per email, 5 a day per client hash; anon and
--     members cannot call it.
--   3 Moderators: members forbidden and cannot read the table; the moderator
--     sees the sign-up, moves it through contacted and onboarded with a note,
--     and it moves to the closed list.
--   4 Retention: contacts cleared a year after closing (clock faked with
--     handled_at) and two years after sign-up; client hashes after two days;
--     a cleared row leaves both lists.
-- ============================================================================
begin;

create temp table os_lines (n serial, line text);
grant insert, select on os_lines to anon, authenticated, service_role;
grant usage on sequence os_lines_n_seq to anon, authenticated, service_role;

create function pg_temp.as_user(p_uid uuid) returns void language sql as $$
  select set_config('request.jwt.claims',
    case when p_uid is null then json_build_object('role', 'anon')::text
         else json_build_object('sub', p_uid, 'role', 'authenticated')::text end, true);
$$;

-- ---------------------------------------------------------------------------
-- 1. Static
-- ---------------------------------------------------------------------------
do $$
begin
  if (select string_to_array(value, '.')::int[] from public.meta where key = 'schema_version') < array[2, 79] then
    raise exception 'FAIL 1 schema_version is older than 2.79';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'public.organizer_signups'::regclass) then
    raise exception 'FAIL 1 RLS is off on organizer_signups';
  end if;
  if has_table_privilege('anon', 'public.organizer_signups', 'select')
     or has_table_privilege('authenticated', 'public.organizer_signups', 'select')
     or has_table_privilege('authenticated', 'public.organizer_signups', 'insert') then
    raise exception 'FAIL 1 organizer_signups is readable or writable by the public roles';
  end if;
  if has_function_privilege('anon', 'public.submit_organizer_signup(text, text, text, text, text, text, text, text, text)', 'execute')
     or has_function_privilege('authenticated', 'public.submit_organizer_signup(text, text, text, text, text, text, text, text, text)', 'execute') then
    raise exception 'FAIL 1 submit_organizer_signup is callable with the public key';
  end if;
  if not has_function_privilege('service_role', 'public.submit_organizer_signup(text, text, text, text, text, text, text, text, text)', 'execute') then
    raise exception 'FAIL 1 the service role cannot call submit_organizer_signup';
  end if;
  if has_function_privilege('anon', 'public.mod_organizer_signups(boolean, integer)', 'execute')
     or has_function_privilege('anon', 'public.mod_organizer_signup_update(uuid, text, text)', 'execute')
     or has_function_privilege('authenticated', 'public.purge_organizer_signup_contacts()', 'execute') then
    raise exception 'FAIL 1 a moderator or purge function is open to the wrong role';
  end if;
  if exists (select 1 from pg_extension where extname = 'pg_cron')
     and not exists (select 1 from cron.job where jobname = 'organizer-signups-purge') then
    raise exception 'FAIL 1 the purge job is not scheduled';
  end if;
  insert into os_lines (line) values ('1 static: ok');
end $$;

-- ---------------------------------------------------------------------------
-- Setup: a moderator and a member.
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  um uuid := gen_random_uuid();   -- moderator
  u1 uuid := gen_random_uuid();   -- member
begin
  insert into auth.users (id, instance_id, aud, role, email, created_at, updated_at)
  select u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'os-' || substr(u::text, 1, 8) || '-' || v_tag || '@example.com', now(), now()
    from unnest(array[um, u1]) as u;
  update public.profile_private set birth_date = date '1990-05-05' where user_id in (um, u1);
  update public.profiles set onboarding_completed_at = now(), guidelines_accepted_at = now(), first_name = 'Tester'
   where id in (um, u1);
  insert into public.user_roles (user_id, role) values (um, 'moderator');
  perform set_config('t.tag', v_tag, true);
  perform set_config('t.um', um::text, true);
  perform set_config('t.u1', u1::text, true);
end $$;

-- ---------------------------------------------------------------------------
-- 2. submit_organizer_signup
-- ---------------------------------------------------------------------------
set local role service_role;
do $$
declare
  v_tag   text := current_setting('t.tag');
  v_email text := 'aptest-' || v_tag || '@example.com';
  v_hash  text := encode(extensions.digest('client-' || v_tag, 'sha256'), 'hex');
  v       jsonb;
  v2      jsonb;
  v_err   text;
  i       integer;
begin
  -- validation, one code per field
  foreach v_err in array array['name_required', 'invalid_email', 'group_required', 'activity_required',
                               'city_required', 'too_long', 'invalid_url', 'bad_request'] loop
    begin
      perform public.submit_organizer_signup(
        case when v_err = 'name_required' then 'S' else 'Sam Tester' end,
        case when v_err = 'invalid_email' then 'not-an-email' else v_email end,
        case when v_err = 'group_required' then ' ' else 'Test Run Club ' || v_tag end,
        case when v_err = 'activity_required' then '' else 'Social 5K' end,
        case when v_err = 'city_required' then 'A' else 'Atlanta' end,
        case when v_err = 'too_long' then repeat('x', 201) else 'Tuesdays' end,
        case when v_err = 'invalid_url' then 'http://example.com' else null end,
        null,
        case when v_err = 'bad_request' then 'not-a-hash' else null end);
      raise exception 'FAIL 2 % was accepted', v_err;
    exception when others then
      if sqlerrm <> v_err then raise exception 'FAIL 2 expected %, got %', v_err, sqlerrm; end if;
    end;
  end loop;

  v := public.submit_organizer_signup(' Sam Tester ', upper(v_email), 'Test Run Club ' || v_tag, 'Social 5K',
                                      'Atlanta', 'Tuesdays 7 PM', 'https://example.com/club', 'Hi', v_hash);
  if v ->> 'reference' !~ '^OS-[0-9A-F]{8}$' or (v ->> 'repeat')::boolean then
    raise exception 'FAIL 2 first sign-up answered %', v;
  end if;
  if not exists (select 1 from public.organizer_signups
                  where reference = v ->> 'reference' and contact_email = v_email and contact_name = 'Sam Tester'
                    and status = 'new' and client_hash = v_hash) then
    raise exception 'FAIL 2 the row was not stored as sent';
  end if;
  perform set_config('t.ref', v ->> 'reference', true);

  -- same email and group again: the same reference, details refreshed, no new row
  v2 := public.submit_organizer_signup('Sam Tester', v_email, 'test run club ' || v_tag, 'Social 5K and coffee',
                                       'Atlanta', 'Tuesdays', null, '', v_hash);
  if v2 ->> 'reference' <> v ->> 'reference' or not (v2 ->> 'repeat')::boolean then
    raise exception 'FAIL 2 the repeat made a new sign-up';
  end if;
  if (select activity from public.organizer_signups where reference = v ->> 'reference') <> 'Social 5K and coffee'
     or (select message from public.organizer_signups where reference = v ->> 'reference') <> 'Hi' then
    raise exception 'FAIL 2 the repeat did not refresh the details or lost the message';
  end if;

  -- 3 a day per email
  for i in 2..3 loop
    perform public.submit_organizer_signup('Sam Tester', v_email, 'Group ' || i || ' ' || v_tag, 'Games', 'Atlanta');
  end loop;
  begin
    perform public.submit_organizer_signup('Sam Tester', v_email, 'Group 4 ' || v_tag, 'Games', 'Atlanta');
    raise exception 'FAIL 2 a fourth sign-up from one email was accepted';
  exception when others then
    if sqlerrm <> 'rate_limited' then raise exception 'FAIL 2 email cap: %', sqlerrm; end if;
  end;

  -- 5 a day per client hash (the first sign-up counts)
  for i in 1..4 loop
    perform public.submit_organizer_signup('Other Tester', 'aptest-' || v_tag || '-' || i || '@example.com',
                                           'Client group ' || i || ' ' || v_tag, 'Chess', 'Tempe', null, null, null, v_hash);
  end loop;
  begin
    perform public.submit_organizer_signup('Other Tester', 'aptest-' || v_tag || '-9@example.com',
                                           'Client group 9 ' || v_tag, 'Chess', 'Tempe', null, null, null, v_hash);
    raise exception 'FAIL 2 a sixth sign-up from one client was accepted';
  exception when others then
    if sqlerrm <> 'rate_limited' then raise exception 'FAIL 2 client cap: %', sqlerrm; end if;
  end;
  insert into os_lines (line) values ('2 submit: ok');
end $$;
reset role;

do $$
begin
  perform pg_temp.as_user(null);
  execute 'set local role anon';
  begin
    perform public.submit_organizer_signup('Anon Tester', 'anon@example.com', 'Anon group', 'Runs', 'Atlanta');
    raise exception 'FAIL 2 anon can submit directly';
  exception when insufficient_privilege then null;
  end;
  execute 'reset role';
  perform pg_temp.as_user(current_setting('t.u1')::uuid);
  execute 'set local role authenticated';
  begin
    perform public.submit_organizer_signup('Member Tester', 'member@example.com', 'Member group', 'Runs', 'Atlanta');
    raise exception 'FAIL 2 a member can submit directly';
  exception when insufficient_privilege then null;
  end;
  execute 'reset role';
end $$;

-- ---------------------------------------------------------------------------
-- 3. Moderators
-- ---------------------------------------------------------------------------
do $$
declare
  v_id uuid := (select id from public.organizer_signups where reference = current_setting('t.ref'));
  v    jsonb;
begin
  perform pg_temp.as_user(current_setting('t.u1')::uuid);
  execute 'set local role authenticated';
  begin
    perform public.mod_organizer_signups(true, 50);
    raise exception 'FAIL 3 a member read the list';
  exception when others then
    if sqlerrm <> 'forbidden' then raise exception 'FAIL 3 member list: %', sqlerrm; end if;
  end;
  begin
    perform public.mod_organizer_signup_update(v_id, 'contacted', null);
    raise exception 'FAIL 3 a member changed a sign-up';
  exception when others then
    if sqlerrm <> 'forbidden' then raise exception 'FAIL 3 member update: %', sqlerrm; end if;
  end;
  begin
    perform 1 from public.organizer_signups;
    raise exception 'FAIL 3 a member read the table';
  exception when insufficient_privilege then null;
  end;
  execute 'reset role';

  perform pg_temp.as_user(current_setting('t.um')::uuid);
  execute 'set local role authenticated';
  v := public.mod_organizer_signups(true, 500);
  if not exists (select 1 from jsonb_array_elements(v) x
                  where x.value ->> 'id' = v_id::text and x.value ->> 'group_name' like 'Test Run Club %'
                    and x.value ->> 'email' like 'aptest-%' and x.value ->> 'status' = 'new') then
    raise exception 'FAIL 3 the moderator does not see the sign-up';
  end if;
  begin
    perform public.mod_organizer_signup_update(v_id, 'archived', null);
    raise exception 'FAIL 3 an unknown status was accepted';
  exception when others then
    if sqlerrm <> 'invalid_status' then raise exception 'FAIL 3 status: %', sqlerrm; end if;
  end;
  perform public.mod_organizer_signup_update(v_id, 'contacted', 'Emailed');
  perform public.mod_organizer_signup_update(v_id, 'onboarded', null);
  execute 'reset role';
  if (select status || '|' || note from public.organizer_signups where id = v_id) <> 'onboarded|Emailed'
     or (select handled_at from public.organizer_signups where id = v_id) is null then
    raise exception 'FAIL 3 status or note not kept';
  end if;
  execute 'set local role authenticated';
  if exists (select 1 from jsonb_array_elements(public.mod_organizer_signups(true, 500)) x where x.value ->> 'id' = v_id::text)
     or not exists (select 1 from jsonb_array_elements(public.mod_organizer_signups(false, 500)) x where x.value ->> 'id' = v_id::text) then
    raise exception 'FAIL 3 an onboarded sign-up is not on the closed list only';
  end if;
  execute 'reset role';
  insert into os_lines (line) values ('3 moderators: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 4. Retention
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag text := current_setting('t.tag');
  v_id  uuid := (select id from public.organizer_signups where reference = current_setting('t.ref'));
  v_old uuid;
begin
  -- closed 366 days ago: cleared; an open one from 731 days ago: cleared; a recent open one: kept
  update public.organizer_signups set handled_at = now() - interval '366 days' where id = v_id;
  select id into v_old from public.organizer_signups
   where group_name = 'Group 2 ' || v_tag;
  update public.organizer_signups set created_at = now() - interval '731 days' where id = v_old;
  update public.organizer_signups set created_at = now() - interval '3 days'
   where group_name = 'Client group 1 ' || v_tag;
  perform public.purge_organizer_signup_contacts();
  if exists (select 1 from public.organizer_signups
              where id in (v_id, v_old) and (contact_cleared_at is null or contact_email <> '' or group_name <> '')) then
    raise exception 'FAIL 4 contacts were not cleared';
  end if;
  if (select city from public.organizer_signups where id = v_id) <> 'Atlanta' then
    raise exception 'FAIL 4 the city should stay';
  end if;
  if exists (select 1 from public.organizer_signups
              where group_name = 'Group 3 ' || v_tag and contact_cleared_at is not null) then
    raise exception 'FAIL 4 a recent open sign-up was cleared';
  end if;
  if exists (select 1 from public.organizer_signups
              where group_name = 'Client group 1 ' || v_tag and client_hash is not null) then
    raise exception 'FAIL 4 a client hash older than two days was kept';
  end if;
  perform pg_temp.as_user(current_setting('t.um')::uuid);
  execute 'set local role authenticated';
  if exists (select 1 from jsonb_array_elements(public.mod_organizer_signups(false, 500)) x where x.value ->> 'id' = v_id::text) then
    raise exception 'FAIL 4 a cleared sign-up is still listed';
  end if;
  begin
    perform public.mod_organizer_signup_update(v_id, 'new', null);
    raise exception 'FAIL 4 a cleared sign-up could be reopened';
  exception when others then
    if sqlerrm <> 'not_found' then raise exception 'FAIL 4 reopen: %', sqlerrm; end if;
  end;
  execute 'reset role';
  insert into os_lines (line) values ('4 retention: ok');
end $$;

select line as organizer_signups from (
  select 0 as n, 'organizer_signups: all assertions passed' as line
  union all
  select n, line from os_lines) x
order by n;

rollback;
