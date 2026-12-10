-- Resend provider events and recipient-level delivery suppression.
-- Provider events are signed at ingress; this RPC is the private persistence boundary.

begin;

do $migration_024_preflight$
declare
  v_transport_definition text;
begin
  if to_regprocedure('public.begin_delivery_transport(uuid,uuid)') is null
     or to_regclass('public.delivery_ledger') is null
     or to_regclass('auth.users') is null
     or exists (
       select 1 from (values
         ('provider_result_id'),
         ('transport_started_at'),
         ('claim_token'),
         ('claim_expires_at'),
         ('state'),
         ('user_id')
       ) required(column_name)
       where not exists (
         select 1 from pg_attribute a
         where a.attrelid=to_regclass('public.delivery_ledger')
           and a.attname=required.column_name
           and a.attnum>0 and not a.attisdropped
       )
     ) then
    raise exception 'Migration 024 requires the complete atomic delivery authorization migration 023.';
  end if;

  if to_regclass('public.delivery_provider_events') is not null
     or to_regclass('public.delivery_recipient_suppressions') is not null
     or to_regclass('public.delivery_recipient_soft_bounce_cooldowns') is not null
     or to_regclass('public.delivery_ledger_provider_result_id_unique') is not null
     or to_regprocedure('public.apply_resend_provider_event_effects(uuid)') is not null
     or to_regprocedure('public.bind_pending_resend_provider_events()') is not null
     or to_regprocedure('public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)') is not null
     or exists (select 1 from pg_trigger where tgrelid=to_regclass('public.delivery_ledger') and tgname='delivery_ledger_bind_pending_resend_events' and not tgisinternal) then
    raise exception 'Migration 024 refuses an already or partially installed provider-event suppression state.';
  end if;

  if to_regclass('public.delivery_runtime_control') is not null
     or to_regclass('public.delivery_runtime_control_events') is not null
     or to_regprocedure('public.set_delivery_enabled(boolean,text)') is not null
     or to_regprocedure('public.get_delivery_switch_audit(integer)') is not null
     or to_regprocedure('public.delivery_is_enabled()') is not null
     or to_regprocedure('public.release_delivery_claim(uuid,uuid,boolean)') is not null then
    raise exception 'Migration 024 refuses conflicting or partially installed migration 025 kill-switch state.';
  end if;

  select pg_get_functiondef(to_regprocedure('public.begin_delivery_transport(uuid,uuid)')) into v_transport_definition;
  if v_transport_definition ~* '(delivery_is_enabled|delivery_runtime_control)' then
    raise exception 'Migration 024 refuses a switch-aware transport implementation from migration 025.';
  end if;

  if exists (
    select provider_result_id from public.delivery_ledger
    where provider_result_id is not null
    group by provider_result_id having count(*) > 1
  ) then
    raise exception 'Migration 024 cannot create its unique provider-result index: duplicate non-null provider_result_id values exist.'
      using errcode = '23505';
  end if;
end;
$migration_024_preflight$;

create table public.delivery_provider_events (
  id uuid primary key default gen_random_uuid(),
  provider_event_id text not null unique,
  event_type text not null check (event_type in (
    'email.bounced',
    'email.complained',
    'email.delivered',
    'email.delivery_delayed',
    'email.suppressed'
  )),
  provider_email_id text not null,
  recipient_user_id uuid references auth.users(id) on delete set null,
  bounce_class text check (bounce_class in ('hard', 'soft')),
  occurred_at timestamptz not null,
  received_at timestamptz not null default clock_timestamp(),
  constraint delivery_provider_event_bounce_shape check (
    (event_type = 'email.bounced' and bounce_class in ('hard', 'soft'))
    or (event_type <> 'email.bounced' and bounce_class is null)
  ),
  constraint delivery_provider_event_id_length check (
    char_length(provider_event_id) between 1 and 255
  ),
  constraint delivery_provider_email_id_length check (
    char_length(provider_email_id) between 1 and 255
  )
);

