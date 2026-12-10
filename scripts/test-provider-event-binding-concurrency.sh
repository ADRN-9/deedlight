#!/usr/bin/env bash
set -eEuo pipefail
trap 'status=$?; echo "provider-event binding regression failed at line ${LINENO}: ${BASH_COMMAND} (exit ${status})" >&2' ERR

: "$DATABASE_URL"
if [[ "$DEEDLIGHT_TEST_DISPOSABLE" != "1" ]]; then
  echo "Refusing provider-event concurrency tests: DEEDLIGHT_TEST_DISPOSABLE=1 is required." >&2
  exit 3
fi
command -v psql >/dev/null 2>&1 || { echo "psql is required" >&2; exit 2; }

readonly ADMIN_ID="00000000-0000-0000-0000-000000000007"
readonly TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
readonly PREFLIGHT="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -c "
select case
  when current_database()='deedlight_transport_test'
   and current_setting('server_version_num')::integer between 160000 and 169999
   and (select shobj_description(oid,'pg_database') from pg_database where datname=current_database())='DEEDLIGHT_DISPOSABLE_TEST_ONLY'
   and not exists (select 1 from auth.users where id between '00000000-0000-0000-0000-000000000031'::uuid and '00000000-0000-0000-0000-000000000037'::uuid)
  then 'approved' else 'rejected' end
")"
if [[ "$PREFLIGHT" != "approved" ]]; then
  echo "Refusing concurrency tests: wrong database, version, marker or synthetic identities." >&2
  exit 3
fi

run_sql() { psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 "$@"; }
run_named_sql() {
  local app="$1" output="$2"
  shift 2
  PGAPPNAME="$app" psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 "$@" >"$output" 2>&1
}
wait_for_advisory_blocker() {
  local waiting_app="$1" blocking_app="$2" count
  for _ in $(seq 1 1000); do
    count="$(run_sql -c "select count(*) from pg_stat_activity waiting join pg_locks pending on pending.pid=waiting.pid and pending.locktype='advisory' and not pending.granted where waiting.application_name='$waiting_app' and exists (select 1 from pg_stat_activity blocker where blocker.pid=any(pg_blocking_pids(waiting.pid)) and blocker.application_name='$blocking_app')")"
    if [[ "$count" =~ ^[1-9][0-9]*$ ]]; then return 0; fi
    sleep 0.05
  done
  echo "Timed out waiting for $waiting_app to wait on the member advisory lock held by $blocking_app." >&2
  run_sql -c "select application_name,state,wait_event_type,wait_event,left(query,180) from pg_stat_activity where application_name like 'deedlight-%'" >&2 || true
  return 1
}
create_barrier() { run_sql -c "insert into public.deedlight_test_barriers(barrier_name,released) values ('$1',false) on conflict (barrier_name) do update set released=false"; }
release_barrier() { run_sql -c "update public.deedlight_test_barriers set released=true where barrier_name='$1'"; }
wait_for_activity() {
  local app="$1" fragment="$2" mode="$3" count
  for _ in $(seq 1 1000); do
    count="$(run_sql -c "select count(*) from pg_stat_activity where application_name='$app' and query ilike '%$fragment%' and (('$mode'='lock' and wait_event_type='Lock') or ('$mode'='sleep' and state='active' and wait_event='PgSleep'))")"
    if [[ "$count" =~ ^[1-9][0-9]*$ ]]; then return 0; fi
    sleep 0.05
  done
  echo "Timed out waiting for PostgreSQL session $app ($mode, $fragment)." >&2
  run_sql -c "select application_name,state,wait_event_type,wait_event,left(query,180) from pg_stat_activity where application_name like 'deedlight-%'" >&2 || true
  return 1
}
create_claimed_job() {
  local user_id="$1" key="$2" result
  result="$(run_sql -c "insert into public.delivery_ledger(user_id,kind,delivery_key,scheduled_for,state,claimed_at,claim_token,claim_expires_at,attempt_count) values ('$user_id'::uuid,'weekly_newsletter','$key',clock_timestamp()-interval '1 day','claimed',clock_timestamp(),gen_random_uuid(),clock_timestamp()+interval '10 minutes',1) returning id::text || '|' || claim_token::text")"
  [[ "$result" == *"|"* ]] || { echo "Could not create claimed job: $result" >&2; exit 1; }
  printf '%s\n' "$result"
}
create_daily_job() {
  local user_id="$1" offset="$2" result
  result="$(run_sql <<SQL
insert into public.daily_reminder_preferences(user_id,daily_enabled,reminder_time,timezone)
values ('$user_id'::uuid,true,'00:00','UTC')
on conflict (user_id) do update set daily_enabled=true,reminder_time='00:00',timezone='UTC';
with due as (select timezone('UTC',clock_timestamp())::date - $offset::integer as day),
inserted as (
 insert into public.delivery_ledger(user_id,kind,delivery_key,scheduled_for,state,claimed_at,claim_token,claim_expires_at,attempt_count)
 select '$user_id'::uuid,'daily_reminder','daily:'||due.day::text,(due.day::timestamp+time '00:00') at time zone 'UTC',
   'claimed',clock_timestamp(),gen_random_uuid(),clock_timestamp()+interval '10 minutes',1
 from due returning id,claim_token
)
select id::text||'|'||claim_token::text from inserted;
SQL
)"
  [[ "$result" == *"|"* ]] || { echo "Could not create daily claimed job: $result" >&2; exit 1; }
  printf '%s\n' "$result"
}
set_switch() {
  local enabled="$1" reason="$2"
  run_sql <<SQL
select set_config('request.jwt.claim.sub','$ADMIN_ID',false);
set role authenticated;
select public.set_delivery_enabled($enabled,'$reason');
reset role;
SQL
}
assert_value() {
  local sql="$1" expected="$2" actual
  actual="$(run_sql -c "$sql")"
  [[ "$actual" == "$expected" ]] || { echo "Expected $expected, got $actual: $sql" >&2; exit 1; }
}

