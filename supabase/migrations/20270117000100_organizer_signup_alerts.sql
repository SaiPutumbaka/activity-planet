-- ============================================================================
-- Migration 84: an alert for every new organizer sign-up (schema_version 2.80).
--
-- Migration 83 saves organizer sign-ups from the site's /organizers page, but
-- nobody hears about one until they open the admin panel. This sends the
-- founder (every active moderator and admin) a notice by email, push and in
-- the app, through the same notification worker and Resend account as the
-- moderation and operations alerts of migration 77.
--
--   1. notification_kind gains organizer_signup_new (its own statement, first).
--   2. enqueue_notification and claim_pending_notifications (migration 77
--      bodies, 20270109000100_launch_audit_ops.sql): organizer_signup_new is a
--      staff kind like report_new, so it reaches moderators and admins only,
--      by email and push following only their channel switches, outside
--      meta.notify_email_daily_cap but inside the account-wide email budget
--      and its staff reserve. Every other line is unchanged.
--   3. organizer_signups_alert_moderators (after insert on organizer_signups):
--      one notice per sign-up for the first 10 of a UTC day, then one for the
--      rest of that day (11 a day at most for each moderator, so a flood of
--      sign-ups cannot use up the account's 70 emails a day). The notice
--      carries the reference, group, activity and city only, each folded to
--      one line (the form is public and the email body keeps line breaks);
--      the contact name and email stay in the admin panel. A repeat sign-up
--      that only updates the earlier row (same email and group inside 7 days)
--      sends nothing. An alert never stops a sign-up from being saved.
--   4. purge_organizer_signup_contacts (migration 83 body,
--      20270116000100_organizer_signups.sql): also deletes organizer_signup_new
--      notices older than 365 days, read or not, so the group name in a notice
--      never outlives the sign-up's own purge.
--   5. meta.schema_version 2.80 (never lowers a newer stamp).
--
-- Idempotent: safe to re-run. Checks: supabase/tests/organizer_signup_alerts.sql.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Enum value (its own statement, before anything uses it)
-- ---------------------------------------------------------------------------
alter type public.notification_kind add value if not exists 'organizer_signup_new';

-- ---------------------------------------------------------------------------
-- 2. Rebuilt: enqueue_notification and claim_pending_notifications
-- ---------------------------------------------------------------------------

-- enqueue_notification (migration 77 body, 20270109000100_launch_audit_ops.sql)
create or replace function public.enqueue_notification(
  p_user_id    uuid,
  p_kind       public.notification_kind,
  p_dedupe_key text,
  p_event_id   uuid default null,
  p_hub_id     uuid default null,
  p_chapter_id uuid default null,
  p_actor_id   uuid default null,
  p_payload    jsonb default '{}'::jsonb,
  p_batch      boolean default false)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  np           public.notification_prefs%rowtype;
  v_topic      boolean;
  v_email      public.notification_channel_status;
  v_push       public.notification_channel_status;
  v_push_after timestamptz;
  v_tz         text;
  v_now_local  timestamp;
  v_local      time;
  v_quiet      boolean;
  v_id         uuid;
  v_joiner     text;
begin
  if p_user_id is null or p_kind is null or nullif(btrim(coalesce(p_dedupe_key, '')), '') is null then
    return null;
  end if;
  if not exists (select 1 from public.profiles
                  where id = p_user_id and status = 'active' and deleted_at is null) then
    return null;
  end if;
  -- Migration 63: collector alerts go to moderators only.
  -- Migration 77: so do the moderation and operations alerts.
  -- Migration 84: and organizer sign-up alerts.
  if p_kind::text in ('collector_alert', 'report_new', 'takedown_new', 'moderation_due', 'ops_alert',
                     'organizer_signup_new') and not exists (   -- Migration 84
       select 1 from public.user_roles r where r.user_id = p_user_id and r.role in ('moderator', 'admin')) then
    return null;
  end if;
  -- Migration 51: across a block, social notices are dropped and every other
  -- notice loses its actor; a mute drops the social notices.
  if p_actor_id is not null and p_actor_id <> p_user_id then
    if public.users_blocked(p_user_id, p_actor_id) then
      -- Migration 58: message and message_request are social too.
      if p_kind in ('attendee_joined', 'hub_new_event', 'message', 'message_request') then
        return null;
      end if;
      p_actor_id := null;
    elsif p_kind in ('attendee_joined', 'hub_new_event', 'message', 'message_request')
          and exists (select 1 from public.mutes m where m.muter_id = p_user_id and m.muted_id = p_actor_id) then
      return null;
    end if;
  end if;

  select * into np from public.notification_prefs where user_id = p_user_id;
  -- Topic switches; confirmations of the person's own actions and claim
  -- reviews are transactional and follow only the channel switches.
  v_topic := case
    when p_kind in ('event_reminder_day', 'event_reminder_2h') then coalesce(np.event_reminders, true)
    when p_kind in ('event_cancelled', 'event_updated', 'broadcast') then coalesce(np.event_updates, true)
    when p_kind in ('attendee_joined', 'hub_new_event') then coalesce(np.hub_activity, true)
    when p_kind = 'checkin_prompt' then coalesce(np.checkin_prompts, true)
    when p_kind in ('message', 'message_request') then coalesce(np.messages, true)   -- Migration 58
    -- Migration 60: booking reminders, review prompts and review notices follow bookings;
    -- confirmations, declines, cancellations and payment due are transactional.
    when p_kind in ('booking_reminder_day', 'booking_reminder_2h', 'booking_review_prompt', 'review_received', 'review_reply') then coalesce(np.bookings, true)
    else true
  end;
  v_email := case when np.unsubscribed_all_at is not null or not coalesce(np.email_enabled, true) or not v_topic
                       -- Migration 58: chat notices never go by email (the daily cap is for plans).
                       or p_kind in ('message', 'message_request')
                       -- Migration 60: of the booking kinds only requested, confirmed, cancelled and
                       -- payment due are emailed (logistics).
                       or p_kind in ('booking_declined', 'booking_reminder_day', 'booking_reminder_2h', 'booking_review_prompt',
                                      'booking_no_show', 'review_received', 'review_reply', 'coach_payout_action')
                       -- Migration 63: collector alerts are in-app only (moderators).
                       or p_kind = 'collector_alert'
                  then 'skipped' else 'pending' end;
  -- Migration 77: report_new, takedown_new, moderation_due and ops_alert are emailed and pushed
  -- (moderators only, above), following only the channel switches; their email does not count
  -- against meta.notify_email_daily_cap, only against the account-wide email budget.
  -- Migration 84: organizer_signup_new is handled the same way.
  v_push  := case when np.unsubscribed_all_at is not null or not coalesce(np.push_enabled, true) or not v_topic
                       or p_kind = 'collector_alert'   -- Migration 63
                  then 'skipped' else 'pending' end;

  if v_push = 'pending' and np.quiet_start is not null and np.quiet_end is not null
     and np.quiet_start <> np.quiet_end then
    v_tz := case when public.is_valid_timezone(np.timezone) then np.timezone else 'America/New_York' end;
    v_now_local := now() at time zone v_tz;
    v_local := v_now_local::time;
    v_quiet := case when np.quiet_start < np.quiet_end
                    then v_local >= np.quiet_start and v_local < np.quiet_end
                    else v_local >= np.quiet_start or v_local < np.quiet_end end;
    if v_quiet then
      v_push_after := ((v_now_local::date + np.quiet_end)
                       + case when np.quiet_end <= v_local then interval '1 day' else interval '0' end)
                      at time zone v_tz;
    end if;
  end if;

  if p_batch and p_kind = 'message' then
    -- Migration 58: a burst of messages is one row; count is the number of
    -- messages, seq the newest, actor the latest sender. Seen again on news.
    insert into public.notifications as n
      (user_id, kind, event_id, hub_id, chapter_id, actor_id, payload, dedupe_key, email_status, push_status, push_after)
    values (p_user_id, p_kind, p_event_id, p_hub_id, p_chapter_id, p_actor_id,
            coalesce(p_payload, '{}'::jsonb) || jsonb_build_object('count', 1),
            p_dedupe_key, v_email, v_push, v_push_after)
    on conflict (dedupe_key) do update
       set payload  = n.payload || jsonb_build_object(
                        'count', coalesce((n.payload ->> 'count')::integer, 1) + 1,
                        'seq', coalesce(p_payload -> 'seq', n.payload -> 'seq')),
           actor_id = excluded.actor_id,
           read_at  = null,
           seen_at  = null
    returning n.id into v_id;
  elsif p_batch then
    -- joiners: md5(dedupe_key || ':' || actor) per distinct actor, so the set
    -- never stores a user id (account deletion needs no payload scrub).
    v_joiner := md5(p_dedupe_key || ':' || coalesce(p_actor_id::text, ''));
    insert into public.notifications as n
      (user_id, kind, event_id, hub_id, chapter_id, actor_id, payload, dedupe_key, email_status, push_status, push_after)
    values (p_user_id, p_kind, p_event_id, p_hub_id, p_chapter_id, p_actor_id,
            coalesce(p_payload, '{}'::jsonb)
              || jsonb_build_object('count', 1, 'joiners', jsonb_build_array(v_joiner)),
            p_dedupe_key, v_email, v_push, v_push_after)
    on conflict (dedupe_key) do update
       set payload  = n.payload || jsonb_build_object(
                        'joiners', coalesce(n.payload -> 'joiners',
                                            jsonb_build_array(md5(n.dedupe_key || ':' || coalesce(n.actor_id::text, ''))))
                                   || to_jsonb(v_joiner),
                        'count', jsonb_array_length(coalesce(n.payload -> 'joiners',
                                            jsonb_build_array(md5(n.dedupe_key || ':' || coalesce(n.actor_id::text, ''))))) + 1),
           actor_id = excluded.actor_id,
           read_at  = null,
           seen_at  = null
     where p_actor_id is not null
       and not (coalesce(n.payload -> 'joiners',
                         jsonb_build_array(md5(n.dedupe_key || ':' || coalesce(n.actor_id::text, '')))) ? v_joiner)
    returning n.id into v_id;
  else
    insert into public.notifications
      (user_id, kind, event_id, hub_id, chapter_id, actor_id, payload, dedupe_key, email_status, push_status, push_after)
    values (p_user_id, p_kind, p_event_id, p_hub_id, p_chapter_id, p_actor_id, coalesce(p_payload, '{}'::jsonb),
            p_dedupe_key, v_email, v_push, v_push_after)
    on conflict (dedupe_key) do nothing
    returning id into v_id;
  end if;
  return v_id;
end $$;


-- claim_pending_notifications (migration 77 body, same file)
create or replace function public.claim_pending_notifications(p_limit integer default 50)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_limit     integer := greatest(1, least(coalesce(p_limit, 50), 100));
  v_cap       integer;
  v_day       date := (now() at time zone 'UTC')::date;
  v_reserved  integer;
  n           public.notifications%rowtype;
  np          public.notification_prefs%rowtype;
  e           public.events%rowtype;
  v_email     boolean;
  v_push      boolean;
  v_email_st  public.notification_channel_status;
  v_push_st   public.notification_channel_status;
  v_push_aft  timestamptz;
  v_err       text;
  v_topic     boolean;
  v_social    boolean;
  v_blocked   boolean;
  v_actor     text;
  v_quiet     timestamptz;
  v_to        text;
  v_devices   jsonb;
  v_out       jsonb := '[]'::jsonb;
  v_conv      uuid;   -- Migration 58
  v_bk        uuid;   -- Migration 60
  v_room      integer;            -- Migration 77: the account-wide email budget left
  v_keep      integer;            -- Migration 77: kept back for moderation and operations alerts
  v_staff     boolean;
  v_notify_n  integer := 0;
  v_staff_n   integer := 0;
begin
  -- Expire what is too old to be useful (in-app keeps it).
  update public.notifications
     set email_status = case when email_status = 'pending' then 'skipped'::public.notification_channel_status else email_status end,
         push_status  = case when push_status  = 'pending' then 'skipped'::public.notification_channel_status else push_status end,
         last_error   = 'expired',
         claimed_at   = null
   where (email_status = 'pending' or push_status = 'pending')
     and created_at < now() - interval '2 days';

  v_cap := coalesce((select case when value ~ '^\d{1,5}$' then value::integer end
                       from public.meta where key = 'notify_email_daily_cap'), 90);
  insert into public.notification_email_days (day) values (v_day) on conflict (day) do nothing;
  select reserved into v_reserved from public.notification_email_days where day = v_day for update;
  -- Migration 77: one account-wide budget (meta email_daily_cap_total, email_monthly_cap_total)
  -- shared with verification codes and the scorecard, below Resend's free plan so Auth email keeps
  -- a reserve; meta.email_staff_reserve of it is kept for the moderation and operations alerts.
  perform pg_advisory_xact_lock(hashtext('ap.email_budget'));
  v_room := private.email_budget_room();
  v_keep := private.email_meta_int('email_staff_reserve', 10);

  for n in
    select * from public.notifications x
     where (x.email_status = 'pending'
            or (x.push_status = 'pending' and (x.push_after is null or x.push_after <= now())))
       and (x.claimed_at is null or x.claimed_at < now() - interval '10 minutes')
     order by x.created_at
     limit v_limit
     for update skip locked
  loop
    v_email_st := n.email_status;
    v_push_st  := n.push_status;
    v_push_aft := n.push_after;
    v_err := null;
    v_email := n.email_status = 'pending';
    v_push := n.push_status = 'pending' and (n.push_after is null or n.push_after <= now());

    -- Five tries per channel, then failed.
    if n.attempts >= 5 then
      if v_email then v_email_st := 'failed'; end if;
      if v_push then v_push_st := 'failed'; end if;
      v_email := false; v_push := false; v_err := 'too_many_attempts';
    end if;

    -- Migration 63: collector alerts are in-app only; never email or push, whatever the row says.
    if (v_email or v_push) and n.kind = 'collector_alert' then
      if v_email then v_email_st := 'skipped'; end if;
      if v_push then v_push_st := 'skipped'; end if;
      v_email := false; v_push := false; v_err := 'in_app_only';
    end if;

    -- Migration 77: moderation and operations alerts reach moderators only.
    v_staff := n.kind::text in ('report_new', 'takedown_new', 'moderation_due', 'ops_alert',
                                'organizer_signup_new');   -- Migration 84
    if (v_email or v_push) and v_staff and not exists (
         select 1 from public.user_roles r where r.user_id = n.user_id and r.role in ('moderator', 'admin')) then
      if v_email then v_email_st := 'skipped'; end if;
      if v_push then v_push_st := 'skipped'; end if;
      v_email := false; v_push := false; v_err := 'not_moderator';
    end if;

    -- Seen in the app already: nothing to send.
    if (v_email or v_push) and n.read_at is not null then
      if v_email then v_email_st := 'skipped'; end if;
      if v_push then v_push_st := 'skipped'; end if;
      v_email := false; v_push := false; v_err := 'read_in_app';
    end if;

    -- The recipient, and their prefs as they are now.
    if (v_email or v_push) and not exists (
         select 1 from public.profiles p
          where p.id = n.user_id and p.status = 'active' and p.deleted_at is null) then
      if v_email then v_email_st := 'skipped'; end if;
      if v_push then v_push_st := 'skipped'; end if;
      v_email := false; v_push := false; v_err := 'inactive_recipient';
    end if;

    if v_email or v_push then
      select * into np from public.notification_prefs where user_id = n.user_id;
      v_topic := case
        when n.kind in ('event_reminder_day', 'event_reminder_2h') then coalesce(np.event_reminders, true)
        when n.kind in ('event_cancelled', 'event_updated', 'broadcast') then coalesce(np.event_updates, true)
        when n.kind in ('attendee_joined', 'hub_new_event') then coalesce(np.hub_activity, true)
        when n.kind = 'checkin_prompt' then coalesce(np.checkin_prompts, true)
        when n.kind in ('message', 'message_request') then coalesce(np.messages, true)   -- Migration 58
        when n.kind in ('booking_reminder_day', 'booking_reminder_2h', 'booking_review_prompt', 'review_received', 'review_reply') then coalesce(np.bookings, true)   -- Migration 60
        else true
      end;
      if v_email and (np.unsubscribed_all_at is not null or not coalesce(np.email_enabled, true) or not v_topic) then
        v_email_st := 'skipped'; v_email := false; v_err := 'prefs';
      end if;
      if v_push and (np.unsubscribed_all_at is not null or not coalesce(np.push_enabled, true) or not v_topic) then
        v_push_st := 'skipped'; v_push := false; v_err := 'prefs';
      end if;
    end if;

    -- Never across a block (or to a muter, for the social notices).
    -- Migration 56: the same rule as enqueue_notification (migration 51). Only
    -- attendee_joined and hub_new_event are social; every other notice,
    -- broadcast included (it may carry plan logistics), still goes across a
    -- block or a mute but never names the actor.
    v_actor := null;
    if (v_email or v_push) and n.actor_id is not null and n.actor_id <> n.user_id then
      v_social := n.kind in ('attendee_joined', 'hub_new_event', 'message', 'message_request');   -- Migration 58
      v_blocked := public.users_blocked(n.user_id, n.actor_id);
      if v_social and (v_blocked or exists (select 1 from public.mutes m
                                             where m.muter_id = n.user_id and m.muted_id = n.actor_id)) then
        if v_email then v_email_st := 'skipped'; end if;
        if v_push then v_push_st := 'skipped'; end if;
        v_email := false; v_push := false; v_err := 'blocked';
      elsif not v_blocked then
        select p.first_name into v_actor from public.profiles p
         where p.id = n.actor_id and p.status = 'active' and p.deleted_at is null and p.moderation_state is null;
      end if;
    end if;

    -- Stale plan notices. Migration 56: every notice about a plan (all but
    -- event_cancelled, which is the news itself) is skipped once the plan is
    -- gone, moderated or cancelled, so a removed title never goes out; the
    -- already-started check stays for reminders only.
    if (v_email or v_push) and n.event_id is not null and n.kind <> 'event_cancelled' then
      select * into e from public.events where id = n.event_id;
      if not found or e.moderation_state is not null
         or e.status = 'cancelled'
         or (n.kind in ('event_reminder_day', 'event_reminder_2h') and e.starts_at <= now()) then
        if v_email then v_email_st := 'skipped'; end if;
        if v_push then v_push_st := 'skipped'; end if;
        v_email := false; v_push := false; v_err := 'stale';
      end if;
    end if;

    -- Migration 58: chat notices. Never email; nothing once the conversation
    -- is gone, closed or muted now, or the member has read up to its seq.
    if (v_email or v_push) and n.kind in ('message', 'message_request') then
      if v_email then
        v_email_st := 'skipped'; v_email := false; v_err := 'prefs';
      end if;
      v_conv := case when n.payload ->> 'conversation_id' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                     then (n.payload ->> 'conversation_id')::uuid end;
      if v_push and (
           not exists (select 1 from public.conversations c where c.id = v_conv and c.closed_at is null)
           or exists (select 1 from public.conversation_members cm
                       where cm.conversation_id = v_conv and cm.user_id = n.user_id
                         and (cm.muted_until > now() or cm.removed_at is not null or cm.left_at is not null
                              or (n.kind = 'message' and n.payload ->> 'seq' ~ '^\d{1,18}$'
                                  and cm.last_read_seq >= (n.payload ->> 'seq')::bigint)))) then
        v_push_st := 'skipped'; v_push := false; v_err := 'stale';
      end if;
    end if;

    -- Migration 60: booking notices. Email only for requested, confirmed, cancelled and payment
    -- due; reminders, payment due and review prompts are skipped once the booking moved on.
    if v_email and n.kind in ('booking_declined', 'booking_reminder_day', 'booking_reminder_2h', 'booking_review_prompt',
                                      'booking_no_show', 'review_received', 'review_reply', 'coach_payout_action') then
      v_email_st := 'skipped'; v_email := false; v_err := 'prefs';
    end if;
    if (v_email or v_push) and n.kind in ('booking_reminder_day', 'booking_reminder_2h', 'booking_payment_due',
                                          'booking_review_prompt') then
      v_bk := case when n.payload ->> 'booking_id' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                   then (n.payload ->> 'booking_id')::uuid end;
      if not exists (
           select 1 from public.bookings b
            where b.id = v_bk
              and ((n.kind in ('booking_reminder_day', 'booking_reminder_2h') and b.status = 'confirmed' and b.starts_at > now())
                   or (n.kind = 'booking_payment_due'
                       and (n.payload ? 'fallback' or (b.status = 'confirmed' and b.payment_state in ('due', 'processing'))))
                   or (n.kind = 'booking_review_prompt' and b.status = 'completed'
                       and not exists (select 1 from public.coach_reviews r where r.booking_id = b.id)))) then
        if v_email then v_email_st := 'skipped'; end if;
        if v_push then v_push_st := 'skipped'; end if;
        v_email := false; v_push := false; v_err := 'stale';
      end if;
    end if;

    -- Quiet hours, as set now (push waits, never dropped).
    if v_push then
      v_quiet := public.notification_quiet_until(n.user_id);
      if v_quiet is not null then
        v_push_aft := v_quiet; v_push := false;
      end if;
    end if;

    -- Email: a confirmed address and room under the daily cap.
    v_to := null;
    if v_email then
      select u.email into v_to from auth.users u
       where u.id = n.user_id and u.email_confirmed_at is not null and u.email is not null and u.email <> '';
      if v_to is null then
        v_email_st := 'skipped'; v_email := false; v_err := 'no_confirmed_email';
      -- Migration 77: alerts need only the account-wide budget; everything else also needs its
      -- daily cap and leaves the alerts' reserve.
      elsif v_staff and v_room > 0 then
        v_room := v_room - 1; v_staff_n := v_staff_n + 1;
      elsif v_staff then
        v_email_st := 'skipped'; v_email := false; v_err := 'email_budget';
      elsif v_reserved >= v_cap then
        v_email_st := 'skipped'; v_email := false; v_err := 'daily_cap';
      elsif v_room <= v_keep then
        v_email_st := 'skipped'; v_email := false; v_err := 'email_budget';
      else
        v_reserved := v_reserved + 1;
        v_room := v_room - 1; v_notify_n := v_notify_n + 1;
      end if;
    end if;

    -- Push: live web devices on an allowed service.
    v_devices := null;
    if v_push then
      select coalesce(jsonb_agg(jsonb_build_object(
               'device_id', d.id,
               'endpoint', d.subscription ->> 'endpoint',
               'p256dh', d.subscription #>> '{keys,p256dh}',
               'auth', d.subscription #>> '{keys,auth}') order by d.last_seen_at desc), '[]'::jsonb)
        into v_devices
        from (select * from public.push_devices pd
               where pd.user_id = n.user_id and pd.revoked_at is null and pd.platform = 'web'
                 and public.push_endpoint_allowed(pd.subscription ->> 'endpoint')
                 and pd.subscription #>> '{keys,p256dh}' is not null
                 and pd.subscription #>> '{keys,auth}' is not null
               order by pd.last_seen_at desc limit 10) d;
      if jsonb_array_length(v_devices) = 0 then
        v_push_st := 'skipped'; v_push := false; v_devices := null;
        v_err := coalesce(v_err, 'no_device');
      end if;
    end if;

    update public.notifications
       set email_status = v_email_st,
           push_status  = v_push_st,
           push_after   = v_push_aft,
           claimed_at   = case when v_email or v_push then now() else null end,
           attempts     = attempts + case when v_email or v_push then 1 else 0 end,
           last_error   = coalesce(v_err, last_error)
     where id = n.id;

    if v_email or v_push then
      v_out := v_out || jsonb_build_array(jsonb_build_object(
        'id', n.id,
        'kind', n.kind,
        'created_at', n.created_at,
        'event_id', n.event_id,
        'payload', n.payload - 'joiners',
        'actor_name', v_actor,
        'hub', (select jsonb_build_object('slug', h.slug, 'name', h.name) from public.hubs h where h.id = n.hub_id),
        'chapter', (select jsonb_build_object('slug', c.slug, 'name', c.name) from public.hub_chapters c where c.id = n.chapter_id),
        'email', case when v_email then jsonb_build_object(
                   'to', v_to, 'unsubscribe_token', public.notification_unsubscribe_token(n.user_id)) end,
        'push', case when v_push then v_devices end));
    end if;
  end loop;

  update public.notification_email_days set reserved = v_reserved where day = v_day;
  perform private.email_budget_add('notify', v_notify_n);   -- Migration 77
  perform private.email_budget_add('staff', v_staff_n);
  return v_out;
end $$;


-- ---------------------------------------------------------------------------
-- 3. The alert
-- ---------------------------------------------------------------------------
create or replace function private.organizer_signups_alert_moderators()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_today integer;
  v_key   text;
  v_pay   jsonb;
begin
  select count(*) into v_today
    from public.organizer_signups s
   where s.created_at >= date_trunc('day', now() at time zone 'UTC') at time zone 'UTC';
  if v_today <= 10 then
    -- The first 10 of a UTC day are a notice each. The form is public and the email body keeps
    -- line breaks, so every value is folded to one line before it is cut.
    v_key := 'organizer_signup_new:' || new.id::text;
    v_pay := jsonb_build_object(
      'reference', new.reference,
      'group', left(btrim(regexp_replace(new.group_name, '[[:cntrl:][:space:]]+', ' ', 'g')), 120),
      'activity', left(btrim(regexp_replace(new.activity, '[[:cntrl:][:space:]]+', ' ', 'g')), 120),
      'city', left(btrim(regexp_replace(new.city, '[[:cntrl:][:space:]]+', ' ', 'g')), 120),
      'more', false);
  else
    -- After that, one notice for the rest of the day: 11 a day at most for each moderator, so a
    -- flood cannot spend the account's email budget. It names no sign-up.
    v_key := 'organizer_signup_new:more:' || to_char(now() at time zone 'UTC', 'YYYY-MM-DD');
    v_pay := jsonb_build_object('more', true);
  end if;
  perform private.notify_moderators('organizer_signup_new', v_key, v_pay);
  return null;
exception when others then
  -- An alert never stops a sign-up from being saved.
  raise warning 'organizer_signups_alert_moderators: %', sqlstate;
  return null;
end $$;
comment on function private.organizer_signups_alert_moderators() is
  'Migration 84, trigger: queues an organizer_signup_new notice (reference, group, activity and city, each one line of at most 120 characters; no contact details) for every active moderator and admin when an organizer signs up on the site. One per sign-up for the first 10 of a UTC day, then one {more: true} notice for the rest of that day.';
drop trigger if exists organizer_signups_alert_moderators on public.organizer_signups;
create trigger organizer_signups_alert_moderators after insert on public.organizer_signups
  for each row execute function private.organizer_signups_alert_moderators();

comment on function private.notify_moderators(text, text, jsonb) is
  'Migration 77, internal: queues a p_kind notice (report_new, takedown_new, moderation_due, ops_alert; migration 84 adds organizer_signup_new) for every active moderator and admin with dedupe key p_key:<moderator>. Returns the notices added.';

-- ---------------------------------------------------------------------------
-- 4. purge_organizer_signup_contacts (migration 83 body, 20270116000100_organizer_signups.sql)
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
  -- Migration 84: the alert's notice holds the group's name. A sign-up cannot have been closed for
  -- a year before it is a year old, so this always runs before or with the clearing above
  -- (purge_read_notifications only removes notices that were read).
  delete from public.notifications n
   where n.kind::text = 'organizer_signup_new' and n.created_at < now() - interval '365 days';
  return v_n;
end $$;
comment on function public.purge_organizer_signup_contacts() is
  'Migration 83, pg_cron organizer-signups-purge daily: clears the name, email, email hash, group name, schedule, link, message and note of organizer sign-ups closed (onboarded or declined) more than a year ago or received more than two years ago, and client hashes after two days. Reference, dates, activity, city and status stay. Migration 84: also deletes organizer_signup_new notices older than 365 days, read or not.';

-- ---------------------------------------------------------------------------
-- Privileges (explicit) and version stamp (last; never lowers a newer stamp)
-- ---------------------------------------------------------------------------
revoke all on function private.organizer_signups_alert_moderators() from public, anon, authenticated;
-- Rebuilt.
revoke all on function public.enqueue_notification(uuid, public.notification_kind, text, uuid, uuid, uuid, uuid, jsonb, boolean)
  from public, anon, authenticated;
revoke all on function public.claim_pending_notifications(integer) from public, anon, authenticated;
grant execute on function public.claim_pending_notifications(integer) to service_role;
revoke all on function public.purge_organizer_signup_contacts() from public, anon, authenticated;
grant execute on function public.purge_organizer_signup_contacts() to service_role;

insert into public.meta (key, value) values ('schema_version', '2.80')
  on conflict (key) do update set value = excluded.value, updated_at = now()
  where string_to_array(public.meta.value, '.')::int[] < array[2, 80];
