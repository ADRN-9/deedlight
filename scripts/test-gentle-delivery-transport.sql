\set ON_ERROR_STOP on
\ir test-disposable-database-preflight.sql


\ir test-delivery-reliability-terminals.sql
\ir ../supabase/migrations/202609230021_gentle_delivery_transport.sql

-- The reduced disposable fixture does not install Sprint 11.3 invitation tables.
create or replace function public.record_invitation_acceptance(
  p_invited_user_id uuid,
  p_code text
)
returns boolean
language sql
security definer
as $invitation_fixture$
  select false;
$invitation_fixture$;

\ir ../supabase/migrations/202612040023_atomic_delivery_transport_authorization.sql
\ir ../supabase/migrations/202612050024_resend_provider_event_suppression.sql
\ir ../supabase/migrations/202612050025_delivery_global_kill_switch.sql
\ir ../supabase/migrations/202612050026_delivery_claim_lease_clock.sql

do $initial_transport_test$
begin
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name = 'delivery_ledger'
      and column_name = 'transport_started_at'
  ) then
    raise exception 'transport_started_at is missing.';
  end if;

  if has_function_privilege('anon', 'public.claim_delivery_jobs(timestamp with time zone,integer)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.claim_delivery_jobs(timestamp with time zone,integer)', 'EXECUTE')
     or has_function_privilege('anon', 'public.authorize_delivery_job(uuid,uuid)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.authorize_delivery_job(uuid,uuid)', 'EXECUTE')
     or has_function_privilege('anon', 'public.begin_delivery_transport(uuid,uuid)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.begin_delivery_transport(uuid,uuid)', 'EXECUTE')
     or has_function_privilege('anon', 'public.enqueue_current_weekly_goodness_if_curated(timestamp with time zone,integer)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.enqueue_current_weekly_goodness_if_curated(timestamp with time zone,integer)', 'EXECUTE') then
    raise exception 'Browser roles must not execute delivery claim, authorization, transport, or scheduler RPCs.';
  end if;

  if not has_function_privilege('service_role', 'public.claim_delivery_jobs(timestamp with time zone,integer)', 'EXECUTE')
     or not has_function_privilege('service_role', 'public.authorize_delivery_job(uuid,uuid)', 'EXECUTE')
     or not has_function_privilege('service_role', 'public.begin_delivery_transport(uuid,uuid)', 'EXECUTE')
     or not has_function_privilege('service_role', 'public.enqueue_current_weekly_goodness_if_curated(timestamp with time zone,integer)', 'EXECUTE') then
    raise exception 'Service role delivery claim/authorization/transport/scheduler execution is incomplete.';
  end if;

  if not has_schema_privilege('service_role', 'public', 'USAGE')
     or has_schema_privilege('anon', 'public', 'CREATE')
     or has_schema_privilege('authenticated', 'public', 'CREATE') then
    raise exception 'Delivery schema permissions are not least-privilege.';
  end if;

  if has_table_privilege('service_role', 'public.daily_reminder_preferences', 'INSERT')
     or has_table_privilege('service_role', 'public.daily_reminder_preferences', 'UPDATE')
     or has_table_privilege('service_role', 'public.daily_reminder_preferences', 'DELETE')
     or has_table_privilege('service_role', 'public.newsletter_preferences', 'INSERT')
     or has_table_privilege('service_role', 'public.newsletter_preferences', 'UPDATE')
     or has_table_privilege('service_role', 'public.newsletter_preferences', 'DELETE') then
    raise exception 'Service role must not directly mutate private preference tables.';
  end if;

  if has_table_privilege('authenticated', 'public.newsletter_preferences', 'INSERT')
     or has_table_privilege('authenticated', 'public.newsletter_preferences', 'UPDATE')
     or has_table_privilege('authenticated', 'public.newsletter_preferences', 'DELETE') then
    raise exception 'Authenticated role must not directly mutate newsletter preferences.';
  end if;

  if not exists (
    select 1
    from pg_roles
    where rolname = 'service_role'
      and rolbypassrls
  ) then
    raise exception 'Service role must retain its explicit BYPASSRLS runtime attribute.';
  end if;

  if not exists (
    select 1
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'delivery_ledger'
      and c.relrowsecurity
  ) then
    raise exception 'Delivery ledger row-level security must remain enabled.';
  end if;

  if (
    select count(*)
    from pg_proc p
    where p.oid in (
      to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)'),
      to_regprocedure('public.authorize_delivery_job(uuid,uuid)'),
      to_regprocedure('public.begin_delivery_transport(uuid,uuid)')
    )
      and p.prosecdef
      and pg_get_userbyid(p.proowner) = current_user
  ) <> 3 then
    raise exception 'Delivery claim/authorization/transport functions must remain SECURITY DEFINER and owned by the migration executor.';
  end if;
