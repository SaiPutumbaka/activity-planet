-- ============================================================================
-- Migration 83: organizer sign-ups (schema_version 2.79).
--
-- The site's /organizers page lets someone who runs a recurring group (a run
-- club, a pickup game, a board-game night, a language swap) tell us about it
-- without an account, so the founder can follow up and help them set it up in
-- the app. Same shape as the listing removal form (migration 62): the public
-- route checks Turnstile and calls a service-role function with an HMAC of the
-- caller's IP; moderators work the list in the admin panel.
--
--   1. organizer_signups: service role only (RLS on, nothing granted to anon
--      or authenticated). Reference OS-XXXXXXXX. status new | contacted |
--      onboarded | declined.
--   2. submit_organizer_signup (service role): validation, 3 a day per email,
--      5 a day per client hash, 200 an hour overall; the same email and group
--      inside 7 days answers the earlier reference instead of a new row.
--   3. mod_organizer_signups and mod_organizer_signup_update (moderators).
--   4. purge_organizer_signup_contacts, pg_cron organizer-signups-purge daily:
--      contact details cleared a year after a sign-up is closed (onboarded or
--      declined) or two years after it came in, client hashes after two days.
--
-- Idempotent: safe to apply twice (staging may get it before the merge).
-- Checks: supabase/tests/organizer_signups.sql.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. organizer_signups
-- ---------------------------------------------------------------------------
create table if not exists public.organizer_signups (
  id                 uuid primary key default gen_random_uuid(),
  reference          text not null unique,
  contact_name       text not null,
  contact_email      text not null,
  email_hash         text not null,
  group_name         text not null,
  activity           text not null,
  city               text not null,
  schedule           text not null default '',
  link               text,
  message            text not null default '',
  status             text not null default 'new',
  note               text not null default '',
  handled_at         timestamptz,
  contact_cleared_at timestamptz,
  client_hash        text,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint organizer_signups_reference check (reference ~ '^OS-[0-9A-F]{8}$'),
  constraint organizer_signups_status check (status in ('new', 'contacted', 'onboarded', 'declined')),
  constraint organizer_signups_client_hash check (client_hash is null or client_hash ~ '^[0-9a-f]{64}$'),
  constraint organizer_signups_link check (link is null or (link ~ '^https://' and char_length(link) <= 2000)),
  constraint organizer_signups_lengths check (
    char_length(contact_name) <= 200 and char_length(contact_email) <= 254
    and char_length(group_name) <= 200 and char_length(activity) <= 200 and char_length(city) <= 200
    and char_length(schedule) <= 200 and char_length(message) <= 2000 and char_length(note) <= 1000),
  constraint organizer_signups_required check (
    contact_cleared_at is not null
    or (contact_name <> '' and contact_email <> '' and group_name <> '' and activity <> '' and city <> ''))
);
create index if not exists organizer_signups_open_idx on public.organizer_signups (created_at)
  where status in ('new', 'contacted');
create index if not exists organizer_signups_email_idx on public.organizer_signups (email_hash, created_at);
create index if not exists organizer_signups_created_idx on public.organizer_signups (created_at);
create index if not exists organizer_signups_client_idx on public.organizer_signups (client_hash, created_at)
  where client_hash is not null;
create or replace trigger organizer_signups_set_updated_at before update on public.organizer_signups
  for each row execute function public.set_updated_at();
comment on table public.organizer_signups is
  'Migration 83: organizers who told us about their recurring group on the site''s /organizers page, so the founder can follow up and set them up in the app. No account needed and nothing links the row to one. Service role only; moderators read through mod_organizer_signups. Contact details cleared a year after closing (onboarded or declined) or two years after the sign-up; reference, dates, city, activity and outcome stay.';

alter table public.organizer_signups enable row level security;
revoke all on public.organizer_signups from public, anon, authenticated;
grant all on public.organizer_signups to service_role;

