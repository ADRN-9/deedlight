\set ON_ERROR_STOP on
\ir test-disposable-database-preflight.sql

begin;

insert into auth.users (id, email, email_confirmed_at, raw_user_meta_data)
values (
  '00000000-0000-0000-0000-000000000008',
  'provider-complaint@example.test',
  clock_timestamp(),
  '{}'::jsonb
)
on conflict (id) do nothing;

do $provider_event_recovery_privileges$
begin
  if has_function_privilege('anon', 'public.record_resend_provider_event_correlated(text,text,text,text,text,timestamptz,uuid)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.record_resend_provider_event_correlated(text,text,text,text,text,timestamptz,uuid)', 'EXECUTE')
     or not has_function_privilege('service_role', 'public.record_resend_provider_event_correlated(text,text,text,text,text,timestamptz,uuid)', 'EXECUTE') then
    raise exception 'Correlated provider event RPC must be service-role only.';
  end if;
end;
$provider_event_recovery_privileges$;


-- This helper is independently executable after the disposable schema
-- migrations; the auth-user fixture uses the normal signup/profile trigger.

do $provider_event_recovery$
declare
  v_user_id constant uuid := '00000000-0000-0000-0000-000000000008';
  v_week_start date := date_trunc('week', timezone('UTC', clock_timestamp()))::date;
  v_previous_week date := date_trunc('week', timezone('UTC', clock_timestamp()))::date - 7;
  v_old_enabled boolean;
  v_complaint_job uuid;
  v_bounce_job uuid;
  v_late_job uuid;
  v_complaint_token uuid;
  v_bounce_token uuid;
  v_reclaimed_token uuid;
  v_claim record;
  v_result jsonb;
  v_unbound_rejected boolean := false;
  v_complaint_at timestamptz := clock_timestamp();
  v_bounce_at timestamptz;
