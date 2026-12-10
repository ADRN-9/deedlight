-- Sample lease time only after the ledger row lock has been acquired.
-- All claim-token transitions fail closed if the lease expires while waiting.

begin;

do $migration_026_preflight$
declare
  v_owner oid;
begin
  if to_regclass('public.delivery_ledger') is null
     or to_regclass('public.delivery_provider_events') is null
     or to_regclass('public.delivery_recipient_suppressions') is null
     or to_regclass('public.delivery_recipient_soft_bounce_cooldowns') is null
     or to_regclass('public.delivery_runtime_control') is null
     or to_regclass('public.delivery_runtime_control_events') is null
     or to_regprocedure('public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)') is null
     or to_regprocedure('public.bind_pending_resend_provider_events()') is null
     or to_regprocedure('public.delivery_is_enabled()') is null
     or to_regprocedure('public.set_delivery_enabled(boolean,text)') is null
     or to_regprocedure('public.get_delivery_switch_audit(integer)') is null
     or to_regprocedure('public.release_delivery_claim(uuid,uuid,boolean)') is null
     or to_regprocedure('public.begin_delivery_transport(uuid,uuid)') is null
     or to_regprocedure('public.authorize_delivery_job(uuid,uuid)') is null
     or to_regprocedure('public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)') is null
     or to_regprocedure('public.mark_delivery_sent(uuid,uuid,text)') is null
     or to_regprocedure('public.mark_delivery_failed(uuid,uuid,text)') is null
     or to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)') is null then
    raise exception 'Migration 026 requires the complete migration 024/025 provider-event, suppression, kill-switch and delivery function state.';
  end if;

  if (select count(*) from public.delivery_runtime_control where singleton_id=true) <> 1
     or exists (
       select 1 from pg_class c
       where c.oid in (to_regclass('public.delivery_runtime_control'),to_regclass('public.delivery_runtime_control_events'))
         and not c.relrowsecurity
     ) then
    raise exception 'Migration 026 found missing singleton or RLS state in migration 025.';
  end if;

  if exists (
    select 1 from (values
      ('claim_token','uuid'),
      ('claim_expires_at','timestamp with time zone'),
      ('attempt_count','integer'),
      ('last_attempt_at','timestamp with time zone'),
      ('next_attempt_at','timestamp with time zone'),
      ('transport_started_at','timestamp with time zone'),
      ('provider_result_id','text')
    ) required(column_name,expected_type)
    where not exists (
      select 1 from pg_attribute a
      where a.attrelid=to_regclass('public.delivery_ledger')
        and a.attname=required.column_name
        and a.attnum>0 and not a.attisdropped
        and format_type(a.atttypid,a.atttypmod)=required.expected_type
    )
  ) then
    raise exception 'Migration 026 found missing or inconsistent delivery-ledger lease and provider-result columns.';
  end if;

  if pg_get_function_result(to_regprocedure('public.authorize_delivery_job(uuid,uuid)')) <> 'boolean'
     or pg_get_function_result(to_regprocedure('public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)')) <> 'boolean'
     or pg_get_function_result(to_regprocedure('public.mark_delivery_sent(uuid,uuid,text)')) <> 'boolean'
     or pg_get_function_result(to_regprocedure('public.mark_delivery_failed(uuid,uuid,text)')) <> 'boolean'
     or pg_get_function_result(to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')) not ilike '%job_id uuid%'
     or pg_get_function_result(to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')) not ilike '%user_id uuid%'
     or pg_get_function_result(to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')) not ilike '%kind text%'
     or pg_get_function_result(to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')) not ilike '%delivery_key text%'
     or pg_get_function_result(to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')) not ilike '%scheduled_for timestamp with time zone%'
     or pg_get_function_result(to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')) not ilike '%claim_token uuid%' then
    raise exception 'Migration 026 found unexpected delivery claim function signatures or return contracts.';
  end if;

  if not exists (
    select 1 from pg_trigger
    where tgrelid=to_regclass('public.delivery_ledger')
      and tgname='delivery_ledger_bind_pending_resend_events'
      and tgfoid=to_regprocedure('public.bind_pending_resend_provider_events()')::oid
      and not tgisinternal and tgenabled<>'D'
  ) then
    raise exception 'Migration 026 requires the migration 024 provider-event binding trigger.';
  end if;

  select proowner into v_owner from pg_proc where oid=to_regprocedure('public.delivery_is_enabled()');
  if exists (
    select 1 from pg_proc p
    where p.oid in (
      to_regprocedure('public.authorize_delivery_job(uuid,uuid)'),
      to_regprocedure('public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)'),
      to_regprocedure('public.mark_delivery_sent(uuid,uuid,text)'),
      to_regprocedure('public.mark_delivery_failed(uuid,uuid,text)'),
      to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)'),
      to_regprocedure('public.begin_delivery_transport(uuid,uuid)'),
      to_regprocedure('public.release_delivery_claim(uuid,uuid,boolean)'),
      to_regprocedure('public.set_delivery_enabled(boolean,text)'),
      to_regprocedure('public.get_delivery_switch_audit(integer)')
    )
    and (not p.prosecdef or p.proowner<>v_owner or not coalesce(p.proconfig,'{}'::text[]) @> array['search_path=public, auth, pg_temp']::text[])
  ) then
    raise exception 'Migration 026 requires consistent SECURITY DEFINER ownership and fixed search paths.';
  end if;

  if not exists (
    select 1 from pg_proc p
    where p.oid=to_regprocedure('public.delivery_is_enabled()')
      and p.prosecdef
      and coalesce(p.proconfig,'{}'::text[]) @> array['search_path=public, pg_temp']::text[]
  ) then
    raise exception 'Migration 026 requires delivery_is_enabled to remain SECURITY DEFINER with its fixed search path.';
  end if;

  if not exists (
    select 1 from pg_proc p
    where p.oid=to_regprocedure('public.delivery_is_enabled()')
      and p.prosecdef
      and coalesce(p.proconfig,'{}'::text[]) @> array['search_path=public, pg_temp']::text[]
  ) then
    raise exception 'Migration 026 requires delivery_is_enabled to remain SECURITY DEFINER with its fixed search path.';
  end if;

  if has_function_privilege('anon','public.authorize_delivery_job(uuid,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.authorize_delivery_job(uuid,uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.authorize_delivery_job(uuid,uuid)','EXECUTE')
     or has_function_privilege('anon','public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)','EXECUTE')
     or has_function_privilege('authenticated','public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)','EXECUTE')
     or not has_function_privilege('service_role','public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)','EXECUTE')
     or has_function_privilege('anon','public.mark_delivery_sent(uuid,uuid,text)','EXECUTE')
     or has_function_privilege('authenticated','public.mark_delivery_sent(uuid,uuid,text)','EXECUTE')
     or not has_function_privilege('service_role','public.mark_delivery_sent(uuid,uuid,text)','EXECUTE')
     or has_function_privilege('anon','public.mark_delivery_failed(uuid,uuid,text)','EXECUTE')
     or has_function_privilege('authenticated','public.mark_delivery_failed(uuid,uuid,text)','EXECUTE')
     or not has_function_privilege('service_role','public.mark_delivery_failed(uuid,uuid,text)','EXECUTE')
     or has_function_privilege('anon','public.claim_delivery_jobs(timestamp with time zone,integer)','EXECUTE')
     or has_function_privilege('authenticated','public.claim_delivery_jobs(timestamp with time zone,integer)','EXECUTE')
     or not has_function_privilege('service_role','public.claim_delivery_jobs(timestamp with time zone,integer)','EXECUTE')
     or has_function_privilege('anon','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or has_function_privilege('anon','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE')
     or has_function_privilege('authenticated','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE')
     or not has_function_privilege('service_role','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE')
     or has_function_privilege('anon','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or not has_function_privilege('authenticated','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or has_function_privilege('service_role','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or has_function_privilege('anon','public.get_delivery_switch_audit(integer)','EXECUTE')
     or not has_function_privilege('authenticated','public.get_delivery_switch_audit(integer)','EXECUTE')
     or has_function_privilege('service_role','public.get_delivery_switch_audit(integer)','EXECUTE')
     or has_function_privilege('anon','public.delivery_is_enabled()','EXECUTE')
     or has_function_privilege('authenticated','public.delivery_is_enabled()','EXECUTE')
     or not has_function_privilege('service_role','public.delivery_is_enabled()','EXECUTE') then
    raise exception 'Migration 026 requires service-role-only claim transition privileges.';
  end if;

  if pg_get_functiondef(to_regprocedure('public.begin_delivery_transport(uuid,uuid)')) not ilike '%for share%'
     or pg_get_functiondef(to_regprocedure('public.begin_delivery_transport(uuid,uuid)')) not ilike '%delivery_runtime_control%'
     or pg_get_functiondef(to_regprocedure('public.begin_delivery_transport(uuid,uuid)')) not ilike '%transport_started_previously%' then
    raise exception 'Migration 026 requires switch-serialized transport authorization and the stable response contract.';
  end if;
end;
$migration_026_preflight$;

create or replace function public.authorize_delivery_job(
  p_job_id uuid,
  p_claim_token uuid
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_job public.delivery_ledger%rowtype;
  v_authorized boolean := false;
  v_now timestamptz;
begin
  if p_job_id is null or p_claim_token is null then
    raise exception 'A job ID and claim token are required.' using errcode = '22023';
  end if;

  select * into v_job
  from public.delivery_ledger dl
  where dl.id = p_job_id
  for update;

  v_now := clock_timestamp();

  if not found
     or v_job.state <> 'claimed'
     or v_job.claim_token is distinct from p_claim_token
     or v_job.claim_expires_at is null
     or v_job.claim_expires_at <= v_now then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  if v_job.kind = 'daily_reminder' then
    select exists (
      select 1
      from public.daily_reminder_preferences drp
      join public.profiles p
        on p.user_id = drp.user_id
       and p.is_suspended = false
      join pg_catalog.pg_timezone_names tz
        on tz.name = drp.timezone
      where drp.user_id = v_job.user_id
        and drp.daily_enabled = true
        and v_job.delivery_key =
          'daily:' || timezone(drp.timezone, v_job.scheduled_for)::date::text
        and v_job.scheduled_for = (
          (
            timezone(drp.timezone, v_job.scheduled_for)::date
            + drp.reminder_time
          ) at time zone drp.timezone
        )
    ) into v_authorized;
  elsif v_job.kind = 'weekly_newsletter' then
    select exists (
      select 1
      from public.newsletter_preferences np
      join public.profiles p
        on p.user_id = np.user_id
       and p.is_suspended = false
      join auth.users u
        on u.id = np.user_id
       and u.email_confirmed_at is not null
       and nullif(btrim(u.email), '') is not null
      join public.weekly_goodness_features f
        on v_job.delivery_key = 'weekly:' || f.week_start::text
      where np.user_id = v_job.user_id
        and np.weekly_enabled = true
        and np.consented_at is not null
    ) into v_authorized;
  else
    raise exception 'Unsupported delivery kind.' using errcode = '22023';
  end if;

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
      and claim_token = p_claim_token
      and claim_expires_at > v_now;

    if not found then
      raise exception 'Delivery claim is not authorized.' using errcode = '42501';
    end if;

    return false;
  end if;

  return true;
end;
$$;

revoke all privileges
on function public.authorize_delivery_job(uuid, uuid)
from public, anon, authenticated;
grant execute
on function public.authorize_delivery_job(uuid, uuid)
to service_role;

create or replace function public.retry_delivery_job(
  p_job_id uuid,
  p_claim_token uuid,
  p_retry_at timestamptz,
  p_error_code text
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_job public.delivery_ledger%rowtype;
  v_error_code text := btrim(coalesce(p_error_code, ''));
  v_now timestamptz;
begin
  if p_job_id is null or p_claim_token is null or p_retry_at is null then
    raise exception 'A job ID, claim token, and retry time are required.' using errcode = '22023';
  end if;

  if char_length(v_error_code) < 1 or char_length(v_error_code) > 100 then
    raise exception 'A bounded error code is required.' using errcode = '22023';
  end if;

  select * into v_job
  from public.delivery_ledger dl
  where dl.id = p_job_id
  for update;

  v_now := clock_timestamp();

  if p_retry_at <= v_now
     or p_retry_at > v_now + interval '24 hours' then
    raise exception 'Retry time must be within the next 24 hours.' using errcode = '22023';
  end if;

  if not found
     or v_job.state <> 'claimed'
     or v_job.claim_token is distinct from p_claim_token
     or v_job.claim_expires_at is null
     or v_job.claim_expires_at <= v_now then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  if v_job.attempt_count >= 5 then
    update public.delivery_ledger
    set
      state = 'failed',
      failed_at = v_now,
      claim_token = null,
      claim_expires_at = null,
      next_attempt_at = null,
      error_code = 'retry_exhausted',
      updated_at = v_now
    where id = v_job.id
      and state = 'claimed'
      and claim_token = p_claim_token
      and claim_expires_at > v_now;

    if not found then
      raise exception 'Delivery claim is not authorized.' using errcode = '42501';
    end if;
    return false;
  end if;

  update public.delivery_ledger
  set
    state = 'queued',
    claim_token = null,
    claim_expires_at = null,
    next_attempt_at = p_retry_at,
    error_code = v_error_code,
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
on function public.retry_delivery_job(uuid, uuid, timestamptz, text)
from public, anon, authenticated;
grant execute
on function public.retry_delivery_job(uuid, uuid, timestamptz, text)
to service_role;

create or replace function public.mark_delivery_sent(
  p_job_id uuid,
  p_claim_token uuid,
  p_provider_result_id text default null
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_job public.delivery_ledger%rowtype;
  v_now timestamptz;
  v_provider_result_id text := nullif(btrim(p_provider_result_id), '');
begin
  if p_job_id is null or p_claim_token is null then
    raise exception 'A job ID and claim token are required.' using errcode = '22023';
  end if;
  if v_provider_result_id is not null and char_length(v_provider_result_id) > 255 then
    raise exception 'Provider result identifier is too long.' using errcode = '22023';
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
    state = 'sent',
    sent_at = v_now,
    claim_token = null,
    claim_expires_at = null,
    next_attempt_at = null,
    provider_result_id = v_provider_result_id,
    error_code = null,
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
on function public.mark_delivery_sent(uuid, uuid, text)
from public, anon, authenticated;
grant execute
on function public.mark_delivery_sent(uuid, uuid, text)
to service_role;

create or replace function public.mark_delivery_failed(
  p_job_id uuid,
  p_claim_token uuid,
  p_error_code text
)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_job public.delivery_ledger%rowtype;
  v_error_code text := btrim(coalesce(p_error_code, ''));
  v_now timestamptz;
begin
  if p_job_id is null or p_claim_token is null then
    raise exception 'A job ID and claim token are required.' using errcode = '22023';
  end if;
  if char_length(v_error_code) < 1 or char_length(v_error_code) > 100 then
    raise exception 'A bounded error code is required.' using errcode = '22023';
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
    state = 'failed',
    failed_at = v_now,
    claim_token = null,
    claim_expires_at = null,
    next_attempt_at = null,
    error_code = v_error_code,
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
on function public.mark_delivery_failed(uuid, uuid, text)
from public, anon, authenticated;
grant execute
on function public.mark_delivery_failed(uuid, uuid, text)
to service_role;

create or replace function public.claim_delivery_jobs(
  p_now timestamptz default now(),
  p_limit integer default 100
)
returns table (
  job_id uuid,
  user_id uuid,
  kind text,
  delivery_key text,
  scheduled_for timestamptz,
  claim_token uuid
)
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
begin
  if p_now is null then
    raise exception 'A claim timestamp is required.' using errcode = '22023';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 1000 then
    raise exception 'p_limit must be between 1 and 1000.' using errcode = '22023';
  end if;

  update public.delivery_ledger dl
  set
    state = 'failed',
    failed_at = clock_timestamp(),
    claim_token = null,
    claim_expires_at = null,
    next_attempt_at = null,
    error_code = 'retry_exhausted',
    updated_at = clock_timestamp()
  where dl.state = 'claimed'
    and dl.claim_expires_at is not null
    and dl.claim_expires_at <= clock_timestamp()
    and dl.attempt_count >= 5;

  return query
  with picked as (
    select dl.id
    from public.delivery_ledger dl
    where (
        dl.state = 'queued'
        and coalesce(dl.next_attempt_at, dl.scheduled_for) <= p_now
        and dl.attempt_count < 5
      )
      or (
        dl.state = 'claimed'
        and dl.claim_expires_at is not null
        and dl.claim_expires_at <= clock_timestamp()
        and dl.attempt_count < 5
      )
    order by
      coalesce(dl.next_attempt_at, dl.scheduled_for),
      dl.created_at,
      dl.id
    for update skip locked
    limit p_limit
  ), claimed as (
    update public.delivery_ledger dl
    set
      state = 'claimed',
      claim_token = gen_random_uuid(),
      claimed_at = claim_now.locked_at,
      claim_expires_at = claim_now.locked_at + interval '5 minutes',
      attempt_count = dl.attempt_count + 1,
      last_attempt_at = claim_now.locked_at,
      next_attempt_at = null,
      error_code = null,
      updated_at = claim_now.locked_at
    from picked
    cross join lateral (select clock_timestamp() as locked_at) claim_now
    where dl.id = picked.id
    returning
      dl.id,
      dl.user_id,
      dl.kind,
      dl.delivery_key,
      dl.scheduled_for,
      dl.claim_token
  )
  select
    claimed.id,
    claimed.user_id,
    claimed.kind,
    claimed.delivery_key,
    claimed.scheduled_for,
    claimed.claim_token
  from claimed;
end;
$$;

revoke all privileges
on function public.claim_delivery_jobs(timestamptz, integer)
from public, anon, authenticated;
grant execute
on function public.claim_delivery_jobs(timestamptz, integer)
to service_role;

notify pgrst, 'reload schema';

commit;