run_sql <<'SQL'
insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data) values
 ('00000000-0000-0000-0000-000000000031','binding-event-first@example.test',clock_timestamp(),'{"display_name":"Binding Event First"}'),
 ('00000000-0000-0000-0000-000000000032','binding-send-first@example.test',clock_timestamp(),'{"display_name":"Binding Send First"}'),
 ('00000000-0000-0000-0000-000000000033','binding-duplicate@example.test',clock_timestamp(),'{"display_name":"Binding Duplicate"}'),
 ('00000000-0000-0000-0000-000000000034','switch-transport-first@example.test',clock_timestamp(),'{"display_name":"Switch Transport First"}'),
 ('00000000-0000-0000-0000-000000000035','switch-admin-first@example.test',clock_timestamp(),'{"display_name":"Switch Admin First"}'),
 ('00000000-0000-0000-0000-000000000036','stale-lease-reclaim@example.test',clock_timestamp(),'{"display_name":"Stale Lease Reclaim"}'),
 ('00000000-0000-0000-0000-000000000037','lock-inversion@example.test',clock_timestamp(),'{"display_name":"Lock Inversion"}');
SQL

JOB="$(create_claimed_job '00000000-0000-0000-0000-000000000031' 'weekly:binding-event-first')"
JOB_ID="$(cut -d '|' -f1 <<< "$JOB")"
TOKEN="$(cut -d '|' -f2 <<< "$JOB")"
create_barrier "binding-event-first"
run_sql <<'SQL'
create or replace function public.deedlight_hold_provider_event_insert()
returns trigger language plpgsql security definer set search_path=public,pg_temp
as $$
begin
  if new.provider_event_id like 'deedlight-concurrency-%' then
    perform public.test_wait_for_barrier(tg_argv[0]);
  end if;
  return new;
end;
$$;
create trigger deedlight_hold_provider_event_insert
after insert on public.delivery_provider_events
for each row execute function public.deedlight_hold_provider_event_insert('binding-event-first');
SQL
run_named_sql "deedlight-binding-event-first" "$TMP_DIR/event-first.out" <<'SQL' &
begin;
set role service_role;
select public.record_resend_provider_event('deedlight-concurrency-event-first','email.complained','deedlight-resend-event-first','binding-event-first@example.test',null,clock_timestamp());
reset role;
commit;
SQL
EVENT_PID=$!
wait_for_activity "deedlight-binding-event-first" "record_resend_provider_event" sleep
run_named_sql "deedlight-binding-event-first-mark" "$TMP_DIR/event-first-mark.out" <<SQL &
begin;
set role service_role;
select public.mark_delivery_sent('$JOB_ID'::uuid,'$TOKEN'::uuid,'deedlight-resend-event-first');
reset role;
commit;
SQL
MARK_PID=$!
wait_for_activity "deedlight-binding-event-first-mark" "mark_delivery_sent" lock
release_barrier "binding-event-first"
wait "$EVENT_PID"
wait "$MARK_PID"
grep -Fq '"status": "recorded"' "$TMP_DIR/event-first.out" || { cat "$TMP_DIR/event-first.out" >&2; exit 1; }
assert_value "select count(*) from public.delivery_provider_events where provider_event_id='deedlight-concurrency-event-first' and delivery_ledger_id='$JOB_ID'::uuid and recipient_user_id='00000000-0000-0000-0000-000000000031'::uuid" "1"
assert_value "select count(*) from public.delivery_recipient_suppressions where user_id='00000000-0000-0000-0000-000000000031'::uuid and reason='complaint'" "1"
run_sql -c "drop trigger deedlight_hold_provider_event_insert on public.delivery_provider_events; drop function public.deedlight_hold_provider_event_insert()"

