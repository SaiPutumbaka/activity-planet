-- ============================================================================
-- Staging check for the one statement of docs/ops/backup-restore.md that changes members' rows
-- by hand: "Close again the accounts that were closed after the backup" (a restored copy holds
-- those accounts as they were; a deletion runs as the member, so staff act for each one).
-- One transaction, asserts in DO blocks that raise on failure, rolled back at the end. Prints
-- pass/fail only, never ids, emails or rows (the repo and its Action logs are public).
--   1 The guide's block closes the accounts it names: each profile reads deleted and has an
--     unfinished row in the ledger. A member it does not name is left alone, and so are an id
--     that has no account here (made after the backup) and an account already closed.
--   2 Run again with the same ids it changes nothing: the ledger rows keep their request time.
-- The block below must stay word for word the one in the guide (the ids aside).
-- ============================================================================
begin;

create temporary table rc_lines (n serial, line text) on commit drop;

create function pg_temp.member(p_tag text) returns uuid language plpgsql as $$
declare
  v_id uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
  values (v_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
          'rca-' || p_tag || '-' || substr(md5(random()::text), 1, 8) || '@example.com', now(), now(), now());
  update public.profile_private set birth_date = date '1990-02-02' where user_id = v_id;
  update public.profiles
     set onboarding_completed_at = now(), guidelines_accepted_at = now(), first_name = 'Tester',
         created_at = now() - interval '5 days'
   where id = v_id;
  return v_id;
end $$;

-- The guide's block, with the ids given as text.
create function pg_temp.guide_block(p_ids uuid[]) returns text language sql as $f$
  select replace($g$
do $$
declare
  v_id uuid;
begin
  for v_id in select p.id from public.profiles p
               where p.id = any (array[IDS]::uuid[]) and p.status <> 'deleted' loop
    perform set_config('request.jwt.claims', json_build_object('sub', v_id, 'role', 'authenticated')::text, true);
    perform public.request_account_deletion('closed again after a restore');
  end loop;
end $$;
$g$, 'IDS', (select string_agg(quote_literal(i), ', ') from unnest(p_ids) i));
$f$;

do $$
declare
  v_a     uuid := pg_temp.member('a');
  v_b     uuid := pg_temp.member('b');
  v_c     uuid := pg_temp.member('c');
  v_gone  uuid := pg_temp.member('gone');
  v_none  uuid := gen_random_uuid();
  v_ids   uuid[];
  v_t     timestamptz;
  v_n     integer;
begin
  -- One account is closed already, the way a member closes it.
  perform set_config('request.jwt.claims', json_build_object('sub', v_gone, 'role', 'authenticated')::text, true);
  perform public.request_account_deletion(null);
  perform set_config('request.jwt.claims', '', true);
  update public.account_deletions set requested_at = now() - interval '2 days' where user_id = v_gone;
  select requested_at into v_t from public.account_deletions where user_id = v_gone;

  v_ids := array[v_a, v_b, v_none, v_gone];
  execute pg_temp.guide_block(v_ids);
  perform set_config('request.jwt.claims', '', true);

  select count(*) into v_n from public.profiles where id in (v_a, v_b) and status = 'deleted';
  if v_n <> 2 then
    raise exception 'FAIL 1 the block closed % of the 2 accounts it names', v_n;
  end if;
  select count(*) into v_n from public.account_deletions
   where user_id in (v_a, v_b) and completed_at is null and requested_at >= now();
  if v_n <> 2 then
    raise exception 'FAIL 1 % of the 2 closed accounts have an unfinished ledger row of this moment', v_n;
  end if;
  if (select status from public.profiles where id = v_c) = 'deleted'
     or exists (select 1 from public.account_deletions where user_id = v_c) then
    raise exception 'FAIL 1 a member the block does not name was closed';
  end if;
  if exists (select 1 from public.account_deletions where user_id = v_none) then
    raise exception 'FAIL 1 an id without an account got a ledger row';
  end if;
  if (select requested_at from public.account_deletions where user_id = v_gone) is distinct from v_t then
    raise exception 'FAIL 1 an account closed before was closed a second time';
  end if;
  insert into rc_lines (line) values ('1 the guide''s block closes the accounts it names, and only those: ok');

  -- 2. Again with the same ids: nothing changes.
  update public.account_deletions set requested_at = now() - interval '1 hour' where user_id in (v_a, v_b);
  execute pg_temp.guide_block(v_ids);
  perform set_config('request.jwt.claims', '', true);
  select count(*) into v_n from public.account_deletions
   where user_id in (v_a, v_b) and requested_at = now() - interval '1 hour';
  if v_n <> 2 then
    raise exception 'FAIL 2 a second run touched the ledger rows of % accounts', 2 - v_n;
  end if;
  insert into rc_lines (line) values ('2 run again, it changes nothing: ok');
end $$;

select line as restore_close_accounts from (
  select 0 as n, 'restore_close_accounts: all assertions passed' as line
  union all
  select n, line from rc_lines) x
order by n;

rollback;