create table public.delivery_recipient_suppressions (
  user_id uuid primary key references auth.users(id) on delete cascade,
  reason text not null check (reason in (
    'hard_bounce',
    'complaint',
    'provider_suppression'
  )),
  source_event_id uuid not null references public.delivery_provider_events(id),
  first_suppressed_at timestamptz not null,
  last_suppressed_at timestamptz not null,
  constraint delivery_recipient_suppression_time_check check (
    last_suppressed_at >= first_suppressed_at
  )
);

create table public.delivery_recipient_soft_bounce_cooldowns (
  user_id uuid primary key references auth.users(id) on delete cascade,
  soft_bounce_count integer not null check (soft_bounce_count >= 3),
  window_started_at timestamptz not null,
  last_bounce_at timestamptz not null,
  cooldown_until timestamptz not null,
  constraint delivery_soft_bounce_window_check check (last_bounce_at >= window_started_at),
  constraint delivery_soft_bounce_cooldown_check check (cooldown_until > window_started_at)
);

alter table public.delivery_provider_events
  add column delivery_ledger_id uuid references public.delivery_ledger(id) on delete set null;

create unique index delivery_ledger_provider_result_id_unique
  on public.delivery_ledger (provider_result_id)
  where provider_result_id is not null;

create index delivery_provider_events_pending_email_id_idx
  on public.delivery_provider_events (provider_email_id)
  where delivery_ledger_id is null;

alter table public.delivery_provider_events enable row level security;
alter table public.delivery_recipient_suppressions enable row level security;
alter table public.delivery_recipient_soft_bounce_cooldowns enable row level security;

revoke all privileges on table public.delivery_provider_events
from public, anon, authenticated, service_role;
revoke all privileges on table public.delivery_recipient_suppressions
from public, anon, authenticated, service_role;
revoke all privileges on table public.delivery_recipient_soft_bounce_cooldowns
from public, anon, authenticated, service_role;

create function public.apply_resend_provider_event_effects(p_event_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_event_snapshot public.delivery_provider_events%rowtype;
  v_event public.delivery_provider_events%rowtype;
  v_user_id uuid;
  v_revalidated_user_id uuid;
  v_reason text;
  v_soft_count integer;
  v_window_start timestamptz;
  v_now timestamptz;
begin
  -- Discover the member lock without taking the event-row lock. Every writer
  -- must acquire the member advisory lock before it can lock or insert an event.
  select e.* into v_event_snapshot
  from public.delivery_provider_events e
  where e.id = p_event_id;

  if not found or v_event_snapshot.delivery_ledger_id is null then
    return false;
  end if;

  select dl.user_id into v_user_id
  from public.delivery_ledger dl
  where dl.id = v_event_snapshot.delivery_ledger_id
    and dl.provider_result_id = v_event_snapshot.provider_email_id;

  if not found or v_user_id is null then
    return false;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user_id::text, 0));

  -- Re-read after acquiring the member lock and only then lock the event row.
  select e.* into v_event
  from public.delivery_provider_events e
  where e.id = p_event_id
  for update;

  if not found
     or v_event.provider_event_id is distinct from v_event_snapshot.provider_event_id
     or v_event.event_type is distinct from v_event_snapshot.event_type
     or v_event.provider_email_id is distinct from v_event_snapshot.provider_email_id
     or v_event.delivery_ledger_id is distinct from v_event_snapshot.delivery_ledger_id
     or v_event.bounce_class is distinct from v_event_snapshot.bounce_class
     or v_event.occurred_at is distinct from v_event_snapshot.occurred_at then
    return false;
  end if;

  -- Revalidate the ledger-to-member and provider-ID binding after the row lock.
  select dl.user_id into v_revalidated_user_id
  from public.delivery_ledger dl
  where dl.id = v_event.delivery_ledger_id
    and dl.provider_result_id = v_event.provider_email_id;

  if not found
     or v_revalidated_user_id is distinct from v_user_id
     or (v_event.recipient_user_id is not null
         and v_event.recipient_user_id is distinct from v_user_id) then
    return false;
  end if;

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

