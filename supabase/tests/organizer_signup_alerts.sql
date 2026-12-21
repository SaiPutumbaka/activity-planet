-- ============================================================================
-- Staging check for migration 20270117000100_organizer_signup_alerts.sql
-- (migration 84), the founder's alert for each new organizer sign-up. One
-- transaction: a throwaway moderator and member, sign-ups on invented
-- addresses (aptest-<tag>-<n>@example.com); asserts in DO blocks that raise on
-- failure, then rolls everything back. Prints pass/fail lines only, never
-- names or emails.
--
--   1 Static: version, the enum value, the trigger, privileges.
--   2 Alert: a sign-up queues one organizer_signup_new notice for the
--     moderator (email and push pending, no contact details in the payload)
--     and none for the member; sending the same sign-up again queues nothing.
--   3 Roll-up: past 10 sign-ups in a UTC day, the rest of the hour shares one
--     notice marked more.
--   4 Claim: claim_pending_notifications hands the notice out for email as a
--     staff alert (outside the plan cap, inside the account budget).
-- ============================================================================
begin;

create temp table osa_lines (n serial, line text);
grant insert, select on osa_lines to anon, authenticated, service_role;
grant usage on sequence osa_lines_n_seq to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 1. Static
-- ---------------------------------------------------------------------------
do $$
begin
  if (select string_to_array(value, '.')::int[] from public.meta where key = 'schema_version') < array[2, 80] then
    raise exception 'FAIL 1 schema_version is older than 2.80';
  end if;
  if not exists (select 1 from pg_enum e join pg_type t on t.oid = e.enumtypid
                  where t.typname = 'notification_kind' and e.enumlabel = 'organizer_signup_new') then
    raise exception 'FAIL 1 notification_kind has no organizer_signup_new';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'organizer_signups_alert_moderators'
                    and tgrelid = 'public.organizer_signups'::regclass and not tgisinternal) then
    raise exception 'FAIL 1 the alert trigger is missing';
  end if;
  if has_function_privilege('anon', 'private.organizer_signups_alert_moderators()', 'execute')
     or has_function_privilege('authenticated', 'private.organizer_signups_alert_moderators()', 'execute') then
    raise exception 'FAIL 1 the alert function is open to the public roles';
  end if;
  if has_function_privilege('authenticated', 'public.claim_pending_notifications(integer)', 'execute')
     or not has_function_privilege('service_role', 'public.claim_pending_notifications(integer)', 'execute') then
    raise exception 'FAIL 1 claim_pending_notifications has the wrong grants';
  end if;
  insert into osa_lines (line) values ('1 static: ok');
end $$;

-- ---------------------------------------------------------------------------
-- Setup: a moderator (confirmed email) and a member.
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  um uuid := gen_random_uuid();   -- moderator
  u1 uuid := gen_random_uuid();   -- member
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  select u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
         'osa-' || substr(u::text, 1, 8) || '-' || v_tag || '@example.com', now(), now(), now()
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
-- 2. Alert
-- ---------------------------------------------------------------------------
-- Run as the migration owner; section 1 checked who may call what.
do $$
declare
  v_tag text := current_setting('t.tag');
  um    uuid := current_setting('t.um')::uuid;
  u1    uuid := current_setting('t.u1')::uuid;
  v     jsonb;
  v_id  uuid;
  n     public.notifications%rowtype;
  v_cnt integer;
