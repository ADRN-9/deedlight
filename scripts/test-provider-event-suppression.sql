\set ON_ERROR_STOP on
\ir test-disposable-database-preflight.sql

do $provider_event_privileges$
begin
  if not exists (
    select 1 from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'delivery_recipient_soft_bounce_cooldowns'
      and c.relrowsecurity
  ) then
    raise exception 'Soft-bounce cooldown state must have row-level security enabled.';
  end if;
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
     or has_table_privilege('authenticated', 'public.delivery_recipient_suppressions', 'SELECT')
     or has_table_privilege('anon', 'public.delivery_recipient_soft_bounce_cooldowns', 'SELECT')
     or has_table_privilege('authenticated', 'public.delivery_recipient_soft_bounce_cooldowns', 'SELECT')
     or has_table_privilege('service_role', 'public.delivery_recipient_soft_bounce_cooldowns', 'SELECT') then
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

insert into public.delivery_ledger (user_id, kind, delivery_key, scheduled_for, provider_result_id, state, sent_at)
values
  ('00000000-0000-0000-0000-000000000008','weekly_newsletter','weekly:provider-complaint','2000-01-01T00:00:00Z','re-complaint-001','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000008','weekly_newsletter','weekly:provider-old-bounce','2000-01-02T00:00:00Z','re-old-hard-after-complaint','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000007','weekly_newsletter','weekly:provider-suppression','2000-01-03T00:00:00Z','re-suppressed-001','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000001','weekly_newsletter','weekly:soft-bounce-1','2000-01-04T00:00:00Z','re-soft-001','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000001','weekly_newsletter','weekly:soft-bounce-2','2000-01-05T00:00:00Z','re-soft-002','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000001','weekly_newsletter','weekly:soft-bounce-3','2000-01-06T00:00:00Z','re-soft-003','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000001','weekly_newsletter','weekly:soft-bounce-4','2000-01-09T00:00:00Z','re-soft-004','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000006','weekly_newsletter','weekly:delivered-after-hard','2000-01-07T00:00:00Z','re-delivered-after-hard-001','sent',clock_timestamp()),
  ('00000000-0000-0000-0000-000000000007','weekly_newsletter','weekly:rollback','2000-01-08T00:00:00Z','re-rollback-001','sent',clock_timestamp());

-- Provider events are resolved through the stable ledger member ID, not the current email.
update auth.users
set email = 'provider-complaint-address-changed@example.test'
where id = '00000000-0000-0000-0000-000000000008';

update auth.users
set email = 'one@example.test',
    email_confirmed_at = coalesce(email_confirmed_at, clock_timestamp())
where id = '00000000-0000-0000-0000-000000000001';

insert into public.newsletter_preferences (
  user_id, weekly_enabled, consented_at, unsubscribed_at, consent_source
)
values (
  '00000000-0000-0000-0000-000000000001',
  true,
  clock_timestamp(),
  null,
  'settings'
)
on conflict (user_id) do update set
  weekly_enabled = true,
  consented_at = coalesce(public.newsletter_preferences.consented_at, clock_timestamp()),
  unsubscribed_at = null,
  consent_source = coalesce(public.newsletter_preferences.consent_source, 'settings');

insert into public.weekly_goodness_features (week_start)
values (date_trunc('week', timezone('UTC', clock_timestamp()))::date)
on conflict (week_start) do nothing;

