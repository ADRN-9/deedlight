-- Bind provider events to the exact DeedLight delivery using signed Resend tags.
-- Also serialize final dispatch authorization against the durable global switch.

begin;

create or replace function public.delivery_is_enabled()
returns boolean
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_enabled boolean;
begin
  -- The shared row lock is held until the caller's transaction commits.
  -- set_delivery_enabled() takes FOR UPDATE on this same singleton row.
  select c.enabled
  into v_enabled
  from public.delivery_runtime_control c
  where c.singleton_id = true
  for share;

  return coalesce(v_enabled, false);
end;
$$;

revoke all privileges
on function public.delivery_is_enabled()
from public, anon, authenticated, service_role;
grant execute on function public.delivery_is_enabled() to service_role;

create or replace function public.apply_resend_provider_event_effects(p_event_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_event public.delivery_provider_events%rowtype;
  v_user_id uuid;
  v_reason text;
  v_soft_count integer;
  v_window_start timestamptz;
  v_now timestamptz;
begin
  select e.* into v_event
  from public.delivery_provider_events e
  where e.id = p_event_id
  for update;

  if not found or v_event.delivery_ledger_id is null then
    return false;
  end if;

  -- A signed provider tag may bind the event before mark_delivery_sent can
  -- persist provider_result_id. A non-null conflicting ID is never accepted.
  select dl.user_id into v_user_id
  from public.delivery_ledger dl
  where dl.id = v_event.delivery_ledger_id
    and (
      dl.provider_result_id is null
      or dl.provider_result_id = v_event.provider_email_id
    );

  if not found or v_user_id is null then
    return false;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user_id::text, 0));
  v_now := clock_timestamp();

  update public.delivery_provider_events
  set recipient_user_id = v_user_id
  where id = p_event_id
    and recipient_user_id is distinct from v_user_id;

  v_reason := case
    when v_event.event_type = 'email.bounced' and v_event.bounce_class = 'hard'
      then 'hard_bounce'
    when v_event.event_type = 'email.complained'
      then 'complaint'
    when v_event.event_type = 'email.suppressed'
      then 'provider_suppression'
    else null
  end;

  if v_reason is not null then
    insert into public.delivery_recipient_suppressions (
      user_id, reason, source_event_id, first_suppressed_at, last_suppressed_at
    )
    values (v_user_id, v_reason, p_event_id, v_event.occurred_at, v_event.occurred_at)
    on conflict (user_id)
    do update set
      reason = case
        when excluded.last_suppressed_at >= public.delivery_recipient_suppressions.last_suppressed_at
          then excluded.reason
        else public.delivery_recipient_suppressions.reason
      end,
      source_event_id = case
        when excluded.last_suppressed_at >= public.delivery_recipient_suppressions.last_suppressed_at
          then excluded.source_event_id
        else public.delivery_recipient_suppressions.source_event_id
      end,
      first_suppressed_at = least(
        public.delivery_recipient_suppressions.first_suppressed_at,
        excluded.first_suppressed_at
      ),
      last_suppressed_at = greatest(
        public.delivery_recipient_suppressions.last_suppressed_at,
        excluded.last_suppressed_at
      );
    return true;
  end if;

  if v_event.event_type = 'email.bounced' and v_event.bounce_class = 'soft' then
    select count(*)::integer, min(e.occurred_at)
    into v_soft_count, v_window_start
    from public.delivery_provider_events e
    where e.recipient_user_id = v_user_id
      and e.event_type = 'email.bounced'
      and e.bounce_class = 'soft'
      and e.occurred_at >= v_now - interval '7 days'
      and e.occurred_at <= v_now;

    if v_event.occurred_at <= v_now and v_soft_count >= 3 then
      insert into public.delivery_recipient_soft_bounce_cooldowns (
        user_id, soft_bounce_count, window_started_at, last_bounce_at, cooldown_until
      )
      values (
        v_user_id, v_soft_count, coalesce(v_window_start, v_now),
        least(v_event.occurred_at, v_now), v_now + interval '24 hours'
      )
      on conflict (user_id)
      do update set
        soft_bounce_count = excluded.soft_bounce_count,
        window_started_at = excluded.window_started_at,
        last_bounce_at = greatest(
          public.delivery_recipient_soft_bounce_cooldowns.last_bounce_at,
          least(excluded.last_bounce_at, v_now)
        ),
        cooldown_until = greatest(
          public.delivery_recipient_soft_bounce_cooldowns.cooldown_until,
          excluded.cooldown_until
        );
      return true;
    end if;
  end if;

  return false;