begin
  -- Start the day empty so the first-10 rule applies to these sign-ups.
  delete from public.organizer_signups
   where created_at >= date_trunc('day', now() at time zone 'UTC') at time zone 'UTC';

  v := public.submit_organizer_signup('Sam Tester', 'aptest-' || v_tag || '-0@example.com',
                                      'Alert Run Club ' || v_tag, 'Social 5K', 'Tempe', 'Tuesdays 7 PM',
                                      'https://example.com/club', 'Hi', null);
  select id into v_id from public.organizer_signups where reference = v ->> 'reference';
  if v_id is null then raise exception 'FAIL 2 the sign-up was not saved'; end if;

  select * into n from public.notifications
   where user_id = um and kind = 'organizer_signup_new'
     and dedupe_key = 'organizer_signup_new:' || v_id::text || ':' || um::text;
  if n.id is null then raise exception 'FAIL 2 no notice for the moderator'; end if;
  if n.email_status <> 'pending' or n.push_status <> 'pending' then
    raise exception 'FAIL 2 notice channels are % and %', n.email_status, n.push_status;
  end if;
  if n.payload ->> 'reference' <> v ->> 'reference' or n.payload ->> 'group' <> 'Alert Run Club ' || v_tag
     or n.payload ->> 'activity' <> 'Social 5K' or n.payload ->> 'city' <> 'Tempe'
     or (n.payload ->> 'more')::boolean then
    raise exception 'FAIL 2 notice payload is wrong';
  end if;
  if n.payload::text ilike '%@example.com%' or n.payload::text ilike '%Sam Tester%' then
    raise exception 'FAIL 2 the notice carries contact details';
  end if;
  if exists (select 1 from public.notifications where user_id = u1 and kind = 'organizer_signup_new') then
    raise exception 'FAIL 2 a member got an organizer notice';
  end if;

  -- The same person and group again: the earlier row is updated, no new notice.
  v := public.submit_organizer_signup('Sam Tester', 'aptest-' || v_tag || '-0@example.com',
                                      'Alert Run Club ' || v_tag, 'Social 5K', 'Tempe', null, null, null, null);
  if not (v ->> 'repeat')::boolean then raise exception 'FAIL 2 the repeat was not recognised: %', v; end if;
  select count(*) into v_cnt from public.notifications where user_id = um and kind = 'organizer_signup_new';
  if v_cnt <> 1 then raise exception 'FAIL 2 the repeat queued % notices', v_cnt; end if;

  -- A member's direct call to enqueue the kind is refused (moderators only).
  if public.enqueue_notification(u1, 'organizer_signup_new', 'osa-member-' || v_tag) is not null then
    raise exception 'FAIL 2 organizer_signup_new reached a member';
  end if;
  perform set_config('t.first', n.id::text, true);
  insert into osa_lines (line) values ('2 alert: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 3. Roll-up past 10 a day
-- ---------------------------------------------------------------------------
do $$
declare
  v_tag  text := current_setting('t.tag');
  um     uuid := current_setting('t.um')::uuid;
  i      integer;
  v_each integer;
  v_roll integer;
begin
  for i in 1 .. 12 loop
    perform public.submit_organizer_signup('Sam Tester', 'aptest-' || v_tag || '-' || i || '@example.com',
                                           'Group ' || i || ' ' || v_tag, 'Board games', 'Rostock',
                                           null, null, null, null);
  end loop;
  -- 13 sign-ups today: 10 notices of their own, then one shared by the other 3.
  select count(*) filter (where dedupe_key ~ ('^organizer_signup_new:[0-9a-f-]{36}:' || um::text || '$')),
         count(*) filter (where dedupe_key ~ ('^organizer_signup_new:[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:' || um::text || '$')
                            and (payload ->> 'more')::boolean)
    into v_each, v_roll
    from public.notifications where user_id = um and kind = 'organizer_signup_new';
  if v_each <> 10 or v_roll <> 1 then
    raise exception 'FAIL 3 expected 10 single notices and 1 roll-up, got % and %', v_each, v_roll;
  end if;
  insert into osa_lines (line) values ('3 roll-up: ok');
end $$;

-- ---------------------------------------------------------------------------
-- 4. Claim
-- ---------------------------------------------------------------------------
do $$
declare
  v_first uuid := current_setting('t.first')::uuid;
  v_out   jsonb;
  v_row   jsonb;
begin
  -- Only this test's first notice is waiting, with today's account budget untouched.
  update public.notifications set claimed_at = now()
   where id <> v_first and (email_status = 'pending' or push_status = 'pending');
  delete from public.email_send_days where day = (now() at time zone 'UTC')::date;
  -- The plan cap is used up, so only a staff alert can still go out.
  insert into public.notification_email_days (day, reserved) values ((now() at time zone 'UTC')::date, 100000)
    on conflict (day) do update set reserved = 100000;

  v_out := public.claim_pending_notifications(10);
  select r into v_row from jsonb_array_elements(v_out) r where r ->> 'id' = v_first::text;
  if v_row is null then raise exception 'FAIL 4 the notice was not claimed'; end if;
  if v_row ->> 'kind' <> 'organizer_signup_new' or v_row -> 'email' ->> 'to' is null then
    raise exception 'FAIL 4 the notice was not handed out for email (the plan cap must not apply)';
  end if;
  if not exists (select 1 from public.email_send_days
                  where day = (now() at time zone 'UTC')::date and source = 'staff' and sent >= 1) then
    raise exception 'FAIL 4 the email was not counted as a staff alert';
  end if;
  insert into osa_lines (line) values ('4 claim: ok');
end $$;
select line as organizer_signup_alerts from (
  select 0 as n, 'organizer_signup_alerts: all assertions passed' as line
  union all
  select n, line from osa_lines) x
order by n;

rollback;