JOB="$(create_claimed_job '00000000-0000-0000-0000-000000000032' 'weekly:binding-send-first')"
JOB_ID="$(cut -d '|' -f1 <<< "$JOB")"
TOKEN="$(cut -d '|' -f2 <<< "$JOB")"
create_barrier "binding-send-first"
run_sql <<'SQL'
create or replace function public.deedlight_hold_after_provider_binding()
returns trigger language plpgsql security definer set search_path=public,pg_temp
as $$
begin
  if new.provider_result_id='deedlight-resend-send-first' then
    perform public.test_wait_for_barrier('binding-send-first');
  end if;
  return new;
end;
$$;
create trigger zz_deedlight_hold_after_provider_binding
after update of provider_result_id on public.delivery_ledger
for each row execute function public.deedlight_hold_after_provider_binding();
SQL
run_named_sql "deedlight-binding-send-first-mark" "$TMP_DIR/send-first-mark.out" <<SQL &
begin;
set role service_role;
select public.mark_delivery_sent('$JOB_ID'::uuid,'$TOKEN'::uuid,'deedlight-resend-send-first');
reset role;
commit;
SQL
MARK_PID=$!
wait_for_activity "deedlight-binding-send-first-mark" "mark_delivery_sent" sleep
run_named_sql "deedlight-binding-send-first-webhook" "$TMP_DIR/send-first-webhook.out" <<'SQL' &
begin;
set role service_role;
select public.record_resend_provider_event('deedlight-concurrency-send-first','email.complained','deedlight-resend-send-first','binding-send-first@example.test',null,clock_timestamp());
reset role;
commit;
SQL
EVENT_PID=$!
wait_for_activity "deedlight-binding-send-first-webhook" "record_resend_provider_event" lock
release_barrier "binding-send-first"
wait "$MARK_PID"
wait "$EVENT_PID"
assert_value "select count(*) from public.delivery_provider_events where provider_event_id='deedlight-concurrency-send-first' and delivery_ledger_id='$JOB_ID'::uuid and recipient_user_id='00000000-0000-0000-0000-000000000032'::uuid" "1"
assert_value "select count(*) from public.delivery_recipient_suppressions where user_id='00000000-0000-0000-0000-000000000032'::uuid and reason='complaint'" "1"
run_sql -c "drop trigger zz_deedlight_hold_after_provider_binding on public.delivery_ledger; drop function public.deedlight_hold_after_provider_binding()"

create_barrier "binding-duplicate"
run_sql <<'SQL'
create or replace function public.deedlight_hold_provider_event_insert()
returns trigger language plpgsql security definer set search_path=public,pg_temp
as $$
begin
  if new.provider_event_id='deedlight-concurrency-duplicate' then
    perform public.test_wait_for_barrier('binding-duplicate');
  end if;
  return new;
end;
$$;
create trigger deedlight_hold_provider_event_insert
after insert on public.delivery_provider_events
for each row execute function public.deedlight_hold_provider_event_insert();
SQL
run_named_sql "deedlight-binding-duplicate-first" "$TMP_DIR/duplicate-first.out" <<'SQL' &
begin;
set role service_role;
select public.record_resend_provider_event('deedlight-concurrency-duplicate','email.delivered','deedlight-resend-duplicate','binding-duplicate@example.test',null,'2026-12-10T00:00:00Z'::timestamptz);
reset role;
commit;
SQL
FIRST_PID=$!
wait_for_activity "deedlight-binding-duplicate-first" "record_resend_provider_event" sleep
run_named_sql "deedlight-binding-duplicate-second" "$TMP_DIR/duplicate-second.out" <<'SQL' &
begin;
set role service_role;
select public.record_resend_provider_event('deedlight-concurrency-duplicate','email.delivered','deedlight-resend-duplicate','binding-duplicate@example.test',null,'2026-12-10T00:00:00Z'::timestamptz);
reset role;
commit;
SQL
SECOND_PID=$!
wait_for_activity "deedlight-binding-duplicate-second" "record_resend_provider_event" lock
release_barrier "binding-duplicate"
wait "$FIRST_PID"
wait "$SECOND_PID"
grep -Fq '"status": "duplicate"' "$TMP_DIR/duplicate-second.out" || { cat "$TMP_DIR/duplicate-second.out" >&2; exit 1; }
assert_value "select count(*) from public.delivery_provider_events where provider_event_id='deedlight-concurrency-duplicate'" "1"

