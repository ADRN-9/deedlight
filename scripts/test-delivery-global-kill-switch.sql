\set ON_ERROR_STOP on
\ir test-disposable-database-preflight.sql
-- Disposable PostgreSQL acceptance for the global delivery kill switch.
do $kill_switch_initial_state$
begin
  if public.delivery_is_enabled() is not false then
    raise exception 'Durable delivery switch must initialize disabled.';
  end if;
end;
$kill_switch_initial_state$;

select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000002', false);
do $kill_switch_reject_non_admin$
begin
  begin
    perform public.set_delivery_enabled(true, 'Unauthorized test enablement');
    raise exception 'Non-admin unexpectedly enabled delivery.';
  exception when insufficient_privilege then
    null;
  end;

  begin
    perform 1 from public.get_delivery_switch_audit(5);
    raise exception 'Non-admin unexpectedly read switch audit history.';
  exception when insufficient_privilege then
    null;
  end;
end;
$kill_switch_reject_non_admin$;

select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000007', false);
do $kill_switch_privileges$
begin
  if not (select relrowsecurity from pg_class where oid='public.delivery_runtime_control'::regclass) then
    raise exception 'Delivery runtime control must have RLS enabled.';
  end if;

  if pg_get_functiondef('public.delivery_is_enabled()'::regprocedure) not ilike '%for share%' then
    raise exception 'Final dispatch authorization must hold a shared lock against switch updates.';
  end if;

  if has_table_privilege('anon','public.delivery_runtime_control','SELECT')
     or has_table_privilege('authenticated','public.delivery_runtime_control','SELECT')
     or has_table_privilege('service_role','public.delivery_runtime_control','SELECT')
     or has_table_privilege('anon','public.delivery_runtime_control_events','SELECT')
     or has_table_privilege('authenticated','public.delivery_runtime_control_events','SELECT')
     or has_table_privilege('service_role','public.delivery_runtime_control_events','SELECT') then
    raise exception 'Runtime control and audit tables must not be directly readable by application roles.';
  end if;

  if has_function_privilege('anon','public.delivery_is_enabled()','EXECUTE')
     or has_function_privilege('authenticated','public.delivery_is_enabled()','EXECUTE')
     or not has_function_privilege('service_role','public.delivery_is_enabled()','EXECUTE')
     or has_function_privilege('anon','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or not has_function_privilege('authenticated','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or has_function_privilege('service_role','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or has_function_privilege('anon','public.get_delivery_switch_audit(integer)','EXECUTE')
     or has_function_privilege('service_role','public.get_delivery_switch_audit(integer)','EXECUTE')
     or not has_function_privilege('authenticated','public.get_delivery_switch_audit(integer)','EXECUTE')
     or has_function_privilege('anon','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE')
     or has_function_privilege('authenticated','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE')
     or not has_function_privilege('service_role','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE') then
    raise exception 'Global kill switch RPC grants are not least-privilege.';
  end if;
end;
$kill_switch_privileges$;

do $kill_switch_behavior$
declare
  v_user_id constant uuid := '00000000-0000-0000-0000-000000000002';
  v_job_id uuid;
  v_token uuid;
  v_result jsonb;
  v_started_at timestamptz;
begin
  perform public.set_delivery_enabled(true, 'Enable for disposable kill-switch acceptance.');

  insert into public.weekly_goodness_features (week_start)
  values ('2027-01-04'), ('2027-01-11'), ('2027-01-18')
  on conflict (week_start) do nothing;

  update public.newsletter_preferences
  set weekly_enabled = true,
      consented_at = coalesce(consented_at, clock_timestamp()),
      unsubscribed_at = null,
      consent_source = coalesce(consent_source, 'settings')
  where user_id = v_user_id;

  -- A switch already off at the atomic authorization boundary releases the
  -- claim without consuming an attempt or starting the idempotency horizon.
  insert into public.delivery_ledger (user_id,kind,delivery_key,scheduled_for)
  values (v_user_id,'weekly_newsletter','weekly:2027-01-04','2000-01-01T00:00:00Z'::timestamptz)
  returning id into v_job_id;

  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp(),1) c
  where c.job_id = v_job_id;

  if v_token is null then raise exception 'Could not claim pre-disabled fixture.'; end if;

  perform public.set_delivery_enabled(false, 'Disable for disposable kill-switch acceptance.');
  v_result := public.begin_delivery_transport(v_job_id,v_token);

  if not exists (
    select 1 from public.get_delivery_switch_audit(100)
    where actor_user_id = '00000000-0000-0000-0000-000000000007'
      and enabled = false
      and reason = 'Disable for disposable kill-switch acceptance.'
  ) then
    raise exception 'Authenticated admin audit RPC did not expose the switch transition.';
  end if;

  if v_result->>'outcome' <> 'paused'
     or public.delivery_is_enabled() is not false
     or not exists (
       select 1 from public.delivery_ledger
       where id=v_job_id and state='queued' and attempt_count=0
         and claim_token is null and claim_expires_at is null
         and transport_started_at is null
     ) then
    raise exception 'Disabled global switch did not safely release the claim: %.', v_result;
  end if;

  perform public.set_delivery_enabled(true, 'Disposable kill-switch transition acceptance.');

  -- A successful final authorization is the dispatch linearization point.
  -- A later switch disable cannot recall that already-authorized request.
  insert into public.delivery_ledger (user_id,kind,delivery_key,scheduled_for)
  values (v_user_id,'weekly_newsletter','weekly:2027-01-11','2000-01-01T00:00:00Z'::timestamptz)
  returning id into v_job_id;

  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp(),1) c
  where c.job_id = v_job_id;

  v_result := public.begin_delivery_transport(v_job_id,v_token);
  v_started_at := (v_result->>'transport_started_at')::timestamptz;
  if v_result->>'outcome' is distinct from 'started'
     or v_result->>'transport_started_previously' is distinct from 'false'
     or v_started_at is null then
    raise exception 'Final dispatch authorization did not establish a new marker: %.', v_result;
  end if;

  perform public.set_delivery_enabled(false, 'Disposable kill-switch transition acceptance.');

  if public.delivery_is_enabled() is not false
     or not exists (
       select 1 from public.delivery_ledger
       where id=v_job_id and state='claimed' and claim_token=v_token
         and transport_started_at=v_started_at
     ) then
    raise exception 'A later switch disable incorrectly revoked an already-authorized dispatch.';
  end if;

  -- Test cleanup only: return the fixture to the queue while preserving the
  -- marker that prevents a duplicate after an ambiguous provider outcome.
  perform public.release_delivery_claim(v_job_id,v_token,false);
  if not exists (
    select 1 from public.delivery_ledger
    where id=v_job_id and state='queued' and attempt_count=0
      and claim_token is null and claim_expires_at is null
      and transport_started_at=v_started_at
  ) then
    raise exception 'Dispatch cleanup lost the first-send idempotency marker.';
  end if;

  perform public.set_delivery_enabled(true, 'Disposable kill-switch transition acceptance.');

  -- Once a prior attempt may have reached the provider, the first-send marker
  -- must survive a later pause so the stable idempotency horizon is preserved.
  v_job_id := null;
  insert into public.delivery_ledger (
    user_id,kind,delivery_key,scheduled_for,transport_started_at
  )
  values (
    v_user_id,'weekly_newsletter','weekly:2027-01-18',
    '2000-01-01T00:00:00Z'::timestamptz,clock_timestamp()-interval '10 minutes'
  )
  returning id into v_job_id;
  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp(),1) c
  where c.job_id = v_job_id;
  v_result := public.begin_delivery_transport(v_job_id,v_token);
  v_started_at := (v_result->>'transport_started_at')::timestamptz;

  if v_result->>'outcome' is distinct from 'started'
     or v_result->>'transport_started_previously' is distinct from 'true'
     or (v_result->>'transport_started_at')::timestamptz is distinct from v_started_at then
    raise exception 'Prior provider attempt marker was not preserved across reclaim.';
  end if;

  perform public.set_delivery_enabled(false, 'Disposable kill-switch transition acceptance.');
  perform public.release_delivery_claim(v_job_id,v_token,false);

  if not exists (
    select 1 from public.delivery_ledger
    where id=v_job_id and state='queued' and attempt_count=0
      and transport_started_at=v_started_at
  ) then
    raise exception 'Pause after a prior provider attempt cleared its idempotency marker.';
  end if;

  perform public.set_delivery_enabled(true, 'Disposable kill-switch transition acceptance.');
end;
$kill_switch_behavior$;

select jsonb_build_object(
  'delivery_global_kill_switch', 'pass',
  'delivery_enabled', public.delivery_is_enabled()
) as delivery_global_kill_switch_behavior;