end;
$$;

revoke all privileges
on function public.apply_resend_provider_event_effects(uuid)
from public, anon, authenticated, service_role;

create or replace function public.record_resend_provider_event(
  p_provider_event_id text,
  p_event_type text,
  p_provider_email_id text,
  p_recipient_email text,
  p_bounce_class text,
  p_occurred_at timestamptz
)
returns jsonb
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_event_id uuid;
  v_delivery_ledger_id uuid;
  v_user_id uuid;
  v_email text := lower(btrim(coalesce(p_recipient_email, '')));
  v_existing public.delivery_provider_events%rowtype;
  v_inserted boolean := false;
  v_suppressed boolean := false;
begin
  if p_provider_event_id is null
     or char_length(p_provider_event_id) not between 1 and 255
     or p_provider_event_id ~ '[[:cntrl:]]'
     or p_event_type not in (
       'email.bounced',
       'email.complained',
       'email.delivered',
       'email.delivery_delayed',
       'email.suppressed'
     )
     or p_provider_email_id is null
     or char_length(p_provider_email_id) not between 1 and 255
     or p_provider_email_id ~ '[[:cntrl:]]'
     or char_length(v_email) not between 3 and 320
     or position('@' in v_email) < 2
     or position('@' in substring(v_email from position('@' in v_email) + 1)) > 0
     or p_occurred_at is null then
    raise exception 'Provider event fields are invalid.' using errcode = '22023';
  end if;

  if (p_event_type = 'email.bounced' and (p_bounce_class is null or p_bounce_class not in ('hard', 'soft')))
     or (p_event_type <> 'email.bounced' and p_bounce_class is not null) then
    raise exception 'Provider bounce classification is invalid.' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('resend-email:' || p_provider_email_id, 0));

  select dl.id, dl.user_id
  into v_delivery_ledger_id, v_user_id
  from public.delivery_ledger dl
  where dl.provider_result_id = p_provider_email_id;

  if v_user_id is not null then
    perform pg_advisory_xact_lock(hashtextextended(v_user_id::text, 0));
  end if;

  insert into public.delivery_provider_events (
    provider_event_id,
    event_type,
    provider_email_id,
    delivery_ledger_id,
    recipient_user_id,
    bounce_class,
    occurred_at
  )
  values (
    p_provider_event_id,
    p_event_type,
    p_provider_email_id,
    v_delivery_ledger_id,
    v_user_id,
    p_bounce_class,
    p_occurred_at
  )
  on conflict (provider_event_id) do nothing
  returning id into v_event_id;

  v_inserted := found;

  if not v_inserted then
    select * into v_existing
    from public.delivery_provider_events
    where provider_event_id = p_provider_event_id;

    if not found
       or v_existing.event_type is distinct from p_event_type
       or v_existing.provider_email_id is distinct from p_provider_email_id
       or v_existing.bounce_class is distinct from p_bounce_class
       or (
         v_delivery_ledger_id is not null
         and v_existing.delivery_ledger_id is distinct from v_delivery_ledger_id
       )
       or v_existing.occurred_at is distinct from p_occurred_at then
      raise exception 'Provider event ID was reused with different content.'
        using errcode = '22000';
    end if;

    return jsonb_build_object(
      'status', 'duplicate',
      'bound', v_existing.delivery_ledger_id is not null,
      'suppressed', false
    );
  end if;

  if v_event_id is not null and v_delivery_ledger_id is not null then
    v_suppressed := public.apply_resend_provider_event_effects(v_event_id);
  end if;

  return jsonb_build_object(
    'status', 'recorded',
    'bound', v_delivery_ledger_id is not null,
    'suppressed', v_suppressed
  );
end;
$$;