create_barrier "binding-conflict"
run_sql <<'SQL'
create or replace function public.deedlight_hold_provider_event_insert()
returns trigger language plpgsql security definer set search_path=public,pg_temp
as $$
begin
  if new.provider_event_id='deedlight-concurrency-conflict' then
    perform public.test_wait_for_barrier('binding-conflict');
  end if;
  return new;
end;
$$;
SQL
run_named_sql "deedlight-binding-conflict-first" "$TMP_DIR/conflict-first.out" <<'SQL' &
begin;
set role service_role;
select public.record_resend_provider_event('deedlight-concurrency-conflict','email.delivered','deedlight-resend-conflict','binding-duplicate@example.test',null,'2026-12-10T00:00:00Z'::timestamptz);
reset role;
commit;
SQL
FIRST_PID=$!
wait_for_activity "deedlight-binding-conflict-first" "record_resend_provider_event" sleep
run_named_sql "deedlight-binding-conflict-second" "$TMP_DIR/conflict-second.out" <<'SQL' &
begin;
set role service_role;
select public.record_resend_provider_event('deedlight-concurrency-conflict','email.complained','deedlight-resend-conflict','binding-duplicate@example.test',null,'2026-12-10T00:00:00Z'::timestamptz);
reset role;
commit;
SQL
CONFLICT_PID=$!
wait_for_activity "deedlight-binding-conflict-second" "record_resend_provider_event" lock
release_barrier "binding-conflict"
wait "$FIRST_PID"
echo "provider-event binding: first conflicting-identity transaction committed"
if wait "$CONFLICT_PID"; then echo "Conflicting provider event identity unexpectedly succeeded." >&2; exit 1; fi
grep -Fq "Provider event ID was reused with different content" "$TMP_DIR/conflict-second.out" || { cat "$TMP_DIR/conflict-second.out" >&2; exit 1; }
echo "provider-event binding: conflicting identity rejected"
assert_value "select count(*) from public.delivery_provider_events where provider_event_id='deedlight-concurrency-conflict'" "1"
run_sql -c "drop trigger deedlight_hold_provider_event_insert on public.delivery_provider_events; drop function public.deedlight_hold_provider_event_insert()"


# A malformed duplicate event ID with a different provider-email ID must not
# deadlock pending-event binding. The binder must wait for the member lock
# before it can lock the existing event row.
LOCK_JOB="$(create_claimed_job '00000000-0000-0000-0000-000000000037' 'weekly:lock-inversion-a')"
LOCK_JOB_ID="$(cut -d '|' -f1 <<< "$LOCK_JOB")"
LOCK_TOKEN="$(cut -d '|' -f2 <<< "$LOCK_JOB")"
LOCK_B_JOB_ID="$(run_sql -c "insert into public.delivery_ledger(user_id,kind,delivery_key,scheduled_for,state,attempt_count,sent_at,provider_result_id) values ('00000000-0000-0000-0000-000000000037','weekly_newsletter','weekly:lock-inversion-b',clock_timestamp()-interval '1 day','sent',1,clock_timestamp(),'deedlight-resend-lock-inversion-b') returning id::text")"
run_sql <<'SQL'
set role service_role;
select public.record_resend_provider_event(
  'deedlight-concurrency-lock-inversion',
  'email.bounced',
  'deedlight-resend-lock-inversion-a',
  'lock-inversion@example.test',
  'hard',
  '2026-12-10T00:00:00Z'::timestamptz
);
reset role;
SQL
create_barrier "binding-lock-inversion"
run_named_sql "deedlight-binding-lock-inversion-webhook" "$TMP_DIR/lock-inversion-webhook.out" <<'SQL' &
begin;
select pg_advisory_xact_lock(hashtextextended('00000000-0000-0000-0000-000000000037'::uuid::text,0));
select public.test_wait_for_barrier('binding-lock-inversion');
set role service_role;
do $$
begin
  perform public.record_resend_provider_event(
    'deedlight-concurrency-lock-inversion',
    'email.bounced',
    'deedlight-resend-lock-inversion-b',
    'lock-inversion@example.test',
    'hard',
    '2026-12-10T00:00:00Z'::timestamptz
  );
  raise exception 'malformed duplicate provider-event identity unexpectedly succeeded';
exception when sqlstate '22000' then
  raise notice 'malformed duplicate provider-event identity rejected';