end;
$initial_transport_test$;

do $fixture_identity_preflight$
begin
  if exists (
    select 1 from auth.users
    where id in (
      '00000000-0000-0000-0000-000000000006',
      '00000000-0000-0000-0000-000000000007',
      '00000000-0000-0000-0000-000000000021',
      '00000000-0000-0000-0000-000000000022'
    )
  ) then
    raise exception 'Refusing fixture setup: a reserved Deedlight test identity already exists.';
  end if;
end;
$fixture_identity_preflight$;

-- Recreate the production Auth trigger stack in this disposable fixture.
alter table auth.users
  add column if not exists raw_user_meta_data jsonb not null default '{}'::jsonb;

alter table public.profiles
  add column if not exists username text,
  add column if not exists display_name text not null default 'Deedlight member';

-- This definition is kept byte-for-byte aligned with migration 009.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public, auth
as $handle_new_user$
begin
  insert into public.profiles (
    user_id,
    username,
    display_name
  )
  values (
    new.id,
    'member-' || encode(gen_random_bytes(8), 'hex'),
    coalesce(
      nullif(new.raw_user_meta_data->>'display_name', ''),
      split_part(new.email, '@', 1),
      'Deedlight member'
    )
  )
  on conflict (user_id) do nothing;

  return new;
end;
$handle_new_user$;

do $auth_trigger_fixture$
begin
  if exists (
    select 1 from pg_trigger
    where tgrelid = 'auth.users'::regclass
      and not tgisinternal
      and tgname in (
        'on_auth_user_created',
        'on_auth_user_growth_insert',
        'on_auth_user_growth_email_confirmed'
      )
  ) then
    raise exception 'Unexpected Auth trigger already exists in disposable fixture.';
  end if;
end;
$auth_trigger_fixture$;

create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

create trigger on_auth_user_growth_insert
after insert on auth.users
for each row execute function public.handle_growth_signup();

create trigger on_auth_user_growth_email_confirmed
after update of email_confirmed_at on auth.users
for each row execute function public.handle_growth_signup();

insert into auth.users (id, email, email_confirmed_at, raw_user_meta_data)
values (
  '00000000-0000-0000-0000-000000000006',
  'signup-atomic@example.test',
  null,
  '{"newsletter_weekly_opt_in": true}'::jsonb
);

do $signup_test$
begin
  if not exists (
    select 1
    from public.profiles p
    join public.newsletter_preferences np on np.user_id = p.user_id
    where p.user_id = '00000000-0000-0000-0000-000000000006'
      and np.weekly_enabled = true
      and np.consented_at is not null
      and np.consent_source = 'signup'
  ) then
    raise exception 'Signup did not create the explicitly opted-in newsletter preference.';
  end if;
end;
$signup_test$;

-- Keep the fixture week and claim lease on one database transaction clock.
begin;

insert into public.weekly_goodness_features (week_start)
values (date_trunc('week', timezone('UTC', transaction_timestamp()))::date)
on conflict (week_start) do nothing;

-- The final authorization must return the current confirmed Auth address.
update auth.users
set email = 'delivery-current@example.test'
where id = '00000000-0000-0000-0000-000000000002';

-- Create the disposable authenticated administrator before exercising the admin-only durable switch.
alter table public.profiles
  add column if not exists role text not null default 'member';

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public, auth, pg_temp
as $is_admin$
  select exists (
    select 1 from public.profiles p
    where p.user_id = auth.uid()
      and p.role = 'admin'
      and not p.is_suspended
  );
