-- Durable global delivery kill switch and safe claim release.
-- The existing environment switch remains an independent fail-closed gate.

begin;

create table public.delivery_runtime_control (
  singleton_id boolean primary key default true check (singleton_id),
  enabled boolean not null default false,
  updated_at timestamptz not null default clock_timestamp()
);

insert into public.delivery_runtime_control (singleton_id, enabled)
values (true, false);

alter table public.delivery_runtime_control enable row level security;
revoke all privileges on table public.delivery_runtime_control
from public, anon, authenticated, service_role;

create table public.delivery_runtime_control_events (
  id uuid primary key default gen_random_uuid(),
  actor_user_id uuid not null references auth.users(id) on delete restrict,
  enabled boolean not null,
  reason text not null check (char_length(reason) between 8 and 500),
  created_at timestamptz not null default clock_timestamp()
);

alter table public.delivery_runtime_control_events enable row level security;
revoke all privileges on table public.delivery_runtime_control_events
from public, anon, authenticated, service_role;

create function public.set_delivery_enabled(
  p_enabled boolean,
  p_reason text
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  if v_actor is null or not public.is_admin() then
    raise exception 'Database-backed admin access is required.'
      using errcode = '42501';
  end if;

  if p_enabled is null
     or char_length(v_reason) < 8
     or char_length(v_reason) > 500 then
    raise exception 'A switch state and bounded operational reason are required.'
      using errcode = '22023';
  end if;

  perform 1
  from public.delivery_runtime_control
  where singleton_id = true
  for update;

  if not found then
    raise exception 'Delivery runtime control is unavailable.'
      using errcode = '55000';
  end if;

  update public.delivery_runtime_control
  set enabled = p_enabled,
      updated_at = clock_timestamp()
  where singleton_id = true;

  insert into public.delivery_runtime_control_events (
    actor_user_id, enabled, reason
  )
  values (v_actor, p_enabled, v_reason);

  return p_enabled;
end;
$$;

revoke all privileges
on function public.set_delivery_enabled(boolean, text)
from public, anon, service_role;
grant execute
on function public.set_delivery_enabled(boolean, text)
to authenticated;

create function public.get_delivery_switch_audit(p_limit integer default 20)
returns table (
  id uuid,
  actor_user_id uuid,
  enabled boolean,
  reason text,
  created_at timestamptz
)
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'Database-backed admin access is required.'
      using errcode = '42501';
  end if;

  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'Audit limit must be between 1 and 100.'
      using errcode = '22023';
  end if;

  return query
  select e.id, e.actor_user_id, e.enabled, e.reason, e.created_at
  from public.delivery_runtime_control_events e
  order by e.created_at desc, e.id desc
  limit p_limit;
end;
$$;

revoke all privileges
on function public.get_delivery_switch_audit(integer)
from public, anon, service_role;
grant execute
on function public.get_delivery_switch_audit(integer)
to authenticated;

create function public.delivery_is_enabled()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(
    (select c.enabled from public.delivery_runtime_control c where c.singleton_id = true),
    false
  );
$$;

revoke all privileges
on function public.delivery_is_enabled()
from public, anon, authenticated, service_role;
grant execute on function public.delivery_is_enabled() to service_role;

create function public.release_delivery_claim(
  p_job_id uuid,
  p_claim_token uuid,
  p_clear_transport_started_at boolean default false
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_job public.delivery_ledger%rowtype;
  v_now timestamptz;
begin
  if p_job_id is null or p_claim_token is null or p_clear_transport_started_at is null then
    raise exception 'A job ID, claim token, and marker policy are required.' using errcode = '22023';
  end if;

  select * into v_job
  from public.delivery_ledger
  where id = p_job_id
  for update;

  v_now := clock_timestamp();

  if not found
     or v_job.state <> 'claimed'
     or v_job.claim_token is distinct from p_claim_token
     or v_job.claim_expires_at is null
     or v_job.claim_expires_at <= v_now then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  update public.delivery_ledger
  set
    state = 'queued',
    attempt_count = greatest(attempt_count - 1, 0),
    claim_token = null,
    claim_expires_at = null,
    next_attempt_at = v_now,
    transport_started_at = case
      when p_clear_transport_started_at then null
      else transport_started_at
    end,
    error_code = 'delivery_disabled',
    updated_at = v_now
  where id = v_job.id
    and state = 'claimed'
    and claim_token = p_claim_token
    and claim_expires_at > v_now;

  if not found then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  return true;
end;
$$;

revoke all privileges
on function public.release_delivery_claim(uuid, uuid, boolean)
from public, anon, authenticated, service_role;
grant execute
on function public.release_delivery_claim(uuid, uuid, boolean)
to service_role;

create or replace function public.begin_delivery_transport(
  p_job_id uuid,
  p_claim_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user_id uuid;
  v_kind text;
  v_profile public.profiles%rowtype;
  v_daily public.daily_reminder_preferences%rowtype;
  v_newsletter public.newsletter_preferences%rowtype;
  v_has_daily boolean := false;
  v_has_newsletter boolean := false;
  v_job public.delivery_ledger%rowtype;
  v_authorized boolean := false;
  v_recipient_suppressed boolean := false;
  v_soft_bounce_cooldown boolean := false;
  v_now timestamptz;
  v_started_at timestamptz;
  v_recipient_email text;
  v_recipient_confirmed boolean := false;
  v_transport_started_previously boolean := false;
begin
  if p_job_id is null or p_claim_token is null then
    raise exception 'A job ID and claim token are required.' using errcode = '22023';
  end if;

  select dl.user_id, dl.kind
  into v_user_id, v_kind
  from public.delivery_ledger dl
  where dl.id = p_job_id;

  if not found or v_user_id is null then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  select nullif(btrim(u.email), ''), u.email_confirmed_at is not null
  into v_recipient_email, v_recipient_confirmed
  from auth.users u
  where u.id = v_user_id
  for share;

  if not found then
    raise exception 'Delivery recipient is unavailable.' using errcode = '42501';
  end if;

  select p.*
  into v_profile
  from public.profiles p
  where p.user_id = v_user_id
  for update;

  if not found then
    raise exception 'Delivery member profile is unavailable.' using errcode = '42501';
  end if;

  if v_kind = 'daily_reminder' then
    select drp.*
    into v_daily
    from public.daily_reminder_preferences drp
    where drp.user_id = v_user_id
    for update;
    v_has_daily := found;
  elsif v_kind = 'weekly_newsletter' then
    select np.*
    into v_newsletter
    from public.newsletter_preferences np
    where np.user_id = v_user_id
    for update;
    v_has_newsletter := found;
  else
    raise exception 'Unsupported delivery kind.' using errcode = '22023';
  end if;

  select dl.*
  into v_job
  from public.delivery_ledger dl
  where dl.id = p_job_id
  for update;

  if not found
     or v_job.user_id is distinct from v_user_id
     or v_job.kind is distinct from v_kind
     or v_job.state <> 'claimed'
     or v_job.claim_token is distinct from p_claim_token
     or v_job.claim_expires_at is null then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  v_transport_started_previously := v_job.transport_started_at is not null;

  v_now := clock_timestamp();
  if v_job.claim_expires_at <= v_now then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  -- Event ingestion takes this same lock before writing suppression. If the
  -- event commits first, this send is cancelled; if this commits first, the
  -- already-authorized provider request may finish but later sends are blocked.
  perform pg_advisory_xact_lock(hashtextextended(v_user_id::text, 0));

  if not public.delivery_is_enabled() then
    update public.delivery_ledger
    set
      state = 'queued',
      attempt_count = greatest(attempt_count - 1, 0),
      claim_token = null,
      claim_expires_at = null,
      next_attempt_at = clock_timestamp(),
      error_code = 'delivery_disabled',
      updated_at = clock_timestamp()
    where id = v_job.id
      and state = 'claimed'
      and claim_token = p_claim_token
      and claim_expires_at > clock_timestamp();

    if not found then
      raise exception 'Delivery claim is not authorized.' using errcode = '42501';
    end if;

    return jsonb_build_object('outcome', 'paused');
  end if;

  select exists (
    select 1
    from public.delivery_recipient_suppressions s
    where s.user_id = v_user_id
  ) into v_recipient_suppressed;

  select exists (
    select 1
    from public.delivery_recipient_soft_bounce_cooldowns c
    where c.user_id = v_user_id
      and c.cooldown_until > clock_timestamp()
  ) into v_soft_bounce_cooldown;

  if v_kind = 'daily_reminder' then
    v_authorized :=
      v_has_daily
      and v_recipient_confirmed
      and v_recipient_email is not null
      and not v_profile.is_suspended
      and v_daily.daily_enabled
      and exists (
        select 1
        from pg_catalog.pg_timezone_names tz
        where tz.name = v_daily.timezone
      )
      and v_job.delivery_key =
        'daily:' || timezone(v_daily.timezone, v_job.scheduled_for)::date::text
      and v_job.scheduled_for = (
        (
          timezone(v_daily.timezone, v_job.scheduled_for)::date
          + v_daily.reminder_time
        ) at time zone v_daily.timezone
      );
  else
    v_authorized :=
      v_has_newsletter
      and v_recipient_confirmed
      and v_recipient_email is not null
      and not v_profile.is_suspended
      and v_newsletter.weekly_enabled
      and v_newsletter.consented_at is not null
      and exists (
        select 1
        from public.weekly_goodness_features f
        where v_job.delivery_key = 'weekly:' || f.week_start::text
      );
  end if;

  v_authorized := v_authorized
    and not v_recipient_suppressed
    and not v_soft_bounce_cooldown;

  v_now := clock_timestamp();
  if v_job.claim_expires_at <= v_now then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  if not v_authorized then
    update public.delivery_ledger
    set
      state = 'cancelled',
      cancelled_at = v_now,
      claim_token = null,
      claim_expires_at = null,
      next_attempt_at = null,
      error_code = case
        when v_recipient_suppressed then 'provider_recipient_suppressed'
        when v_soft_bounce_cooldown then 'provider_soft_bounce_cooldown'
        else 'authorization_revoked'
      end,
      updated_at = v_now
    where id = v_job.id
      and state = 'claimed'
      and claim_token = p_claim_token;

    if not found then
      raise exception 'Delivery claim is not authorized.' using errcode = '42501';
    end if;

    return jsonb_build_object('outcome', 'cancelled');
  end if;

  v_started_at := coalesce(v_job.transport_started_at, v_now);

  update public.delivery_ledger
  set
    transport_started_at = v_started_at,
    updated_at = v_now
  where id = v_job.id
    and state = 'claimed'
    and claim_token = p_claim_token
  returning transport_started_at into v_started_at;

  if not found then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'outcome', 'started',
    'transport_started_at', v_started_at,
    'recipient_email', v_recipient_email,
    'transport_started_previously', v_transport_started_previously
  );
end;
$$;

revoke all privileges
on function public.begin_delivery_transport(uuid, uuid)
from public, anon, authenticated, service_role;
grant execute
on function public.begin_delivery_transport(uuid, uuid)
to service_role;

notify pgrst, 'reload schema';

commit;
