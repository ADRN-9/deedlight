-- Atomic delivery transport authorization.
-- Serializes the final send decision with consent and suspension mutations.
-- Lock order: auth.users -> profile -> preference -> ledger.
-- Auth-user locking comes first because Auth UPDATE triggers may lock profiles.

begin;

do $$
begin
  if to_regclass('public.profiles') is null
     or to_regclass('public.daily_reminder_preferences') is null
     or to_regclass('public.newsletter_preferences') is null
     or to_regclass('public.delivery_ledger') is null
     or to_regprocedure('public.set_daily_reminder_preference(boolean,time without time zone,text)') is null
     or to_regprocedure('public.record_invitation_acceptance(uuid,text)') is null
     or to_regprocedure('public.begin_delivery_transport(uuid,uuid)') is null then
    raise exception 'Atomic delivery authorization requires migrations 009, 014, 016, 019, 020 and 021.';
  end if;
end;
$$;

-- Consent writes take the profile lock before the preference lock. The profile
-- row also serializes the no-preference-row case against first-time inserts.
create or replace function public.set_daily_reminder_preference(
  p_enabled boolean,
  p_reminder_time time without time zone,
  p_timezone text
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_enabled boolean := coalesce(p_enabled, false);
  v_timezone text := btrim(coalesce(p_timezone, ''));
  v_suspended boolean;
begin
  if v_actor is null then
    raise exception 'Authentication is required.' using errcode = '42501';
  end if;

  if p_reminder_time is null then
    raise exception 'A reminder time is required.' using errcode = '22023';
  end if;

  if char_length(v_timezone) < 1
     or char_length(v_timezone) > 64
     or not exists (
       select 1 from pg_catalog.pg_timezone_names tz where tz.name = v_timezone
     ) then
    raise exception 'A valid IANA timezone is required.' using errcode = '22023';
  end if;

  select p.is_suspended
  into v_suspended
  from public.profiles p
  where p.user_id = v_actor
  for update;

  if not found then
    raise exception 'Member profile is unavailable.' using errcode = '42501';
  end if;

  perform 1
  from public.daily_reminder_preferences drp
  where drp.user_id = v_actor
  for update;

  if v_enabled and v_suspended then
    raise exception 'Reminder preferences cannot be enabled while community access is suspended.'
      using errcode = '42501';
  end if;

  insert into public.daily_reminder_preferences (
    user_id, daily_enabled, reminder_time, timezone
  )
  values (v_actor, v_enabled, p_reminder_time, v_timezone)
  on conflict (user_id)
  do update set
    daily_enabled = excluded.daily_enabled,
    reminder_time = excluded.reminder_time,
    timezone = excluded.timezone,
    updated_at = clock_timestamp();

  return v_enabled;
end;
$$;

revoke all privileges
on function public.set_daily_reminder_preference(boolean, time without time zone, text)
from public, anon, authenticated, service_role;

grant execute
on function public.set_daily_reminder_preference(boolean, time without time zone, text)
to authenticated;

create or replace function public.set_newsletter_preference(
  p_enabled boolean
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_enabled boolean := coalesce(p_enabled, false);
  v_suspended boolean;
begin
  if v_actor is null then
    raise exception 'Authentication is required.' using errcode = '42501';
  end if;

  select p.is_suspended
  into v_suspended
  from public.profiles p
  where p.user_id = v_actor
  for update;

  if not found then
    raise exception 'Member profile is unavailable.' using errcode = '42501';
  end if;

  perform 1
  from public.newsletter_preferences np
  where np.user_id = v_actor
  for update;

  if v_enabled and v_suspended then
    raise exception 'Newsletter consent cannot be enabled while community access is suspended.'
      using errcode = '42501';
  end if;

  insert into public.newsletter_preferences (
    user_id, weekly_enabled, consented_at, unsubscribed_at, consent_source
  )
  values (
    v_actor,
    v_enabled,
    case when v_enabled then clock_timestamp() else null end,
    null,
    case when v_enabled then 'settings' else null end
  )
  on conflict (user_id)
  do update set
    weekly_enabled = excluded.weekly_enabled,
    consented_at = case
      when excluded.weekly_enabled
        then coalesce(public.newsletter_preferences.consented_at, clock_timestamp())
      else public.newsletter_preferences.consented_at
    end,
    unsubscribed_at = case
      when excluded.weekly_enabled then null
      when public.newsletter_preferences.weekly_enabled then clock_timestamp()
      else public.newsletter_preferences.unsubscribed_at
    end,
    consent_source = case
      when excluded.weekly_enabled then 'settings'
      else public.newsletter_preferences.consent_source
    end,
    updated_at = clock_timestamp();

  return v_enabled;
end;
$$;

revoke all privileges
on function public.set_newsletter_preference(boolean)
from public, anon, authenticated, service_role;

grant execute
on function public.set_newsletter_preference(boolean)
to authenticated;

-- Signup trigger writes use the same profile -> newsletter-preference order.
-- The profile row is created by on_auth_user_created before this trigger runs.
create or replace function public.handle_growth_signup()
returns trigger
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_newsletter_opt_in boolean := false;
  v_invite_code text;
  v_profile_user_id uuid;
begin
  select p.user_id
  into v_profile_user_id
  from public.profiles p
  where p.user_id = new.id
  for update;

  if not found then
    raise exception 'Signup profile must exist before growth preferences are written.';
  end if;

  if tg_op = 'INSERT' then
    v_newsletter_opt_in :=
      lower(coalesce(new.raw_user_meta_data->>'newsletter_weekly_opt_in', ''))
      in ('true', '1', 'yes', 'on');

    perform 1
    from public.newsletter_preferences np
    where np.user_id = new.id
    for update;

    insert into public.newsletter_preferences (
      user_id, weekly_enabled, consented_at, consent_source
    )
    values (
      new.id,
      v_newsletter_opt_in,
      case when v_newsletter_opt_in then clock_timestamp() else null end,
      case when v_newsletter_opt_in then 'signup' else null end
    )
    on conflict (user_id)
    do update set
      weekly_enabled = excluded.weekly_enabled,
      consented_at = case
        when excluded.weekly_enabled then coalesce(
          public.newsletter_preferences.consented_at,
          excluded.consented_at
        )
        else public.newsletter_preferences.consented_at
      end,
      consent_source = case
        when excluded.weekly_enabled then 'signup'
        else public.newsletter_preferences.consent_source
      end,
      updated_at = clock_timestamp();

    if new.email_confirmed_at is not null then
      v_invite_code := lower(btrim(coalesce(
        new.raw_user_meta_data->>'deedlight_invite_code', ''
      )));
      perform public.record_invitation_acceptance(
        new.id, nullif(v_invite_code, '')
      );
    end if;

    return new;
  end if;

  if tg_op = 'UPDATE'
     and old.email_confirmed_at is null
     and new.email_confirmed_at is not null then
    v_invite_code := lower(btrim(coalesce(
      new.raw_user_meta_data->>'deedlight_invite_code', ''
    )));
    perform public.record_invitation_acceptance(
      new.id, nullif(v_invite_code, '')
    );
  end if;

  return new;
end;
$$;

revoke all privileges
on function public.handle_growth_signup()
from public, anon, authenticated, service_role;

-- SECURITY DEFINER trigger execution is retained; the trigger function itself
-- is not directly callable by browser or service roles.

-- Prevent service-role callers from bypassing the serialized consent RPCs.
-- SECURITY DEFINER functions and signup triggers retain owner-level writes.
revoke all privileges
on table public.daily_reminder_preferences
from public, anon, authenticated, service_role;

revoke all privileges
on table public.newsletter_preferences
from public, anon, authenticated, service_role;

grant select
on table public.daily_reminder_preferences, public.newsletter_preferences
to authenticated, service_role;

-- Drop/recreate because PostgreSQL does not allow changing a function return type
-- through CREATE OR REPLACE. No database object depends on this RPC.
drop function public.begin_delivery_transport(uuid, uuid);

create function public.begin_delivery_transport(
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
  v_now timestamptz;
  v_started_at timestamptz;
  v_recipient_email text;
  v_recipient_confirmed boolean := false;
begin
  if p_job_id is null or p_claim_token is null then
    raise exception 'A job ID and claim token are required.' using errcode = '22023';
  end if;

  -- This first read only discovers the lock keys; it deliberately takes no lock.
  select dl.user_id, dl.kind
  into v_user_id, v_kind
  from public.delivery_ledger dl
  where dl.id = p_job_id;

  if not found or v_user_id is null then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  -- Auth UPDATE/INSERT triggers acquire auth.users before profile. Lock it first
  -- to avoid inversion with those triggers and bind the current confirmed address.
  select nullif(btrim(u.email), ''), u.email_confirmed_at is not null
  into v_recipient_email, v_recipient_confirmed
  from auth.users u
  where u.id = v_user_id
  for share;

  if not found then
    raise exception 'Delivery recipient is unavailable.' using errcode = '42501';
  end if;

  -- Canonical member lock order remains profile -> preference -> ledger.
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

  -- Evaluate lease time only after every required row lock has been acquired.
  v_now := clock_timestamp();
  if v_job.claim_expires_at <= v_now then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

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

  -- Recheck immediately before the state transition in case validation itself
  -- consumed the remaining lease time.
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
      error_code = 'authorization_revoked',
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
    'recipient_email', v_recipient_email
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