end;
$$;
reset role;
commit;
SQL
LOCK_WEBHOOK_PID=$!
wait_for_activity "deedlight-binding-lock-inversion-webhook" "test_wait_for_barrier" sleep
run_named_sql "deedlight-binding-lock-inversion-binder" "$TMP_DIR/lock-inversion-binder.out" <<SQL &
begin;
set role service_role;
select public.mark_delivery_sent('$LOCK_JOB_ID'::uuid,'$LOCK_TOKEN'::uuid,'deedlight-resend-lock-inversion-a');
reset role;
commit;
SQL
LOCK_BINDER_PID=$!
wait_for_advisory_blocker "deedlight-binding-lock-inversion-binder" "deedlight-binding-lock-inversion-webhook"
release_barrier "binding-lock-inversion"
wait "$LOCK_WEBHOOK_PID"
wait "$LOCK_BINDER_PID"
grep -Fq 'malformed duplicate provider-event identity rejected' "$TMP_DIR/lock-inversion-webhook.out" || { cat "$TMP_DIR/lock-inversion-webhook.out" >&2; exit 1; }
assert_value "select count(*) from public.delivery_provider_events where provider_event_id='deedlight-concurrency-lock-inversion'" "1"
assert_value "select count(*) from public.delivery_provider_events e join public.delivery_ledger dl on dl.id=e.delivery_ledger_id where e.provider_event_id='deedlight-concurrency-lock-inversion' and e.provider_email_id='deedlight-resend-lock-inversion-a' and e.delivery_ledger_id='$LOCK_JOB_ID'::uuid and e.recipient_user_id='00000000-0000-0000-0000-000000000037'::uuid and e.event_type='email.bounced' and e.bounce_class='hard' and dl.user_id='00000000-0000-0000-0000-000000000037'::uuid and dl.provider_result_id='deedlight-resend-lock-inversion-a'" "1"
assert_value "select count(*) from public.delivery_ledger where id='$LOCK_B_JOB_ID'::uuid and user_id='00000000-0000-0000-0000-000000000037'::uuid and state='sent' and provider_result_id='deedlight-resend-lock-inversion-b'" "1"
assert_value "select count(*) from public.delivery_provider_events where provider_email_id='deedlight-resend-lock-inversion-b' or delivery_ledger_id='$LOCK_B_JOB_ID'::uuid" "0"
assert_value "select count(*) from public.delivery_recipient_suppressions s join public.delivery_provider_events e on e.id=s.source_event_id where s.user_id='00000000-0000-0000-0000-000000000037'::uuid and s.reason='hard_bounce' and e.provider_event_id='deedlight-concurrency-lock-inversion' and e.provider_email_id='deedlight-resend-lock-inversion-a'" "1"
assert_value "select count(*) from public.delivery_recipient_suppressions where user_id='00000000-0000-0000-0000-000000000037'::uuid" "1"
assert_value "select count(*) from pg_stat_activity where application_name in ('deedlight-binding-lock-inversion-webhook','deedlight-binding-lock-inversion-binder')" "0"
echo "provider-event binding: malformed duplicate identity rejected after member-lock wait without deadlock"

set_switch true "Enable switch for transport-first concurrency test."
JOB="$(create_daily_job '00000000-0000-0000-0000-000000000034' 1)"
JOB_ID="$(cut -d '|' -f1 <<< "$JOB")"
TOKEN="$(cut -d '|' -f2 <<< "$JOB")"
create_barrier "switch-transport-first"
run_sql <<'SQL'
create or replace function public.deedlight_hold_transport_marker()
returns trigger language plpgsql security definer set search_path=public,pg_temp
as $$
begin
  if old.transport_started_at is null and new.transport_started_at is not null then
    perform public.test_wait_for_barrier('switch-transport-first');
  end if;
  return new;
end;
$$;
create trigger zz_deedlight_hold_transport_marker
after update of transport_started_at on public.delivery_ledger
for each row execute function public.deedlight_hold_transport_marker();
SQL
run_named_sql "deedlight-switch-transport-first" "$TMP_DIR/switch-transport-first.out" <<SQL &
begin;
set role service_role;
select public.begin_delivery_transport('$JOB_ID'::uuid,'$TOKEN'::uuid);
reset role;
commit;
SQL
TRANSPORT_PID=$!
wait_for_activity "deedlight-switch-transport-first" "begin_delivery_transport" sleep
run_named_sql "deedlight-switch-transport-first-disable" "$TMP_DIR/switch-transport-first-disable.out" <<'SQL' &
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000007',false);
set role authenticated;
select public.set_delivery_enabled(false,'Disable after transport-first concurrency test.');
reset role;
SQL
DISABLE_PID=$!
wait_for_activity "deedlight-switch-transport-first-disable" "set_delivery_enabled" lock
release_barrier "switch-transport-first"
wait "$TRANSPORT_PID"
wait "$DISABLE_PID"
grep -Fq '"outcome": "started"' "$TMP_DIR/switch-transport-first.out" || { cat "$TMP_DIR/switch-transport-first.out" >&2; exit 1; }
assert_value "select (enabled is false)::text from public.delivery_runtime_control where singleton_id=true" "true"
run_sql -c "drop trigger zz_deedlight_hold_transport_marker on public.delivery_ledger; drop function public.deedlight_hold_transport_marker()"

