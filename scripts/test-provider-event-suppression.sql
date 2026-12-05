\set ON_ERROR_STOP on

do $provider_event_privileges$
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
end;
$provider_event_privileges$;

-- Create a dedicated claimed-delivery fixture so this suite does not suppress
-- the member identity reused by the independent lock-order tests.
update auth.users
set email_confirmed_at = clock_timestamp()
where id = '00000000-0000-0000-0000-000000000006';

insert into auth.users (id, email, email_confirmed_at, raw_user_meta_data)
values (
  '00000000-0000-0000-0000-000000000008',
  'provider-complaint@example.test',
  clock_timestamp(),
  '{}'::jsonb
);

insert into public.delivery_ledger (user_id, kind, delivery_key, scheduled_for)
values (
  '00000000-0000-0000-0000-000000000006',
  'weekly_newsletter',
  'weekly:' || date_trunc('week', timezone('UTC', clock_timestamp()))::date::text,
  clock_timestamp() - interval '1 minute'
);

set role service_role;
do $provider_event_behavior$
declare
  v_result jsonb;
  v_job_id uuid;
  v_token uuid;
  v_transport_result jsonb;
  v_occurred_at timestamptz := clock_timestamp();
begin
  -- Hard bounce: permanent provider bounce suppresses that member.
  v_result := public.record_resend_provider_event(
    'evt-hard-bounce-001',
    'email.bounced',
    're-hard-001',
    'signup-atomic@example.test',
    'hard',
    v_occurred_at
  );
  if v_result->>'status' <> 'recorded' or v_result->>'suppressed' <> 'true' then
    raise exception 'Hard bounce was not durably suppressed: %.', v_result;
  end if;

  v_result := public.record_resend_provider_event(
    'evt-hard-bounce-001',
    'email.bounced',
    're-hard-001',
    'signup-atomic@example.test',
    'hard',
    v_occurred_at
  );
  if v_result->>'status' <> 'duplicate' then
    raise exception 'Duplicate provider event was not acknowledged idempotently: %.', v_result;
  end if;

  begin
    perform public.record_resend_provider_event(
      'evt-hard-bounce-001',
      'email.complained',
      're-different',
      'delivery-current@example.test',
      null,
      v_occurred_at
    );
    raise exception 'Provider event ID reuse with changed content was accepted.';
  exception when sqlstate '22000' then
    null;
  end;

  -- Replaying the same provider ID with a different recipient is not an idempotent duplicate.
  begin
    perform public.record_resend_provider_event(
      'evt-hard-bounce-001',
      'email.bounced',
      're-hard-001',
      'delivery-current@example.test',
      'hard',
      v_occurred_at
    );
    raise exception 'Provider event ID reuse with a different recipient was accepted.';
  exception when sqlstate '22000' then
    null;
  end;

  -- A later delivered event must never clear an earlier hard-bounce suppression.
  v_result := public.record_resend_provider_event(
    'evt-delivered-after-hard-001',
    'email.delivered',
    're-delivered-after-hard-001',
    'signup-atomic@example.test',
    null,
    v_occurred_at + interval '1 minute'
  );
  if v_result->>'suppressed' <> 'false' then
    raise exception 'Out-of-order delivery telemetry unexpectedly changed the event classification.';
  end if;

  -- Missing bounce class and unsupported event types are rejected.
  begin
    perform public.record_resend_provider_event(
      'evt-invalid-bounce-001',
      'email.bounced',
      're-invalid-bounce',
      'one@example.test',
      null,
      v_occurred_at
    );
    raise exception 'Unclassified bounce was accepted.';
  exception when sqlstate '22023' then
    null;
  end;

  begin
    perform public.record_resend_provider_event(
      'evt-unsupported-001',
      'email.opened',
      're-unsupported',
      'one@example.test',
      null,
      v_occurred_at
    );
    raise exception 'Unsupported provider event was accepted by the persistence RPC.';
  exception when sqlstate '22023' then
    null;
  end;

  -- Soft/transient bounce is recorded but does not permanently suppress.
  v_result := public.record_resend_provider_event(
    'evt-soft-bounce-001',
    'email.bounced',
    're-soft-001',
    'one@example.test',
    'soft',
    v_occurred_at
  );
  if v_result->>'status' <> 'recorded' or v_result->>'suppressed' <> 'false' then
    raise exception 'Soft bounce must be recorded without permanent suppression: %.', v_result;
  end if;

  -- Complaint and provider-level suppression permanently stop future sends.
  v_result := public.record_resend_provider_event(
    'evt-complaint-001',
    'email.complained',
    're-complaint-001',
    'provider-complaint@example.test',
    null,
    v_occurred_at
  );
  if v_result->>'suppressed' <> 'true' then
    raise exception 'Provider complaint did not create a recipient suppression.';
  end if;

  -- An older hard-bounce event arriving late must not overwrite the newer
  -- complaint's audit reason or weaken the existing suppression.
  perform public.record_resend_provider_event(
    'evt-old-hard-after-complaint-001',
    'email.bounced',
    're-old-hard-after-complaint',
    'provider-complaint@example.test',
    'hard',
    v_occurred_at - interval '1 minute'
  );

  v_result := public.record_resend_provider_event(
    'evt-provider-suppressed-001',
    'email.suppressed',
    're-suppressed-001',
    'delivery-admin@example.test',
    null,
    v_occurred_at
  );
  if v_result->>'suppressed' <> 'true' then
    raise exception 'Provider suppression event did not create a recipient suppression.';
  end if;

  v_result := public.record_resend_provider_event(
    'evt-delivered-001',
    'email.delivered',
    're-delivered-001',
    'one@example.test',
    null,
    v_occurred_at
  );
  if v_result->>'suppressed' <> 'false' then
    raise exception 'Delivery event unexpectedly created a suppression.';
  end if;

  v_result := public.record_resend_provider_event(
    'evt-delayed-001',
    'email.delivery_delayed',
    're-delayed-001',
    'one@example.test',
    null,
    v_occurred_at
  );
  if v_result->>'suppressed' <> 'false' then
    raise exception 'Delivery-delay event unexpectedly created a suppression.';
  end if;

  -- Event persistence and suppression roll back together.
  begin
    perform public.record_resend_provider_event(
      'evt-rollback-001',
      'email.complained',
      're-rollback-001',
      'delivery-admin@example.test',
      null,
      v_occurred_at
    );
    raise exception 'Force provider-event rollback.';
  exception when others then
    if sqlerrm <> 'Force provider-event rollback.' then
      raise;
    end if;
  end;

  -- The earlier claimed weekly job is reclaimed, then the hard-bounce gate
  -- cancels it before any new provider transport can begin.
  select job_id, claim_token
  into v_job_id, v_token
  from public.claim_delivery_jobs(clock_timestamp() + interval '2 minutes', 100)
  where delivery_key like 'weekly:%'
    and user_id = '00000000-0000-0000-0000-000000000006'
  limit 1;

  if v_job_id is null or v_token is null then
    raise exception 'Suppression transport fixture could not be reclaimed.';
  end if;

  v_transport_result := public.begin_delivery_transport(v_job_id, v_token);
  if v_transport_result->>'outcome' <> 'cancelled' then
    raise exception 'Suppressed recipient unexpectedly began provider transport: %.', v_transport_result;
  end if;