create function public.bind_pending_resend_provider_events()
returns trigger
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_event_id uuid;
begin
  if new.provider_result_id is null
     or new.provider_result_id is not distinct from old.provider_result_id then
    return new;
  end if;

  -- Match webhook ingestion's email -> member -> event-row lock order.
  perform pg_advisory_xact_lock(hashtextextended('resend-email:' || new.provider_result_id, 0));
  perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 0));

  for v_event_id in
    update public.delivery_provider_events
    set delivery_ledger_id = new.id,
        recipient_user_id = new.user_id
    where provider_email_id = new.provider_result_id
      and delivery_ledger_id is null
    returning id
  loop
    perform public.apply_resend_provider_event_effects(v_event_id);
  end loop;

  return new;
end;
$$;
revoke all privileges
on function public.bind_pending_resend_provider_events()
from public, anon, authenticated, service_role;

create trigger delivery_ledger_bind_pending_resend_events
after update of provider_result_id on public.delivery_ledger
for each row
when (new.provider_result_id is not null and new.provider_result_id is distinct from old.provider_result_id)
execute function public.bind_pending_resend_provider_events();

create function public.record_resend_provider_event(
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

  -- Serialize lookup and persistence with the ledger's provider-result trigger.
  -- A pre-persistence event remains unbound until mark_delivery_sent records its ID.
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
       or v_existing.delivery_ledger_id is distinct from v_delivery_ledger_id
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

-- Preserve PR #45's lock order and revalidate suppression under the same
-- per-member advisory lock used by provider-event ingestion.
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
  v_recipient_suppressed boolean := false;
  v_soft_bounce_cooldown boolean := false;
  v_transport_started_previously boolean := false;
  v_now timestamptz;
  v_started_at timestamptz;
  v_recipient_email text;
  v_recipient_confirmed boolean := false;
begin
  if p_job_id is null or p_claim_token is null then
    raise exception 'A job ID and claim token are required.' using errcode = '22023';
  end if;

  select dl.user_id, dl.kind
  into v_user_id, v_kind
  from public.delivery_ledger dl
  where dl.id = p_job_id;

  if not found or v_user_id is null then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  select nullif(btrim(u.email), ''), u.email_confirmed_at is not null
  into v_recipient_email, v_recipient_confirmed
  from auth.users u
  where u.id = v_user_id
  for share;

  if not found then
    raise exception 'Delivery recipient is unavailable.' using errcode = '42501';
  end if;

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

  v_transport_started_previously := v_job.transport_started_at is not null;
  v_now := clock_timestamp();
  if v_job.claim_expires_at <= v_now then
    raise exception 'Delivery claim is not authorized.' using errcode = '42501';
  end if;

  -- Event ingestion takes this same lock before writing suppression. If the
  -- event commits first, this send is cancelled; if this commits first, the
  -- already-authorized provider request may finish but later sends are blocked.
  perform pg_advisory_xact_lock(hashtextextended(v_user_id::text, 0));

  select exists (
    select 1
    from public.delivery_recipient_suppressions s
    where s.user_id = v_user_id
  ) into v_recipient_suppressed;

  select exists (
    select 1
    from public.delivery_recipient_soft_bounce_cooldowns c
    where c.user_id = v_user_id
      and c.cooldown_until > clock_timestamp()
  ) into v_soft_bounce_cooldown;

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

  v_authorized := v_authorized
    and not v_recipient_suppressed
    and not v_soft_bounce_cooldown;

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
      error_code = case
        when v_recipient_suppressed then 'provider_recipient_suppressed'
        when v_soft_bounce_cooldown then 'provider_soft_bounce_cooldown'
        else 'authorization_revoked'
      end,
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
    'recipient_email', v_recipient_email,
    'transport_started_previously', v_transport_started_previously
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