set_switch true "Enable switch for admin-first concurrency test."
JOB="$(create_daily_job '00000000-0000-0000-0000-000000000035' 2)"
JOB_ID="$(cut -d '|' -f1 <<< "$JOB")"
TOKEN="$(cut -d '|' -f2 <<< "$JOB")"
create_barrier "switch-admin-first"
run_sql <<'SQL'
create or replace function public.deedlight_hold_switch_transition()
returns trigger language plpgsql security definer set search_path=public,pg_temp
as $$
begin
  if old.enabled is distinct from new.enabled and new.enabled is false then
    perform public.test_wait_for_barrier('switch-admin-first');
  end if;
  return new;
end;
$$;
create trigger aa_deedlight_hold_switch_transition
before update on public.delivery_runtime_control
for each row execute function public.deedlight_hold_switch_transition();
SQL
run_named_sql "deedlight-switch-admin-first" "$TMP_DIR/switch-admin-first.out" <<'SQL' &
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000007',false);
set role authenticated;
select public.set_delivery_enabled(false,'Disable before transport authorization concurrency test.');
reset role;
SQL
DISABLE_PID=$!
wait_for_activity "deedlight-switch-admin-first" "set_delivery_enabled" sleep
run_named_sql "deedlight-switch-admin-first-transport" "$TMP_DIR/switch-admin-first-transport.out" <<SQL &
begin;
set role service_role;
select public.begin_delivery_transport('$JOB_ID'::uuid,'$TOKEN'::uuid);
reset role;
commit;
SQL
TRANSPORT_PID=$!
wait_for_activity "deedlight-switch-admin-first-transport" "begin_delivery_transport" lock
release_barrier "switch-admin-first"
wait "$DISABLE_PID"
wait "$TRANSPORT_PID"
grep -Fq '"outcome": "paused"' "$TMP_DIR/switch-admin-first-transport.out" || { cat "$TMP_DIR/switch-admin-first-transport.out" >&2; exit 1; }
assert_value "select (state='queued' and transport_started_at is null and claim_token is null)::text from public.delivery_ledger where id='$JOB_ID'::uuid" "true"
assert_value "select (enabled is false)::text from public.delivery_runtime_control where singleton_id=true" "true"
run_sql -c "drop trigger aa_deedlight_hold_switch_transition on public.delivery_runtime_control; drop function public.deedlight_hold_switch_transition()"

# Two concurrent administrative transitions serialize and retain both audit events.
set_switch true "Enable switch for concurrent admin transition test."
create_barrier "switch-transition-pair"
run_sql <<'SQL'
create or replace function public.deedlight_hold_switch_pair()
returns trigger language plpgsql security definer set search_path=public,pg_temp
as $$
begin
  if old.enabled is distinct from new.enabled then
    perform public.test_wait_for_barrier('switch-transition-pair');
  end if;
  return new;
end;
$$;
create trigger aa_deedlight_hold_switch_pair
before update on public.delivery_runtime_control
for each row execute function public.deedlight_hold_switch_pair();
SQL
run_named_sql "deedlight-switch-transition-first" "$TMP_DIR/switch-transition-first.out" <<'SQL' &
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000007',false);
set role authenticated;
select public.set_delivery_enabled(false,'Concurrent switch transition first.');
reset role;
SQL
SWITCH_FIRST_PID=$!
wait_for_activity "deedlight-switch-transition-first" "set_delivery_enabled" sleep
run_named_sql "deedlight-switch-transition-second" "$TMP_DIR/switch-transition-second.out" <<'SQL' &
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000007',false);
set role authenticated;
select public.set_delivery_enabled(true,'Concurrent switch transition second.');
reset role;
SQL
SWITCH_SECOND_PID=$!
wait_for_activity "deedlight-switch-transition-second" "set_delivery_enabled" lock
release_barrier "switch-transition-pair"
wait "$SWITCH_FIRST_PID"
wait "$SWITCH_SECOND_PID"
assert_value "select (enabled is true)::text from public.delivery_runtime_control where singleton_id=true" "true"
assert_value "select count(*) from public.delivery_runtime_control_events where reason in ('Concurrent switch transition first.','Concurrent switch transition second.')" "2"
run_sql -c "drop trigger aa_deedlight_hold_switch_pair on public.delivery_runtime_control; drop function public.deedlight_hold_switch_pair()"

