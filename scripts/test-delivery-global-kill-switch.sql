-- Disposable PostgreSQL acceptance for the global delivery kill switch.
do $kill_switch_privileges$
begin
  if not (select relrowsecurity from pg_class where oid='public.delivery_runtime_control'::regclass) then
    raise exception 'Delivery runtime control must have RLS enabled.';
  end if;

  if has_table_privilege('anon','public.delivery_runtime_control','SELECT')
     or has_table_privilege('authenticated','public.delivery_runtime_control','SELECT')
     or has_table_privilege('service_role','public.delivery_runtime_control','SELECT') then
    raise exception 'Runtime control table must not be directly readable by application roles.';
  end if;

  if has_function_privilege('anon','public.delivery_is_enabled()','EXECUTE')
     or has_function_privilege('authenticated','public.delivery_is_enabled()','EXECUTE')
     or not has_function_privilege('service_role','public.delivery_is_enabled()','EXECUTE')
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
  update public.delivery_runtime_control set enabled = true, updated_at = clock_timestamp()
  where singleton_id = true;

  insert into public.weekly_goodness_features (week_start)
  values ('2027-01-04'), ('2027-01-11')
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
  values (v_user_id,'weekly_newsletter','weekly:2027-01-04',clock_timestamp()-interval '1 second')
  returning id into v_job_id;

  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp(),100) c
  where c.job_id = v_job_id;

  if v_token is null then raise exception 'Could not claim pre-disabled fixture.'; end if;

  update public.delivery_runtime_control set enabled = false, updated_at = clock_timestamp()
  where singleton_id = true;
  v_result := public.begin_delivery_transport(v_job_id,v_token);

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

  update public.delivery_runtime_control set enabled = true, updated_at = clock_timestamp()
  where singleton_id = true;

  -- If the switch changes after atomic authorization but before the provider
  -- call, the worker can release the claim and clear a newly-created marker.
  insert into public.delivery_ledger (user_id,kind,delivery_key,scheduled_for)
  values (v_user_id,'weekly_newsletter','weekly:2027-01-11',clock_timestamp()-interval '1 second')
  returning id into v_job_id;

  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp(),100) c
  where c.job_id = v_job_id;

  v_result := public.begin_delivery_transport(v_job_id,v_token);
  if v_result->>'outcome' <> 'started'
     or v_result->>'transport_started_previously' <> 'false' then
    raise exception 'First transport start did not identify a new marker: %.', v_result;
  end if;

  update public.delivery_runtime_control set enabled = false, updated_at = clock_timestamp()
  where singleton_id = true;
  perform public.release_delivery_claim(v_job_id,v_token,true);

  if not exists (
    select 1 from public.delivery_ledger
    where id=v_job_id and state='queued' and attempt_count=0
      and claim_token is null and claim_expires_at is null
      and transport_started_at is null
  ) then
    raise exception 'Pre-send disablement did not clear the unused transport marker.';
  end if;

  update public.delivery_runtime_control set enabled = true, updated_at = clock_timestamp()
  where singleton_id = true;

  -- Once a prior attempt may have reached the provider, the first-send marker
  -- must survive a later pause so the stable idempotency horizon is preserved.
  v_job_id := null;
  insert into public.delivery_ledger (user_id,kind,delivery_key,scheduled_for)
  values (v_user_id,'weekly_newsletter','weekly:2027-01-18',clock_timestamp()-interval '1 second')
  returning id into v_job_id;
  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp(),100) c
  where c.job_id = v_job_id;
  v_result := public.begin_delivery_transport(v_job_id,v_token);
  v_started_at := (v_result->>'transport_started_at')::timestamptz;
  perform public.release_delivery_claim(v_job_id,v_token,false);

  select c.claim_token into v_token
  from public.claim_delivery_jobs(clock_timestamp(),100) c
  where c.job_id = v_job_id;
  v_result := public.begin_delivery_transport(v_job_id,v_token);

  if v_result->>'transport_started_previously' <> 'true'
     or (v_result->>'transport_started_at')::timestamptz is distinct from v_started_at then
    raise exception 'Prior provider attempt marker was not preserved across reclaim.';
  end if;

  update public.delivery_runtime_control set enabled = false, updated_at = clock_timestamp()
  where singleton_id = true;
  perform public.release_delivery_claim(v_job_id,v_token,false);

  if not exists (
    select 1 from public.delivery_ledger
    where id=v_job_id and state='queued' and attempt_count=1
      and transport_started_at=v_started_at
  ) then
    raise exception 'Pause after a prior provider attempt cleared its idempotency marker.';
  end if;

  update public.delivery_runtime_control set enabled = true, updated_at = clock_timestamp()
  where singleton_id = true;
end;
$kill_switch_behavior$;

select jsonb_build_object(
  'delivery_global_kill_switch', 'pass',
  'delivery_enabled', public.delivery_is_enabled()
) as delivery_global_kill_switch_behavior;