begin
  if not exists (select 1 from public.profiles where user_id = v_user_id) then
    raise exception 'Provider recovery member fixture is missing.';
  end if;

  insert into public.newsletter_preferences (
    user_id, weekly_enabled, consented_at, unsubscribed_at, consent_source
  )
  values (v_user_id, true, clock_timestamp(), null, 'settings')
  on conflict (user_id) do update set
    weekly_enabled = true,
    consented_at = coalesce(public.newsletter_preferences.consented_at, clock_timestamp()),
    unsubscribed_at = null,
    consent_source = 'settings';

  insert into public.weekly_goodness_features (week_start)
  values (v_week_start), (v_previous_week)
  on conflict (week_start) do nothing;

  insert into public.delivery_ledger (user_id, kind, delivery_key, scheduled_for)
  values
    (v_user_id, 'weekly_newsletter', 'weekly:' || v_week_start::text, clock_timestamp() - interval '1 minute')
  returning id into v_complaint_job;

  insert into public.delivery_ledger (user_id, kind, delivery_key, scheduled_for)
  values
    (v_user_id, 'weekly_newsletter', 'weekly:' || v_previous_week::text, clock_timestamp() - interval '2 minutes')
  returning id into v_bounce_job;

  insert into public.delivery_ledger (
    user_id, kind, delivery_key, scheduled_for, provider_result_id, state, sent_at
  )
  values (
    v_user_id, 'weekly_newsletter', 'weekly:tagged-late-2027-01-25',
    '2000-01-01T00:00:00Z', 're-tagged-late-001', 'sent', clock_timestamp()
  )
  returning id into v_late_job;

  for v_claim in
    select c.job_id, c.claim_token
    from public.claim_delivery_jobs(clock_timestamp(), 1000) c
    where c.job_id in (v_complaint_job, v_bounce_job)
  loop
    if v_claim.job_id = v_complaint_job then
      v_complaint_token := v_claim.claim_token;
    elsif v_claim.job_id = v_bounce_job then
      v_bounce_token := v_claim.claim_token;
    end if;
  end loop;

  if v_complaint_token is null or v_bounce_token is null then
    raise exception 'Expired-claim recovery fixtures could not be claimed.';
  end if;

  -- Empty and null provider IDs must be rejected before any sent-state change.
  begin
    perform public.mark_delivery_sent(v_complaint_job, v_complaint_token, null);
    raise exception 'mark_delivery_sent unexpectedly accepted a null provider ID.';
  exception when invalid_parameter_value then
    null;
  end;

  begin
    perform public.mark_delivery_sent(v_complaint_job, v_complaint_token, '   ');
    raise exception 'mark_delivery_sent unexpectedly accepted an empty provider ID.';
  exception when invalid_parameter_value then
    null;
  end;

  update public.delivery_ledger
  set claim_expires_at = clock_timestamp() - interval '1 second'
  where id in (v_complaint_job, v_bounce_job);

  -- Simulate provider success followed by an expired-lease sent-state failure.
  begin
    perform public.mark_delivery_sent(v_complaint_job, v_complaint_token, 're-tagged-complaint-001');
    raise exception 'Expired mark_delivery_sent unexpectedly succeeded.';
  exception when insufficient_privilege then
    null;
  end;

  select enabled into v_old_enabled
  from public.delivery_runtime_control
  where singleton_id = true;

  -- Inbound provider complaints and bounces must still be processed while
  -- outbound delivery is disabled.
  update public.delivery_runtime_control
  set enabled = false, updated_at = clock_timestamp()
  where singleton_id = true;

  if public.delivery_is_enabled() is not false then
    raise exception 'Outbound delivery was not disabled during inbound event recovery.';
  end if;

  v_result := public.record_resend_provider_event_correlated(
    'evt-tagged-complaint-001',
    'email.complained',
    're-tagged-complaint-001',
    'one@example.test',
    null,
    v_complaint_at,
    v_complaint_job
  );

  if v_result->>'bound' is distinct from 'true'
     or v_result->>'suppressed' is distinct from 'true'
     or not exists (
       select 1 from public.delivery_provider_events
       where provider_event_id = 'evt-tagged-complaint-001'
         and delivery_ledger_id = v_complaint_job
         and recipient_user_id = v_user_id
     )
     or not exists (
       select 1 from public.delivery_recipient_suppressions
       where user_id = v_user_id and reason = 'complaint'
     )
     or exists (
       select 1 from public.delivery_ledger
       where id in (v_complaint_job, v_bounce_job)
         and provider_result_id is not null
     )
     or exists (
       select 1 from public.delivery_recipient_suppressions
       where user_id = '00000000-0000-0000-0000-000000000001'
     ) then
    raise exception 'Tagged complaint did not bind and suppress its ledger member while outbound delivery was disabled: %.', v_result;
  end if;

  -- Exact event replay remains idempotent after tag-based binding.
  v_result := public.record_resend_provider_event_correlated(
    'evt-tagged-complaint-001',
    'email.complained',
    're-tagged-complaint-001',
    'one@example.test',
    null,
    v_complaint_at,
    v_complaint_job
  );

  if v_result->>'status' is distinct from 'duplicate'
     or v_result->>'bound' is distinct from 'true'
     or (select count(*) from public.delivery_provider_events
         where provider_event_id = 'evt-tagged-complaint-001') <> 1 then
    raise exception 'Tagged complaint replay was not deduplicated: %.', v_result;
  end if;

  v_bounce_at := clock_timestamp();
  v_result := public.record_resend_provider_event_correlated(
    'evt-tagged-hard-bounce-001',
    'email.bounced',
    're-tagged-hard-bounce-001',
    'one@example.test',
    'hard',
    v_bounce_at,
    v_bounce_job
  );

  if v_result->>'bound' is distinct from 'true'
     or v_result->>'suppressed' is distinct from 'true'
     or not exists (
       select 1 from public.delivery_provider_events
       where provider_event_id = 'evt-tagged-hard-bounce-001'
         and delivery_ledger_id = v_bounce_job
         and recipient_user_id = v_user_id
     )
     or not exists (
       select 1 from public.delivery_recipient_suppressions
       where user_id = v_user_id and reason = 'hard_bounce'
     ) then
    raise exception 'Tagged hard bounce was not reconciled to its ledger member: %.', v_result;
  end if;

  -- A late webhook after provider-result persistence still resolves through
  -- the same signed ledger tag and the exact provider message ID.
  v_result := public.record_resend_provider_event_correlated(
    'evt-tagged-late-delivered-001',
    'email.delivered',
    're-tagged-late-001',
    'one@example.test',
    null,
    clock_timestamp(),
    v_late_job
  );

  if v_result->>'bound' is distinct from 'true'
     or not exists (
       select 1 from public.delivery_provider_events
       where provider_event_id = 'evt-tagged-late-delivered-001'
         and delivery_ledger_id = v_late_job
         and recipient_user_id = v_user_id
     ) then
    raise exception 'Late tagged provider event did not bind to its persisted ledger message: %.', v_result;
  end if;

  -- A suppression-critical legacy event without a ledger tag or provider-ID
  -- match must not be acknowledged as a durable unbound event.
  begin
    perform public.record_resend_provider_event_correlated(
      'evt-untagged-unbound-complaint-001',
      'email.complained',
      're-unmatched-provider-message-001',
      'one@example.test',
      null,
      clock_timestamp(),
      null
    );
    raise exception 'An unbound complaint was unexpectedly accepted.';
  exception when object_not_in_prerequisite_state then
    v_unbound_rejected := true;
  end;

  if not v_unbound_rejected
     or exists (
       select 1 from public.delivery_provider_events
       where provider_event_id = 'evt-untagged-unbound-complaint-001'
     ) then
    raise exception 'Unbound complaint was acknowledged or persisted without a ledger identity.';
  end if;

  -- Reclaim the expired complaint claim. Suppression must cancel it before
  -- any later provider invocation.
  update public.delivery_runtime_control
  set enabled = true, updated_at = clock_timestamp()
  where singleton_id = true;

  select c.claim_token into v_reclaimed_token
  from public.claim_delivery_jobs(clock_timestamp(), 1000) c
  where c.job_id = v_complaint_job;

  if v_reclaimed_token is null then
    raise exception 'Expired complaint claim was not recovered.';
  end if;

  v_result := public.begin_delivery_transport(v_complaint_job, v_reclaimed_token);
  if v_result->>'outcome' is distinct from 'cancelled'
     or not exists (
       select 1 from public.delivery_ledger
       where id = v_complaint_job
         and state = 'cancelled'
         and error_code = 'provider_recipient_suppressed'
         and claim_token is null
         and claim_expires_at is null
     ) then
    raise exception 'Reconciled complaint did not stop the recovered terminal claim: %.', v_result;
  end if;

  update public.delivery_runtime_control
  set enabled = coalesce(v_old_enabled, false), updated_at = clock_timestamp()
  where singleton_id = true;
end;
$provider_event_recovery$;

select jsonb_build_object(
  'provider_event_recovery', 'pass',
  'expired_complaint_job', (
    select dl.state
    from public.delivery_ledger dl
    join public.delivery_provider_events e on e.delivery_ledger_id = dl.id
    where e.provider_event_id = 'evt-tagged-complaint-001'
  ),
  'tagged_events', (
    select count(*) from public.delivery_provider_events
    where provider_event_id in (
      'evt-tagged-complaint-001',
      'evt-tagged-hard-bounce-001',
      'evt-tagged-late-delivered-001'
    )
  )
) as provider_event_recovery_behavior;

rollback;