revoke all privileges
on function public.record_resend_provider_event(text,text,text,text,text,timestamptz)
from public, anon, authenticated, service_role;
grant execute
on function public.record_resend_provider_event(text,text,text,text,text,timestamptz)
to service_role;

create function public.record_resend_provider_event_correlated(
  p_provider_event_id text,
  p_event_type text,
  p_provider_email_id text,
  p_recipient_email text,
  p_bounce_class text,
  p_occurred_at timestamptz,
  p_delivery_ledger_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_result jsonb;
  v_event public.delivery_provider_events%rowtype;
  v_user_id uuid;
  v_ledger_provider_id text;
  v_provider_ledger_id uuid;
  v_suppressed boolean := false;
begin
  -- Legacy events without the signed ledger tag retain provider-ID-only
  -- correlation. Recipient email is validated but never used for identity.
  if p_delivery_ledger_id is null then
    v_result := public.record_resend_provider_event(
      p_provider_event_id,
      p_event_type,
      p_provider_email_id,
      p_recipient_email,
      p_bounce_class,
      p_occurred_at
    );

    if (
      p_event_type = 'email.complained'
      or (p_event_type = 'email.bounced' and p_bounce_class = 'hard')
      or p_event_type = 'email.suppressed'
    ) and coalesce((v_result->>'bound')::boolean, false) is false then
      raise exception 'Suppression-critical provider event could not be bound to a delivery.'
        using errcode = '55000';
    end if;

    return v_result;
  end if;

  v_result := public.record_resend_provider_event(
    p_provider_event_id,
    p_event_type,
    p_provider_email_id,
    p_recipient_email,
    p_bounce_class,
    p_occurred_at
  );
  v_suppressed := coalesce((v_result->>'suppressed')::boolean, false);

  select e.* into v_event
  from public.delivery_provider_events e
  where e.provider_event_id = p_provider_event_id
  for update;

  if not found then
    raise exception 'Provider event persistence did not return a durable event.'
      using errcode = '55000';
  end if;

  select dl.user_id, dl.provider_result_id
  into v_user_id, v_ledger_provider_id
  from public.delivery_ledger dl
  where dl.id = p_delivery_ledger_id;

  if not found then
    raise exception 'Provider ledger tag does not identify a retained delivery ledger row.'
      using errcode = '55000';
  end if;

  if v_ledger_provider_id is not null
     and v_ledger_provider_id is distinct from p_provider_email_id then
    raise exception 'Provider ledger tag conflicts with the ledger message ID.'
      using errcode = '22000';
  end if;

  select dl.id into v_provider_ledger_id
  from public.delivery_ledger dl
  where dl.provider_result_id = p_provider_email_id;

  if v_provider_ledger_id is not null
     and v_provider_ledger_id is distinct from p_delivery_ledger_id then
    raise exception 'Provider message ID is already bound to another delivery.'
      using errcode = '22000';
  end if;

  if v_event.delivery_ledger_id is not null
     and v_event.delivery_ledger_id is distinct from p_delivery_ledger_id then
    raise exception 'Provider event is already bound to another delivery.'
      using errcode = '22000';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user_id::text, 0));

  if v_event.delivery_ledger_id is null then
    update public.delivery_provider_events
    set delivery_ledger_id = p_delivery_ledger_id,
        recipient_user_id = v_user_id
    where id = v_event.id
      and delivery_ledger_id is null;

    if not found then
      raise exception 'Provider event correlation changed concurrently.'
        using errcode = '40001';
    end if;

    v_suppressed := public.apply_resend_provider_event_effects(v_event.id);
  end if;

  return jsonb_build_object(
    'status', v_result->>'status',
    'bound', true,
    'suppressed', v_suppressed
  );
end;
$$;

revoke all privileges
on function public.record_resend_provider_event_correlated(text,text,text,text,text,timestamptz,uuid)
from public, anon, authenticated, service_role;
grant execute
on function public.record_resend_provider_event_correlated(text,text,text,text,text,timestamptz,uuid)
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
  if v_provider_result_id is null
     or char_length(v_provider_result_id) > 255
     or v_provider_result_id ~ '[[:cntrl:]]' then
    raise exception 'A non-empty provider result identifier is required.' using errcode = '22023';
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

notify pgrst, 'reload schema';

commit;