# Reclaim an expired lease with migration 026, then reject its former claim token.
set_switch true "Enable switch for stale-token reclaim test."
JOB="$(create_daily_job '00000000-0000-0000-0000-000000000036' 3)"
JOB_ID="$(cut -d '|' -f1 <<< "$JOB")"
TOKEN="$(cut -d '|' -f2 <<< "$JOB")"
run_sql -c "update public.delivery_ledger set claim_expires_at=clock_timestamp()-interval '1 second' where id='$JOB_ID'::uuid and claim_token='$TOKEN'::uuid"
RECLAIMED="$(run_sql <<SQL
set role service_role;
select job_id::text||'|'||claim_token::text
from public.claim_delivery_jobs(clock_timestamp(),100)
where job_id='$JOB_ID'::uuid;
reset role;
SQL
)"
NEW_TOKEN="$(cut -d '|' -f2 <<< "$RECLAIMED")"
[[ -n "$NEW_TOKEN" && "$NEW_TOKEN" != "$TOKEN" ]] || { echo "Expired delivery lease was not reclaimed with a new token." >&2; exit 1; }
BEFORE_STALE_SENT="$(run_sql -c "select md5(to_jsonb(dl)::text) from public.delivery_ledger dl where id='$JOB_ID'::uuid")"
if run_named_sql "deedlight-stale-old-token" "$TMP_DIR/stale-old-token.out" <<SQL
\set VERBOSITY verbose
begin;
set role service_role;
select public.mark_delivery_sent('$JOB_ID'::uuid,'$TOKEN'::uuid,'deedlight-stale-old-token');
reset role;
commit;
SQL
then
  echo "Stale pre-reclaim token unexpectedly authorized mark_delivery_sent." >&2
  exit 1
fi
grep -Fq "42501" "$TMP_DIR/stale-old-token.out" || { cat "$TMP_DIR/stale-old-token.out" >&2; exit 1; }
AFTER_STALE_SENT="$(run_sql -c "select md5(to_jsonb(dl)::text) from public.delivery_ledger dl where id='$JOB_ID'::uuid")"
[[ "$BEFORE_STALE_SENT" == "$AFTER_STALE_SENT" ]] || { echo "Stale mark_delivery_sent changed the reclaimed ledger row." >&2; exit 1; }
assert_value "select (state='claimed' and claim_token='$NEW_TOKEN'::uuid and claim_expires_at>clock_timestamp())::text from public.delivery_ledger where id='$JOB_ID'::uuid" "true"
assert_value "set role service_role; select public.authorize_delivery_job('$JOB_ID'::uuid,'$NEW_TOKEN'::uuid)::text; reset role;" "true"

reclaim_expired_job() {
  local job_id="$1" old_token="$2" result reclaimed_token
  run_sql -c "update public.delivery_ledger set claim_expires_at=clock_timestamp()-interval '1 second' where id='$job_id'::uuid and claim_token='$old_token'::uuid"
  result="$(run_sql <<SQL
set role service_role;
select job_id::text||'|'||claim_token::text
from public.claim_delivery_jobs(clock_timestamp(),100)
where job_id='$job_id'::uuid;
reset role;
SQL
)"
  [[ "$result" == *"|"* ]] || { echo "Expired job $job_id was not reclaimed." >&2; exit 1; }
  reclaimed_token="$(cut -d '|' -f2 <<< "$result")"
  [[ -n "$reclaimed_token" && "$reclaimed_token" != "$old_token" ]] || { echo "Expired job $job_id did not receive a new claim token." >&2; exit 1; }
  printf '%s\n' "$job_id|$reclaimed_token"
}

assert_stale_token_rejected() {
  local label="$1" job_id="$2" old_token="$3" current_token="$4" statement="$5"
  local output before after
  output="$TMP_DIR/$label.out"
  before="$(run_sql -c "select md5(to_jsonb(dl)::text) from public.delivery_ledger dl where id='$job_id'::uuid")"
  if run_named_sql "deedlight-$label" "$output" <<SQL
\set VERBOSITY verbose
begin;
set role service_role;
$statement
reset role;
commit;
SQL
  then
    echo "Stale pre-reclaim token unexpectedly authorized $label." >&2
    exit 1
  fi
  grep -Fq "42501" "$output" || { cat "$output" >&2; exit 1; }
  after="$(run_sql -c "select md5(to_jsonb(dl)::text) from public.delivery_ledger dl where id='$job_id'::uuid")"
  [[ "$before" == "$after" ]] || { echo "Stale $label changed the reclaimed ledger row." >&2; exit 1; }
  assert_value "select (state='claimed' and claim_token='$current_token'::uuid and claim_expires_at>clock_timestamp())::text from public.delivery_ledger where id='$job_id'::uuid" "true"
  assert_value "set role service_role; select public.authorize_delivery_job('$job_id'::uuid,'$current_token'::uuid)::text; reset role;" "true"
  after="$(run_sql -c "select md5(to_jsonb(dl)::text) from public.delivery_ledger dl where id='$job_id'::uuid")"
  [[ "$before" == "$after" ]] || { echo "Current-token authorization unexpectedly changed the ledger row for $label." >&2; exit 1; }
  echo "stale-token reclaim: $label rejected T1 and preserved T2"
}