$is_admin$;

insert into auth.users (id, email, email_confirmed_at, raw_user_meta_data)
values ('00000000-0000-0000-0000-000000000007', 'delivery-admin@example.test', clock_timestamp(), '{}'::jsonb);

update public.profiles
set role = 'admin', is_suspended = false
where user_id = '00000000-0000-0000-0000-000000000007';

-- Prove the durable switch starts disabled and the admin RPC is the only enablement path.
\ir test-delivery-global-kill-switch.sql

set role service_role;
do $transport_test$
declare
  v_now timestamptz := transaction_timestamp();
  v_database_now timestamptz;
  v_wall_clock timestamptz;
  v_claimed_at timestamptz;
  v_claim_expires_at timestamptz;
  v_week_start date := date_trunc('week', timezone('UTC', transaction_timestamp()))::date;
  v_inserted integer;
  v_inserted_again integer;
  v_id uuid;
  v_token uuid;
  v_wrong_token uuid;
  v_started_1 timestamptz;
  v_started_2 timestamptz;
  v_start_result jsonb;
begin
  if current_user <> 'service_role' then
    raise exception 'Delivery transport test must execute as service_role, got %.', current_user;
  end if;

  v_inserted := public.enqueue_current_weekly_goodness_if_curated(
    v_now,
    5000
  );

  if v_inserted <> 1 then
    raise exception 'Expected one eligible curated weekly delivery, got %.', v_inserted;
  end if;

  v_inserted_again := public.enqueue_current_weekly_goodness_if_curated(
    v_now,
    5000
  );

  if v_inserted_again <> 0 then
    raise exception 'Repeated weekly scheduler call created duplicate logical deliveries.';
  end if;

  select job_id, claim_token
  into v_id, v_token
  from public.claim_delivery_jobs(v_now, 100)
  where delivery_key = 'weekly:' || v_week_start::text
  limit 1;

  if v_id is null or v_token is null then
    raise exception 'Transport test delivery was not claimed.';
  end if;

  select now(), clock_timestamp(), claimed_at, claim_expires_at
  into v_database_now, v_wall_clock, v_claimed_at, v_claim_expires_at
  from public.delivery_ledger
  where id = v_id
    and claim_token = v_token
    and state = 'claimed';

  if not found then
    raise exception 'Claim token did not match the active delivery ledger row.';
  end if;

  raise notice
    'delivery lease evidence: database_now=%, wall_clock=%, claimed_at=%, claim_expires_at=%, remaining=%',
    v_database_now, v_wall_clock, v_claimed_at, v_claim_expires_at,
    v_claim_expires_at - v_database_now;

  if v_database_now is distinct from v_now
     or v_claimed_at < v_database_now
     or v_claimed_at > v_wall_clock then
    raise exception 'Claim lease timestamp was not sampled after row lock: fixture=%, database_now=%, wall_clock=%, claimed_at=%.',
      v_now, v_database_now, v_wall_clock, v_claimed_at;
  end if;

  if v_claim_expires_at is distinct from v_claimed_at + interval '5 minutes'
     or v_claim_expires_at <= v_wall_clock then
    raise exception 'New claim lease is not live for five minutes: database_now=%, wall_clock=%, expires_at=%.',
      v_database_now, v_wall_clock, v_claim_expires_at;
  end if;

  if public.authorize_delivery_job(v_id, v_token) is not true then
    raise exception 'Transport test delivery was unexpectedly unauthorized.';
  end if;

  v_start_result := public.begin_delivery_transport(v_id, v_token);
  if v_start_result->>'outcome' <> 'started'
     or jsonb_typeof(v_start_result->'transport_started_at') <> 'string'
     or v_start_result->>'recipient_email' is distinct from (
       select email from auth.users where id = '00000000-0000-0000-0000-000000000002'
     ) then
    raise exception 'Valid authorization did not produce an explicit started outcome: %.', v_start_result;
  end if;
  v_started_1 := (v_start_result->>'transport_started_at')::timestamptz;

  v_start_result := public.begin_delivery_transport(v_id, v_token);
  if v_start_result->>'outcome' <> 'started' then
    raise exception 'Idempotent transport retry did not remain started: %.', v_start_result;
  end if;
  v_started_2 := (v_start_result->>'transport_started_at')::timestamptz;

  if v_started_1 is null or v_started_2 is distinct from v_started_1 then
    raise exception 'Transport start timestamp is not stable across retries.';
  end if;

  -- A different token must not authorize the active claim.
  v_wrong_token := gen_random_uuid();
  if v_wrong_token = v_token then
    raise exception 'Wrong-token fixture unexpectedly equals the claim token.';
  end if;

  begin
    perform public.authorize_delivery_job(v_id, v_wrong_token);
    raise exception 'Mismatched claim token unexpectedly authorized.';
  exception when sqlstate '42501' then
    null;
  end;

  begin
    perform public.begin_delivery_transport(v_id, v_wrong_token);
    raise exception 'Mismatched claim token unexpectedly began transport.';
  exception when sqlstate '42501' then
    null;
  end;

  -- An expired lease must fail closed for both authorization and transport.
  update public.delivery_ledger
  set claim_expires_at = v_database_now - interval '1 second'
  where id = v_id
    and claim_token = v_token;

  select claim_expires_at
  into v_claim_expires_at
  from public.delivery_ledger
  where id = v_id
    and claim_token = v_token;

  if v_claim_expires_at is null or v_claim_expires_at >= now() then
    raise exception 'Expired-claim fixture did not expire relative to database now(): now=%, expires_at=%.',
      now(), v_claim_expires_at;
  end if;

  begin
    perform public.authorize_delivery_job(v_id, v_token);
    raise exception 'Expired claim unexpectedly authorized.';
  exception when sqlstate '42501' then
    null;
  end;

  begin
    perform public.begin_delivery_transport(v_id, v_token);
    raise exception 'Expired claim unexpectedly began transport.';
  exception when sqlstate '42501' then
    null;
  end;