-- ---------------------------------------------------------------------------
-- 2. submit_organizer_signup (service role: the site's /api/organizer-signup)
-- ---------------------------------------------------------------------------
create or replace function public.submit_organizer_signup(
  p_name text, p_email text, p_group text, p_activity text, p_city text,
  p_schedule text default null, p_link text default null, p_message text default null,
  p_client_hash text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_client   text := nullif(lower(btrim(coalesce(p_client_hash, ''))), '');
  v_name     text := btrim(coalesce(p_name, ''));
  v_email    text := lower(btrim(coalesce(p_email, '')));
  v_group    text := btrim(coalesce(p_group, ''));
  v_activity text := btrim(coalesce(p_activity, ''));
  v_city     text := btrim(coalesce(p_city, ''));
  v_schedule text := btrim(coalesce(p_schedule, ''));
  v_link     text := nullif(btrim(coalesce(p_link, '')), '');
  v_message  text := btrim(coalesce(p_message, ''));
  v_hash     text;
  v_ref      text;
begin
  if char_length(v_name) < 2 then
    raise exception 'name_required' using errcode = '22023';
  end if;
  if char_length(v_email) > 254 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    raise exception 'invalid_email' using errcode = '22023';
  end if;
  if char_length(v_group) < 2 then
    raise exception 'group_required' using errcode = '22023';
  end if;
  if char_length(v_activity) < 2 then
    raise exception 'activity_required' using errcode = '22023';
  end if;
  if char_length(v_city) < 2 then
    raise exception 'city_required' using errcode = '22023';
  end if;
  if char_length(v_name) > 200 or char_length(v_group) > 200 or char_length(v_activity) > 200
     or char_length(v_city) > 200 or char_length(v_schedule) > 200 or char_length(v_message) > 2000 then
    raise exception 'too_long' using errcode = '22023';
  end if;
  if v_link is not null and (v_link !~ '^https://[^[:space:]]+$' or char_length(v_link) > 2000
                             or v_link ~ '[[:cntrl:]]') then
    raise exception 'invalid_url' using errcode = '22023';
  end if;
  if v_client is not null and v_client !~ '^[0-9a-f]{64}$' then
    raise exception 'bad_request' using errcode = '22023';
  end if;

  v_hash := encode(extensions.digest(v_email, 'sha256'), 'hex');
  perform pg_advisory_xact_lock(hashtextextended('submit_organizer_signup:' || v_hash, 0));
  if v_client is not null then
    perform pg_advisory_xact_lock(hashtextextended('submit_organizer_signup:' || v_client, 0));
  end if;

  -- The same person sending the same group again (a double tap, or "did it go through?") gets
  -- the earlier reference back; the newest details win while it is still new.
  select s.reference into v_ref
    from public.organizer_signups s
   where s.email_hash = v_hash and lower(s.group_name) = lower(v_group)
     and s.created_at > now() - interval '7 days' and s.contact_cleared_at is null
   order by s.created_at desc
   limit 1;
  if v_ref is not null then
    update public.organizer_signups
       set contact_name = v_name, activity = v_activity, city = v_city, schedule = v_schedule,
           link = v_link, message = case when v_message <> '' then v_message else message end
     where reference = v_ref and status = 'new';
    return jsonb_build_object('reference', v_ref, 'repeat', true);
  end if;

  if (select count(*) from public.organizer_signups t
       where t.email_hash = v_hash and t.created_at > now() - interval '1 day') >= 3
     or (v_client is not null and (select count(*) from public.organizer_signups t
                                    where t.client_hash = v_client and t.created_at > now() - interval '1 day') >= 5)
     or (select count(*) from public.organizer_signups t where t.created_at > now() - interval '1 hour') >= 200 then
    raise exception 'rate_limited' using errcode = 'P0001';
  end if;

  loop
    v_ref := 'OS-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
    exit when not exists (select 1 from public.organizer_signups t where t.reference = v_ref);
  end loop;
  insert into public.organizer_signups (reference, contact_name, contact_email, email_hash, group_name,
                                        activity, city, schedule, link, message, client_hash)
  values (v_ref, v_name, v_email, v_hash, v_group, v_activity, v_city, v_schedule, v_link, v_message, v_client);
  return jsonb_build_object('reference', v_ref, 'repeat', false);
end $$;
comment on function public.submit_organizer_signup(text, text, text, text, text, text, text, text, text) is
  'Migration 83, service role only (the site''s /api/organizer-signup route, after its Turnstile check): an organizer tells us about their recurring group. Needs a name, an email, the group''s name, what it does and its city (each 2 to 200 characters); schedule at most 200, message at most 2,000, link optional and https. The same email and group inside 7 days returns the earlier reference with repeat true. 3 a day per email, 5 a day per p_client_hash (an HMAC of the caller''s IP made by the route; cleared after two days), 200 an hour overall (rate_limited). Returns {reference, repeat}. Errors: bad_request, name_required, invalid_email, group_required, activity_required, city_required, too_long, invalid_url, rate_limited.';

-- ---------------------------------------------------------------------------
-- 3. Moderators
-- ---------------------------------------------------------------------------
create or replace function public.mod_organizer_signups(p_open boolean default true, p_limit integer default 200)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  uid uuid := (select auth.uid());
begin
  if uid is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  if not public.is_moderator() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', t.id,
             'reference', t.reference,
             'status', t.status,
             'received_at', t.created_at,
             'name', t.contact_name,
             'email', t.contact_email,
             'group_name', t.group_name,
             'activity', t.activity,
             'city', t.city,
             'schedule', t.schedule,
             'link', t.link,
             'message', t.message,
             'note', t.note,
             'handled_at', t.handled_at
           ) order by t.created_at)
      from (select * from public.organizer_signups s
             where s.contact_cleared_at is null
               and case when coalesce(p_open, true) then s.status in ('new', 'contacted')
                        else s.status in ('onboarded', 'declined') end
             order by s.created_at
             limit greatest(1, least(coalesce(p_limit, 200), 500))) t), '[]'::jsonb);