JOB="$(create_daily_job '00000000-0000-0000-0000-000000000036' 4)"
IFS='|' read -r JOB_ID TOKEN <<< "$JOB"
RECLAIMED="$(reclaim_expired_job "$JOB_ID" "$TOKEN")"
NEW_TOKEN="$(cut -d '|' -f2 <<< "$RECLAIMED")"
assert_stale_token_rejected "stale-authorize-after-reclaim" "$JOB_ID" "$TOKEN" "$NEW_TOKEN" "select public.authorize_delivery_job('$JOB_ID'::uuid,'$TOKEN'::uuid);"

JOB="$(create_daily_job '00000000-0000-0000-0000-000000000036' 5)"
IFS='|' read -r JOB_ID TOKEN <<< "$JOB"
RECLAIMED="$(reclaim_expired_job "$JOB_ID" "$TOKEN")"
NEW_TOKEN="$(cut -d '|' -f2 <<< "$RECLAIMED")"
assert_stale_token_rejected "stale-begin-transport-after-reclaim" "$JOB_ID" "$TOKEN" "$NEW_TOKEN" "select public.begin_delivery_transport('$JOB_ID'::uuid,'$TOKEN'::uuid);"

JOB="$(create_daily_job '00000000-0000-0000-0000-000000000036' 6)"
IFS='|' read -r JOB_ID TOKEN <<< "$JOB"
RECLAIMED="$(reclaim_expired_job "$JOB_ID" "$TOKEN")"
NEW_TOKEN="$(cut -d '|' -f2 <<< "$RECLAIMED")"
assert_stale_token_rejected "stale-retry-after-reclaim" "$JOB_ID" "$TOKEN" "$NEW_TOKEN" "select public.retry_delivery_job('$JOB_ID'::uuid,'$TOKEN'::uuid,clock_timestamp()+interval '1 hour','stale_token_test');"

JOB="$(create_daily_job '00000000-0000-0000-0000-000000000036' 7)"
IFS='|' read -r JOB_ID TOKEN <<< "$JOB"
RECLAIMED="$(reclaim_expired_job "$JOB_ID" "$TOKEN")"
NEW_TOKEN="$(cut -d '|' -f2 <<< "$RECLAIMED")"
assert_stale_token_rejected "stale-failed-after-reclaim" "$JOB_ID" "$TOKEN" "$NEW_TOKEN" "select public.mark_delivery_failed('$JOB_ID'::uuid,'$TOKEN'::uuid,'stale_token_test');"

JOB="$(create_daily_job '00000000-0000-0000-0000-000000000036' 8)"
IFS='|' read -r JOB_ID TOKEN <<< "$JOB"
RECLAIMED="$(reclaim_expired_job "$JOB_ID" "$TOKEN")"
NEW_TOKEN="$(cut -d '|' -f2 <<< "$RECLAIMED")"
assert_stale_token_rejected "stale-release-after-reclaim" "$JOB_ID" "$TOKEN" "$NEW_TOKEN" "select public.release_delivery_claim('$JOB_ID'::uuid,'$TOKEN'::uuid,false);"


set_switch false "Restore disabled state after concurrency regression tests."
run_sql <<'SQL'
delete from public.delivery_recipient_suppressions
where user_id in ('00000000-0000-0000-0000-000000000031','00000000-0000-0000-0000-000000000032','00000000-0000-0000-0000-000000000037');
delete from public.delivery_provider_events where provider_event_id like 'deedlight-concurrency-%';
delete from public.delivery_ledger
where user_id between '00000000-0000-0000-0000-000000000031'::uuid and '00000000-0000-0000-0000-000000000037'::uuid;
delete from public.daily_reminder_preferences
where user_id in ('00000000-0000-0000-0000-000000000034','00000000-0000-0000-0000-000000000035','00000000-0000-0000-0000-000000000036');
delete from auth.users
where id between '00000000-0000-0000-0000-000000000031'::uuid and '00000000-0000-0000-0000-000000000037'::uuid;
delete from public.deedlight_test_barriers where barrier_name like 'binding-%' or barrier_name like 'switch-%';
SQL

echo "provider-event binding concurrency: PASS"
echo "Verified: webhook/mark_delivery_sent in both orders, duplicate and conflicting event identities, malformed duplicate lock ordering, concurrent switch transitions, both switch/transport orders, and stale-token rejection for all six reclaimed-claim operations."