end;
$provider_event_behavior$;
reset role;

do $provider_event_persistence$
begin
  if not exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000006'
      and reason = 'hard_bounce'
  ) then
    raise exception 'Out-of-order delivered event cleared an earlier hard-bounce suppression.';
  end if;

  if not exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000008'
      and reason = 'complaint'
      and last_suppressed_at = (
        select occurred_at from public.delivery_provider_events
        where provider_event_id = 'evt-complaint-001'
      )
  ) then
    raise exception 'Older replayed bounce overwrote the newer complaint suppression.';
  end if;

  if (select count(*) from public.delivery_provider_events
      where provider_event_id = 'evt-hard-bounce-001') <> 1 then
    raise exception 'Duplicate provider event created multiple event rows.';
  end if;

  if exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id in ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000002')
  ) then
    raise exception 'Soft bounce or unrelated member was incorrectly suppressed.';
  end if;

  if not exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000006'
      and reason = 'hard_bounce'
  ) or not exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000008'
      and reason = 'complaint'
  ) or not exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000007'
      and reason = 'provider_suppression'
  ) then
    raise exception 'Hard bounce, complaint, or provider suppression was not persisted.';
  end if;

  if exists (
    select 1 from public.delivery_provider_events
    where provider_event_id = 'evt-rollback-001'
  ) or exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000007'
      and source_event_id = (
        select id from public.delivery_provider_events
        where provider_event_id = 'evt-rollback-001'
      )
  ) then
    raise exception 'Provider event rollback left partial event or suppression state.';
  end if;

  if not exists (
    select 1 from public.delivery_ledger
    where user_id = '00000000-0000-0000-0000-000000000006'
      and delivery_key like 'weekly:%'
      and state = 'cancelled'
      and error_code = 'provider_recipient_suppressed'
      and claim_token is null
      and claim_expires_at is null
  ) then
    raise exception 'Suppression cancellation did not preserve a safe terminal ledger state.';
  end if;
end;
$provider_event_persistence$;

select jsonb_build_object(
  'provider_event_suppression', 'pass',
  'provider_events', (select count(*) from public.delivery_provider_events),
  'suppressed_recipients', (select count(*) from public.delivery_recipient_suppressions)
) as provider_event_suppression_behavior;