end $$;
comment on function public.mod_organizer_signups(boolean, integer) is
  'Migration 83, moderators: organizer sign-ups, oldest first; open ones (new, contacted) by default, closed ones (onboarded, declined) with p_open false. Each item: id, reference, status, received_at, name, email, group_name, activity, city, schedule, link, message, note, handled_at.';

create or replace function public.mod_organizer_signup_update(p_id uuid, p_status text, p_note text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  uid    uuid := (select auth.uid());
  v_row  public.organizer_signups%rowtype;
  v_note text := left(btrim(coalesce(p_note, '')), 1000);
begin
  if uid is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  if not public.is_moderator() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if coalesce(p_status, '') not in ('new', 'contacted', 'onboarded', 'declined') then
    raise exception 'invalid_status' using errcode = '22023';
  end if;
  select * into v_row from public.organizer_signups where id = p_id for update;
  if not found or v_row.contact_cleared_at is not null then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  update public.organizer_signups
     set status = p_status,
         note = case when p_note is null then note else v_note end,
         handled_at = case when p_status = 'new' then null else now() end
   where id = p_id;
  return jsonb_build_object('id', p_id, 'status', p_status);
end $$;
comment on function public.mod_organizer_signup_update(uuid, text, text) is
  'Migration 83, moderators: sets an organizer sign-up''s status (new, contacted, onboarded, declined) and, when p_note is given, its private note (at most 1,000 characters). handled_at is the time of the last change, cleared when set back to new. Returns {id, status}. Errors: forbidden, invalid_status, not_found.';

-- ---------------------------------------------------------------------------
-- 4. Contact purge
-- ---------------------------------------------------------------------------
create or replace function public.purge_organizer_signup_contacts()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_n integer;
begin
  update public.organizer_signups
     set contact_name = '', contact_email = '', email_hash = '', group_name = '', schedule = '',
         link = null, message = '', note = '', client_hash = null, contact_cleared_at = now()
   where contact_cleared_at is null
     and ((status in ('onboarded', 'declined') and handled_at < now() - interval '365 days')
          or created_at < now() - interval '730 days');
  get diagnostics v_n = row_count;
  update public.organizer_signups set client_hash = null
   where client_hash is not null and created_at < now() - interval '2 days';
  return v_n;
end $$;
comment on function public.purge_organizer_signup_contacts() is
  'Migration 83, pg_cron organizer-signups-purge daily: clears the name, email, email hash, group name, schedule, link, message and note of organizer sign-ups closed (onboarded or declined) more than a year ago or received more than two years ago, and client hashes after two days. Reference, dates, activity, city and status stay.';

do $$
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    raise notice 'pg_cron is not installed; organizer-signups-purge not scheduled';
    return;
  end if;
  if exists (select 1 from cron.job where jobname = 'organizer-signups-purge') then
    perform cron.unschedule('organizer-signups-purge');
  end if;
  perform cron.schedule('organizer-signups-purge', '37 5 * * *', 'select public.purge_organizer_signup_contacts()');
end $$;

-- ---------------------------------------------------------------------------
-- Privileges (explicit) and version stamp (last; never lowers a newer stamp)
-- ---------------------------------------------------------------------------
revoke all on function public.submit_organizer_signup(text, text, text, text, text, text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.submit_organizer_signup(text, text, text, text, text, text, text, text, text)
  to service_role;
revoke all on function public.mod_organizer_signups(boolean, integer) from public, anon;
grant execute on function public.mod_organizer_signups(boolean, integer) to authenticated;
revoke all on function public.mod_organizer_signup_update(uuid, text, text) from public, anon;
grant execute on function public.mod_organizer_signup_update(uuid, text, text) to authenticated;
revoke all on function public.purge_organizer_signup_contacts() from public, anon, authenticated;
grant execute on function public.purge_organizer_signup_contacts() to service_role;

insert into public.meta (key, value) values ('schema_version', '2.79')
  on conflict (key) do update set value = excluded.value, updated_at = now()
  where string_to_array(public.meta.value, '.')::int[] < array[2, 79];
