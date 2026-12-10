\set ON_ERROR_STOP on

do $delivery_migration_security$
declare
  v_owner oid;
  v_definition text;
  v_proc regprocedure;
begin
  if (select count(*) from public.delivery_runtime_control where singleton_id=true) <> 1 then
    raise exception 'Durable delivery switch must have exactly one singleton row.';
  end if;

  if exists (
    select 1 from pg_class c
    where c.oid in (
      to_regclass('public.delivery_provider_events'),
      to_regclass('public.delivery_recipient_suppressions'),
      to_regclass('public.delivery_recipient_soft_bounce_cooldowns'),
      to_regclass('public.delivery_runtime_control'),
      to_regclass('public.delivery_runtime_control_events')
    ) and not c.relrowsecurity
  ) then
    raise exception 'Provider, suppression, cooldown and runtime-control tables must all have RLS enabled.';
  end if;

  if has_table_privilege('anon','public.delivery_provider_events','SELECT')
     or has_table_privilege('authenticated','public.delivery_provider_events','SELECT')
     or has_table_privilege('service_role','public.delivery_provider_events','SELECT')
     or has_table_privilege('anon','public.delivery_recipient_suppressions','SELECT')
     or has_table_privilege('authenticated','public.delivery_recipient_suppressions','SELECT')
     or has_table_privilege('service_role','public.delivery_recipient_suppressions','SELECT')
     or has_table_privilege('anon','public.delivery_recipient_soft_bounce_cooldowns','SELECT')
     or has_table_privilege('authenticated','public.delivery_recipient_soft_bounce_cooldowns','SELECT')
     or has_table_privilege('service_role','public.delivery_recipient_soft_bounce_cooldowns','SELECT')
     or has_table_privilege('anon','public.delivery_runtime_control','SELECT')
     or has_table_privilege('authenticated','public.delivery_runtime_control','SELECT')
     or has_table_privilege('service_role','public.delivery_runtime_control','SELECT')
     or has_table_privilege('anon','public.delivery_runtime_control_events','SELECT')
     or has_table_privilege('authenticated','public.delivery_runtime_control_events','SELECT')
     or has_table_privilege('service_role','public.delivery_runtime_control_events','SELECT') then
    raise exception 'Application roles must not read private provider, suppression or runtime-control tables.';
  end if;

  if not exists (
    select 1 from pg_index i
    where i.indexrelid=to_regclass('public.delivery_ledger_provider_result_id_unique')
      and i.indisunique
      and pg_get_expr(i.indpred,i.indrelid) ilike '%provider_result_id IS NOT NULL%'
  ) then
    raise exception 'Unique non-null provider-result identity index is missing.';
  end if;

  if not exists (
    select 1 from pg_trigger t
    where t.tgrelid=to_regclass('public.delivery_ledger')
      and t.tgname='delivery_ledger_bind_pending_resend_events'
      and t.tgfoid=to_regprocedure('public.bind_pending_resend_provider_events()')::oid
      and not t.tgisinternal and t.tgenabled<>'D'
  ) then
    raise exception 'Provider-result binding trigger is missing or disabled.';
  end if;

  if not exists (select 1 from pg_constraint where conrelid=to_regclass('public.delivery_provider_events') and conname='delivery_provider_event_bounce_shape')
     or not exists (select 1 from pg_constraint where conrelid=to_regclass('public.delivery_recipient_suppressions') and conname='delivery_recipient_suppression_time_check')
     or not exists (select 1 from pg_constraint where conrelid=to_regclass('public.delivery_recipient_soft_bounce_cooldowns') and conname='delivery_soft_bounce_cooldown_check') then
    raise exception 'Provider-event, suppression or cooldown constraints are missing.';
  end if;

  select proowner into v_owner from pg_proc where oid=to_regprocedure('public.delivery_is_enabled()');
  if exists (
    select 1 from pg_proc p
    where p.oid in (
      to_regprocedure('public.apply_resend_provider_event_effects(uuid)'),
      to_regprocedure('public.bind_pending_resend_provider_events()'),
      to_regprocedure('public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)'),
      to_regprocedure('public.set_delivery_enabled(boolean,text)'),
      to_regprocedure('public.get_delivery_switch_audit(integer)'),
      to_regprocedure('public.delivery_is_enabled()'),
      to_regprocedure('public.release_delivery_claim(uuid,uuid,boolean)'),
      to_regprocedure('public.begin_delivery_transport(uuid,uuid)'),
      to_regprocedure('public.authorize_delivery_job(uuid,uuid)'),
      to_regprocedure('public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)'),
      to_regprocedure('public.mark_delivery_sent(uuid,uuid,text)'),
      to_regprocedure('public.mark_delivery_failed(uuid,uuid,text)'),
      to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')
    ) and p.proowner<>v_owner
  ) then
    raise exception 'Delivery SECURITY DEFINER function ownership is inconsistent.';
  end if;

  if exists (
    select 1 from pg_class c
    where c.oid in (
      to_regclass('public.delivery_provider_events'),
      to_regclass('public.delivery_recipient_suppressions'),
      to_regclass('public.delivery_recipient_soft_bounce_cooldowns'),
      to_regclass('public.delivery_runtime_control'),
      to_regclass('public.delivery_runtime_control_events')
    )
    and c.relowner <> v_owner
  ) then
    raise exception 'Private delivery tables must retain the migration owner.';
  end if;


  if exists (
    select 1 from pg_proc p
    where p.oid in (
      to_regprocedure('public.apply_resend_provider_event_effects(uuid)'),
      to_regprocedure('public.bind_pending_resend_provider_events()'),
      to_regprocedure('public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)'),
      to_regprocedure('public.set_delivery_enabled(boolean,text)'),
      to_regprocedure('public.get_delivery_switch_audit(integer)'),
      to_regprocedure('public.release_delivery_claim(uuid,uuid,boolean)'),
      to_regprocedure('public.begin_delivery_transport(uuid,uuid)'),
      to_regprocedure('public.authorize_delivery_job(uuid,uuid)'),
      to_regprocedure('public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)'),
      to_regprocedure('public.mark_delivery_sent(uuid,uuid,text)'),
      to_regprocedure('public.mark_delivery_failed(uuid,uuid,text)'),
      to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')
    )
    and (not p.prosecdef or not coalesce(p.proconfig,'{}'::text[]) @> array['search_path=public, auth, pg_temp']::text[])
  ) then
    raise exception 'Delivery SECURITY DEFINER functions must retain fixed search paths.';
  end if;

  if not coalesce((
    select p.prosecdef and coalesce(p.proconfig,'{}'::text[]) @> array['search_path=public, pg_temp']::text[]
    from pg_proc p where p.oid=to_regprocedure('public.delivery_is_enabled()')
  ),false) then
    raise exception 'delivery_is_enabled must be SECURITY DEFINER with its fixed search path.';
  end if;

  if has_function_privilege('anon','public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)','EXECUTE')
     or has_function_privilege('authenticated','public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)','EXECUTE')
     or not has_function_privilege('service_role','public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)','EXECUTE')
     or has_function_privilege('anon','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or has_function_privilege('anon','public.delivery_is_enabled()','EXECUTE')
     or has_function_privilege('authenticated','public.delivery_is_enabled()','EXECUTE')
     or not has_function_privilege('service_role','public.delivery_is_enabled()','EXECUTE')
     or has_function_privilege('anon','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or not has_function_privilege('authenticated','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or has_function_privilege('service_role','public.set_delivery_enabled(boolean,text)','EXECUTE')
     or has_function_privilege('anon','public.get_delivery_switch_audit(integer)','EXECUTE')
     or not has_function_privilege('authenticated','public.get_delivery_switch_audit(integer)','EXECUTE')
     or has_function_privilege('service_role','public.get_delivery_switch_audit(integer)','EXECUTE')
     or has_function_privilege('anon','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE')
     or has_function_privilege('authenticated','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE')
     or not has_function_privilege('service_role','public.release_delivery_claim(uuid,uuid,boolean)','EXECUTE') then
    raise exception 'Provider, transport and switch RPC grants are not least-privilege.';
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
     or not has_function_privilege('service_role','public.claim_delivery_jobs(timestamp with time zone,integer)','EXECUTE') then
    raise exception 'Delivery claim transitions must remain service-role-only.';
  end if;

  v_definition:=lower(pg_get_functiondef(to_regprocedure('public.bind_pending_resend_provider_events()')));
  if position('hashtextextended(new.user_id::text, 0)' in v_definition)=0
     or position('hashtextextended(new.user_id::text, 0)' in v_definition)>position('update public.delivery_provider_events' in v_definition) then
    raise exception 'Pending provider-event binding must acquire the member advisory lock before locking event rows.';
  end if;

  v_definition:=lower(pg_get_functiondef(to_regprocedure('public.apply_resend_provider_event_effects(uuid)')));
  if position('hashtextextended(v_user_id::text, 0)' in v_definition)=0
     or position('hashtextextended(v_user_id::text, 0)' in v_definition)>position('for update' in v_definition) then
    raise exception 'Provider-event effects must acquire the member advisory lock before locking the event row.';
  end if;

  v_definition:=lower(pg_get_functiondef(to_regprocedure('public.begin_delivery_transport(uuid,uuid)')));
  if position('for share' in v_definition)=0
     or position('delivery_runtime_control' in v_definition)=0
     or position('transport_started_previously' in v_definition)=0 then
    raise exception 'Transport authorization must lock the durable switch row and preserve the response contract.';
  end if;

  foreach v_proc in array array[
    to_regprocedure('public.authorize_delivery_job(uuid,uuid)'),
    to_regprocedure('public.retry_delivery_job(uuid,uuid,timestamp with time zone,text)'),
    to_regprocedure('public.mark_delivery_sent(uuid,uuid,text)'),
    to_regprocedure('public.mark_delivery_failed(uuid,uuid,text)')
  ] loop
    v_definition:=lower(pg_get_functiondef(v_proc));
    if position('for update' in v_definition)=0
       or position('v_now := clock_timestamp()' in v_definition)<=position('for update' in v_definition) then
      raise exception 'Lease transition % must sample clock_timestamp() after its row lock.',v_proc;
    end if;
  end loop;

  v_definition:=lower(pg_get_functiondef(to_regprocedure('public.claim_delivery_jobs(timestamp with time zone,integer)')));
  if position('for update skip locked' in v_definition)=0
     or position('cross join lateral (select clock_timestamp() as locked_at)' in v_definition)<=position('for update skip locked' in v_definition) then
    raise exception 'Claim sweep must sample its database clock after selecting locked rows.';
  end if;
end;
$delivery_migration_security$;

select jsonb_build_object(
  'delivery_migration_security','pass',
  'provider_event_trigger','enabled',
  'runtime_switch_singleton',(select count(*) from public.delivery_runtime_control where singleton_id=true),
  'security_definer_owner',pg_get_userbyid((select proowner from pg_proc where oid=to_regprocedure('public.delivery_is_enabled()')))
) as delivery_migration_security_behavior;