do $provider_event_behavior$
declare
  v_result jsonb;
  v_job_id uuid;
  v_token uuid;
  v_transport_result jsonb;
  v_cooldown_before timestamptz;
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
  if v_result->>'status' <> 'recorded'
     or v_result->>'bound' <> 'false'
     or v_result->>'suppressed' <> 'false' then
    raise exception 'An early hard bounce must be stored unbound without suppressing by email: %.', v_result;
  end if;

  if exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000006'
  ) then
    raise exception 'An unbound provider ID suppressed a member by recipient email.';
  end if;

  update public.delivery_ledger
  set provider_result_id = 're-hard-001'
  where user_id = '00000000-0000-0000-0000-000000000006'
    and provider_result_id is null;

  if not exists (
    select 1 from public.delivery_provider_events
    where provider_event_id = 'evt-hard-bounce-001'
      and delivery_ledger_id is not null
      and recipient_user_id = '00000000-0000-0000-0000-000000000006'
  ) or not exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000006'
      and reason = 'hard_bounce'
  ) then
    raise exception 'Delayed provider-event binding did not apply the member suppression.';
  end if;

  v_result := public.record_resend_provider_event(
    'evt-hard-bounce-001',
    'email.bounced',
    're-hard-001',
    'signup-atomic@example.test',
    'hard',
    v_occurred_at
  );
  if v_result->>'status' <> 'duplicate' or v_result->>'bound' <> 'true' then
    raise exception 'Duplicate provider event was not acknowledged as ledger-bound: %.', v_result;
  end if;

  -- A changed recipient email cannot redirect an already-bound provider message to another member.
  v_result := public.record_resend_provider_event(
    'evt-hard-bounce-001',
    'email.bounced',
    're-hard-001',
    'one@example.test',
    'hard',
    v_occurred_at
  );
  if v_result->>'status' <> 'duplicate'
     or v_result->>'bound' <> 'true'
     or exists (
       select 1 from public.delivery_recipient_suppressions
       where user_id = '00000000-0000-0000-0000-000000000001'
     ) then
    raise exception 'Replayed provider event redirected suppression by recipient email: %.', v_result;
  end if;

  begin
    perform public.record_resend_provider_event(
      'evt-hard-bounce-001',
      'email.complained',
      're-different-provider-id',
      'delivery-current@example.test',
      null,
      v_occurred_at
    );
    raise exception 'Provider event ID reuse with changed content was accepted.';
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

  if not exists (
    select 1 from public.delivery_recipient_suppressions
    where user_id = '00000000-0000-0000-0000-000000000006'
      and reason = 'hard_bounce'
  ) then
    raise exception 'A later delivered event cleared an earlier hard-bounce suppression.';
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
    v_occurred_at - interval '2 minutes'
  );
  if v_result->>'status' <> 'recorded' or v_result->>'suppressed' <> 'false' then
    raise exception 'First soft bounce must be recorded without cooldown: %.', v_result;
  end if;

  perform public.record_resend_provider_event(
    'evt-soft-bounce-002','email.bounced','re-soft-002',
    'one@example.test','soft',v_occurred_at - interval '1 minute'
  );
  v_result := public.record_resend_provider_event(
    'evt-soft-bounce-003','email.bounced','re-soft-003',
    'one@example.test','soft',v_occurred_at
  );
  if v_result->>'suppressed' <> 'true'
     or not exists (
       select 1 from public.delivery_recipient_soft_bounce_cooldowns
       where user_id = '00000000-0000-0000-0000-000000000001'
         and soft_bounce_count >= 3
         and cooldown_until > clock_timestamp()
     ) then
    raise exception 'Three soft bounces within seven days did not create a 24-hour cooldown.';
  end if;

  select cooldown_until into v_cooldown_before
  from public.delivery_recipient_soft_bounce_cooldowns
  where user_id = '00000000-0000-0000-0000-000000000001';

  perform pg_sleep(0.01);
  v_result := public.record_resend_provider_event(
    'evt-soft-bounce-004','email.bounced','re-soft-004',
    'one@example.test','soft',v_occurred_at - interval '1 minute'
  );
  if v_result->>'suppressed' <> 'true'
     or not exists (
       select 1 from public.delivery_recipient_soft_bounce_cooldowns
       where user_id = '00000000-0000-0000-0000-000000000001'
         and soft_bounce_count >= 4
         and cooldown_until > v_cooldown_before
     ) then
    raise exception 'An additional soft bounce did not extend the 24-hour cooldown.';
  end if;

  insert into public.delivery_ledger (user_id, kind, delivery_key, scheduled_for)
  values (
    '00000000-0000-0000-0000-000000000001',
    'weekly_newsletter',
    'weekly:' || date_trunc('week', timezone('UTC', clock_timestamp()))::date::text,
    clock_timestamp() - interval '2 minutes'
  ) returning id into v_job_id;

  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp() + interval '2 minutes', 1) c
  where c.job_id = v_job_id;

  if v_token is null then
    raise exception 'Soft-bounce cooldown delivery fixture could not be claimed.';
  end if;

  v_transport_result := public.begin_delivery_transport(v_job_id, v_token);
  if v_transport_result->>'outcome' <> 'cancelled'
     or not exists (
       select 1 from public.delivery_ledger
       where id = v_job_id
         and error_code = 'provider_soft_bounce_cooldown'
     ) then
    raise exception 'Active soft-bounce cooldown did not block the next delivery: %.', v_transport_result;
  end if;

  update public.delivery_recipient_soft_bounce_cooldowns
  set cooldown_until = clock_timestamp() - interval '1 second'
  where user_id = '00000000-0000-0000-0000-000000000001';

  update public.delivery_ledger
  set state = 'queued',
      claim_token = null,
      claim_expires_at = null,
      next_attempt_at = null,
      attempt_count = 0,
      cancelled_at = null,
      error_code = null,
      updated_at = clock_timestamp()
  where id = v_job_id;

  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp() + interval '2 minutes', 1) c
  where c.job_id = v_job_id;

  v_transport_result := public.begin_delivery_transport(v_job_id, v_token);
  if v_transport_result->>'outcome' <> 'started' then
    raise exception 'Expired soft-bounce cooldown did not release delivery: %.', v_transport_result;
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

  -- A fabricated provider ID must remain unbound and must not suppress by email.
  v_result := public.record_resend_provider_event(
    'evt-unrelated-provider-id-001',
    'email.complained',
    're-unrelated-fabricated-001',
    'delivery-admin@example.test',
    null,
    v_occurred_at
  );
  if v_result->>'bound' <> 'false' or v_result->>'suppressed' <> 'false' then
    raise exception 'An unrelated provider message ID was bound to a DeedLight member.';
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

  if exists (
    select 1 from public.delivery_provider_events
    where provider_event_id = 'evt-unrelated-provider-id-001'
      and (delivery_ledger_id is not null or recipient_user_id is not null)
  ) then
    raise exception 'An unmatched provider message ID acquired a member identity.';
  end if;

  if not exists (
    select 1 from public.delivery_recipient_soft_bounce_cooldowns
    where user_id = '00000000-0000-0000-0000-000000000001'
      and soft_bounce_count >= 4
      and cooldown_until <= clock_timestamp()
  ) then
    raise exception 'Expired soft-bounce cooldown audit state was not retained.';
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
