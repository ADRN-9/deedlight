\set ON_ERROR_STOP on

do $provider_event_boundary$
declare
  v_result jsonb;
  v_job_id uuid;
  v_token uuid;
  v_transport_result jsonb;
  v_count integer;
begin
  if has_function_privilege(
       'anon',
       'public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)',
       'EXECUTE'
     )
     or has_function_privilege(
       'authenticated',
       'public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)',
       'EXECUTE'
     )
     or has_table_privilege('anon', 'public.delivery_provider_events', 'SELECT')
     or has_table_privilege('authenticated', 'public.delivery_provider_events', 'SELECT')
     or has_table_privilege('anon', 'public.delivery_recipient_suppressions', 'SELECT')
     or has_table_privilege('authenticated', 'public.delivery_recipient_suppressions', 'SELECT') then
    raise exception 'Browser roles must not access provider event or suppression data.';
  end if;

  if not has_function_privilege(
    'service_role',
    'public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)',
    'EXECUTE'
  ) then
    raise exception 'Service role cannot record verified provider events.';
  end if;

  -- Hard bounce: permanent provider bounce suppresses that member.
  v_result := public.record_resend_provider_event(
    'evt-hard-bounce-001',
    'email.bounced',
    're-hard-001',
    'delivery-current@example.test',
    'hard',
    clock_timestamp()
  );
  if v_result->>'status' <> 'recorded' or v_result->>'suppressed' <> 'true' then
    raise exception 'Hard bounce was not durably suppressed: %.', v_result;
  end if;

  -- Exact replay is idempotent and cannot create another event or suppression.
  v_result := public.record_resend_provider_event(
    'evt-hard-bounce-001',
    'email.bounced',
    're-hard-001',
    'delivery-current@example.test',
    'hard',
    (select occurred_at from public.delivery_provider_events where provider_event_id = 'evt-hard-bounce-001')
  );
  if v_result->>'status' <> 'duplicate' then
    raise exception 'Duplicate provider event was not acknowledged idempotently: %.', v_result;
  end if;

  select count(*) into v_count
  from public.delivery_provider_events
  where provider_event_id = 'evt-hard-bounce-001';
  if v_count <> 1 then
    raise exception 'Duplicate provider event created multiple event rows.';
  end if;

  -- Reusing a signed event ID with different content is an integrity failure.
  begin
    perform public.record_resend_provider_event(
      'evt-hard-bounce-001',
      'email.complained',
      're-different',
      'delivery-current@example.test',
      null,
      clock_timestamp()
    );
    raise exception 'Provider event ID reuse with changed content was accepted.';
  exception when sqlstate '22000' then
    null;
  end;

  -- Soft/transient bounce is recorded but does not permanently suppress.
  v_result := public.record_resend_provider_event(
    'evt-soft-bounce-001',
    'email.bounced',
    're-soft-001',
    'one@example.test',
    'soft',
    clock_timestamp()
  );
  if v_result->>'status' <> 'recorded' or v_result->>'suppressed' <> 'false' then
    raise exception 'Soft bounce must be recorded without permanent suppression: %.', v_result;
  end if;

  if exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000001'
  ) then
    raise exception 'Soft bounce incorrectly created a permanent suppression.';
  end if;

  -- Complaint is a permanent stop for future DeedLight sends to that member.
  v_result := public.record_resend_provider_event(
    'evt-complaint-001',
    'email.complained',
    're-complaint-001',
    'signup-atomic@example.test',
    null,
    clock_timestamp()
  );
  if v_result->>'suppressed' <> 'true' then
    raise exception 'Provider complaint did not create a recipient suppression.';
  end if;

  -- Provider-level suppression is also a permanent stop.
  v_result := public.record_resend_provider_event(
    'evt-provider-suppressed-001',
    'email.suppressed',
    're-suppressed-001',
    'delivery-admin@example.test',
    null,
    clock_timestamp()
  );
  if v_result->>'suppressed' <> 'true' then
    raise exception 'Provider suppression event did not create a recipient suppression.';
  end if;

  -- Delivery and delay telemetry must never clear or create suppressions.
  perform public.record_resend_provider_event(
    'evt-delivered-001',
    'email.delivered',
    're-delivered-001',
    'one@example.test',
    null,
    clock_timestamp()
  );
  perform public.record_resend_provider_event(
    'evt-delayed-001',
    'email.delivery_delayed',
    're-delayed-001',
    'one@example.test',
    null,
    clock_timestamp()
  );

  if exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000001'
  ) then
    raise exception 'Delivery telemetry unexpectedly created a suppression.';
  end if;

  -- Provider-event persistence and suppression are one transaction.
  begin
    perform public.record_resend_provider_event(
      'evt-rollback-001',
      'email.complained',
      're-rollback-001',
      'delivery-admin@example.test',
      null,
      clock_timestamp()
    );
    raise exception 'Force provider-event rollback.';
  exception when others then
    if sqlerrm <> 'Force provider-event rollback.' then
      raise;
    end if;
  end;

  if exists (
    select 1 from public.delivery_provider_events
    where provider_event_id = 'evt-rollback-001'
  ) or exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000007'
  ) then
    raise exception 'Provider event rollback left partial event or suppression state.';
  end if;

  -- The earlier claimed weekly job is reclaimed, then the hard-bounce gate
  -- cancels it before any new provider transport can begin.
  select job_id, claim_token
  into v_job_id, v_token
  from public.claim_delivery_jobs(clock_timestamp() + interval '2 minutes', 100)
  where delivery_key like 'weekly:%'
    and user_id = '00000000-0000-0000-0000-000000000002'
  limit 1;

  if v_job_id is null or v_token is null then
    raise exception 'Suppression transport fixture could not be reclaimed.';
  end if;

  v_transport_result := public.begin_delivery_transport(v_job_id, v_token);
  if v_transport_result->>'outcome' <> 'cancelled' then
    raise exception 'Suppressed recipient unexpectedly began provider transport: %.', v_transport_result;
  end if;

  if not exists (
    select 1 from public.delivery_ledger
    where id = v_job_id
      and state = 'cancelled'
      and error_code = 'provider_recipient_suppressed'
      and claim_token is null
      and claim_expires_at is null
  ) then
    raise exception 'Suppression cancellation did not preserve a safe terminal ledger state.';
  end if;
end;
$provider_event_boundary$;

select jsonb_build_object(
  'provider_event_suppression', 'pass',
  'provider_events', (select count(*) from public.delivery_provider_events),
  'suppressed_recipients', (select count(*) from public.delivery_recipient_suppressions)
) as provider_event_suppression_behavior;