end;
$transport_test$;
reset role;
commit;

select jsonb_build_object(
  'gentle_delivery_transport_db', 'pass',
  'transport_started_jobs', count(*) filter (where transport_started_at is not null)
) as gentle_delivery_transport_behavior
from public.delivery_ledger;

-- Concurrency-only fixtures. This file runs only against disposable PostgreSQL.
alter table public.profiles
  add column if not exists role text not null default 'member';

create table if not exists public.member_moderation_events (
  id uuid primary key default gen_random_uuid(),
  member_user_id uuid not null references auth.users(id) on delete cascade,
  actor_user_id uuid references auth.users(id) on delete set null,
  action text not null check (action in ('suspended', 'restored')),
  reason text not null check (char_length(reason) between 8 and 500),
  created_at timestamptz not null default clock_timestamp()
);

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public, auth, pg_temp
as $is_admin$
  select exists (
    select 1 from public.profiles p
    where p.user_id = auth.uid()
      and p.role = 'admin'
      and not p.is_suspended
  );
$is_admin$;

insert into auth.users (id, email, email_confirmed_at, raw_user_meta_data)
values ('00000000-0000-0000-0000-000000000007', 'delivery-admin@example.test', clock_timestamp(), '{}'::jsonb);

update public.profiles
set role = 'admin', is_suspended = false
where user_id = '00000000-0000-0000-0000-000000000007';

\ir test-provider-event-suppression.sql

create table if not exists public.deedlight_test_barriers (
  barrier_name text primary key,
  released boolean not null default false
);

create or replace function public.test_wait_for_barrier(p_name text)
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $barrier$
declare
  v_released boolean;
  v_deadline timestamptz := clock_timestamp() + interval '45 seconds';
begin
  loop
    select b.released into v_released
    from public.deedlight_test_barriers b
    where b.barrier_name = p_name;
    if coalesce(v_released, false) then return; end if;
    if clock_timestamp() >= v_deadline then
      raise exception 'Timed out waiting for test barrier %.', p_name;
    end if;
    perform pg_sleep(0.025);
  end loop;
end;
$barrier$;

\ir test-delivery-global-kill-switch.sql
