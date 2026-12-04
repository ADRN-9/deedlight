#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to a disposable PostgreSQL test database}"
command -v psql >/dev/null 2>&1 || {
  echo "psql is required for two-session concurrency tests" >&2
  exit 2
}

readonly USER_ID="00000000-0000-0000-0000-000000000002"
readonly DAILY_USER_ID="00000000-0000-0000-0000-000000000001"
readonly ADMIN_USER_ID="00000000-0000-0000-0000-000000000007"
readonly PSQL=(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1)
readonly TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

run_sql() {
  "${PSQL[@]}" "$@"
}

create_daily_claimed_job() {
  local offset="$1"
  local day
  local result
  day="$(run_sql -c "select (timezone('UTC', clock_timestamp())::date - ${offset}::integer)::text")"
  result="$(run_sql <<SQL
update public.daily_reminder_preferences
set daily_enabled = true, reminder_time = '00:00', timezone = 'UTC'
where user_id = '${DAILY_USER_ID}'::uuid;

insert into public.delivery_ledger (
  user_id, kind, delivery_key, scheduled_for
)
values (
  '${DAILY_USER_ID}'::uuid,
  'daily_reminder',
  'daily:' || '${day}',
  ('${day}'::date::timestamp at time zone 'UTC')
);

set role service_role;
select job_id::text || '|' || claim_token::text
from public.claim_delivery_jobs(clock_timestamp(), 100)
where delivery_key = 'daily:' || '${day}'
limit 1;
reset role;
SQL
)"
  if [[ "$result" != *"|"* ]]; then
    echo "Could not create and claim daily test job for $day: $result" >&2
    exit 1
  fi
  printf '%s\n' "$result"
}

revoke_daily_consent_while_holding_locks() {
  local output="$1"
  run_sql >"$output" 2>&1 <<SQL
begin;
select set_config('request.jwt.claim.sub', '${DAILY_USER_ID}', true);
set local role authenticated;
select public.set_daily_reminder_preference(false, '00:00', 'UTC');
select pg_sleep(1.5);
commit;
SQL
}

create_claimed_job() {
  local week="$1"
  local result
  result="$(run_sql <<SQL
insert into public.weekly_goodness_features (week_start)
values ('${week}'::date)
on conflict (week_start) do nothing;

update public.newsletter_preferences
set weekly_enabled = true,
    consented_at = coalesce(consented_at, clock_timestamp()),
    unsubscribed_at = null,
    consent_source = coalesce(consent_source, 'settings')
where user_id = '${USER_ID}'::uuid;

insert into public.delivery_ledger (
  user_id, kind, delivery_key, scheduled_for
)
values (
  '${USER_ID}'::uuid,
  'weekly_newsletter',
  'weekly:' || '${week}',
  clock_timestamp() - interval '1 second'
);

set role service_role;
select job_id::text || '|' || claim_token::text
from public.claim_delivery_jobs(clock_timestamp(), 100)
where delivery_key = 'weekly:' || '${week}'
limit 1;
reset role;
SQL
)"
  if [[ "$result" != *"|"* ]]; then
    echo "Could not create and claim weekly test job for $week: $result" >&2
    exit 1
  fi
  printf '%s\n' "$result"
}

assert_outcome() {
  local output="$1"
  local expected="$2"
  if ! grep -Fq "\"outcome\": \"$expected\"" "$output"; then
    echo "Expected atomic transport outcome '$expected'; got:" >&2
    cat "$output" >&2
    exit 1
  fi
}

start_transport_while_holding_locks() {
  local job_id="$1" token="$2" output="$3"
  run_sql >"$output" 2>&1 <<SQL
begin;
set local role service_role;
select public.begin_delivery_transport('${job_id}'::uuid, '${token}'::uuid);
select pg_sleep(1.5);
commit;
SQL
}

revoke_consent_while_holding_locks() {
  local output="$1"
  run_sql >"$output" 2>&1 <<SQL
begin;
select set_config('request.jwt.claim.sub', '${USER_ID}', true);
set local role authenticated;
select public.set_newsletter_preference(false);
select pg_sleep(1.5);
commit;
SQL
}

suspend_member_while_holding_lock() {
  local output="$1"
  run_sql >"$output" 2>&1 <<SQL
begin;
select set_config('request.jwt.claim.sub', '${ADMIN_USER_ID}', true);
set local role authenticated;
select public.set_member_suspension(
  '${USER_ID}'::uuid,
  true,
  'Concurrency harness suspension'
);
reset role;
select pg_sleep(1.5);
commit;
SQL
}

reset_member_state() {
  run_sql <<SQL
update public.profiles set is_suspended = false where user_id = '${USER_ID}'::uuid;
update public.newsletter_preferences
set weekly_enabled = true,
    consented_at = coalesce(consented_at, clock_timestamp()),
    unsubscribed_at = null,
    consent_source = coalesce(consent_source, 'settings')
where user_id = '${USER_ID}'::uuid;
update public.daily_reminder_preferences
set daily_enabled = true, reminder_time = '00:00', timezone = 'UTC'
where user_id = '${DAILY_USER_ID}'::uuid;
SQL
}

# Confirm direct mutation and browser RPC privileges are closed.
run_sql <<SQL
do \$\$
begin
  if has_table_privilege('service_role', 'public.daily_reminder_preferences', 'INSERT')
     or has_table_privilege('service_role', 'public.daily_reminder_preferences', 'UPDATE')
     or has_table_privilege('service_role', 'public.daily_reminder_preferences', 'DELETE')
     or has_table_privilege('service_role', 'public.newsletter_preferences', 'INSERT')
     or has_table_privilege('service_role', 'public.newsletter_preferences', 'UPDATE')
     or has_table_privilege('service_role', 'public.newsletter_preferences', 'DELETE') then
    raise exception 'service_role direct preference-table writes remain available';
  end if;
  if has_function_privilege('anon', 'public.begin_delivery_transport(uuid,uuid)', 'EXECUTE')
     or has_function_privilege('authenticated', 'public.begin_delivery_transport(uuid,uuid)', 'EXECUTE')
     or not has_function_privilege('service_role', 'public.begin_delivery_transport(uuid,uuid)', 'EXECUTE') then
    raise exception 'transport RPC execution boundary is incorrect';
  end if;
end;
\$\$;
SQL

# Ordering 1: revocation commits before transport obtains the profile lock.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-07")
revoke_consent_while_holding_locks "$TMP_DIR/revoke-first.out" &
first_pid=$!
sleep 0.2
run_sql >"$TMP_DIR/revoke-first-start.out" 2>&1 <<SQL
set role service_role;
select public.begin_delivery_transport('${job_id}'::uuid, '${token}'::uuid);
reset role;
SQL
wait "$first_pid"
assert_outcome "$TMP_DIR/revoke-first-start.out" "cancelled"

# Daily reminder consent uses the same profile -> preference -> ledger ordering.
reset_member_state
IFS='|' read -r job_id token < <(create_daily_claimed_job 1)
revoke_daily_consent_while_holding_locks "$TMP_DIR/daily-revoke-first.out" &
first_pid=$!
sleep 0.2
run_sql >"$TMP_DIR/daily-revoke-first-start.out" 2>&1 <<SQL
set role service_role;
select public.begin_delivery_transport('${job_id}'::uuid, '${token}'::uuid);
reset role;
SQL
wait "$first_pid"
assert_outcome "$TMP_DIR/daily-revoke-first-start.out" "cancelled"

# Daily transport-first ordering: preference revocation waits for the atomic start.
reset_member_state
IFS='|' read -r job_id token < <(create_daily_claimed_job 2)
start_transport_while_holding_locks "$job_id" "$token" "$TMP_DIR/daily-start-first.out" &
first_pid=$!
sleep 0.2
revoke_daily_consent_while_holding_locks "$TMP_DIR/daily-revoke-after-start.out" &
second_pid=$!
wait "$first_pid"
wait "$second_pid"
assert_outcome "$TMP_DIR/daily-start-first.out" "started"

# Ordering 2: transport obtains all locks first; revocation waits until commit.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-14")
start_transport_while_holding_locks "$job_id" "$token" "$TMP_DIR/start-first.out" &
first_pid=$!
sleep 0.2
revoke_consent_while_holding_locks "$TMP_DIR/revoke-after-start.out" &
second_pid=$!
wait "$first_pid"
wait "$second_pid"
assert_outcome "$TMP_DIR/start-first.out" "started"

# Ordering 3: suspension commits before transport obtains the profile lock.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-21")
suspend_member_while_holding_lock "$TMP_DIR/suspend-first.out" &
first_pid=$!
sleep 0.2
run_sql >"$TMP_DIR/suspend-first-start.out" 2>&1 <<SQL
set role service_role;
select public.begin_delivery_transport('${job_id}'::uuid, '${token}'::uuid);
reset role;
SQL
wait "$first_pid"
assert_outcome "$TMP_DIR/suspend-first-start.out" "cancelled"

# Ordering 4: transport obtains the profile lock first; suspension waits.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-28")
start_transport_while_holding_locks "$job_id" "$token" "$TMP_DIR/start-before-suspend.out" &
first_pid=$!
sleep 0.2
suspend_member_while_holding_lock "$TMP_DIR/suspend-after-start.out" &
second_pid=$!
wait "$first_pid"
wait "$second_pid"
assert_outcome "$TMP_DIR/start-before-suspend.out" "started"

# A lease that expires while transport waits for the profile lock must be rejected.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2027-01-04")
run_sql -c "update public.delivery_ledger set claim_expires_at = clock_timestamp() + interval '1 second' where id = '$job_id'::uuid and claim_token = '$token'::uuid"
run_sql >"$TMP_DIR/lease-lock-holder.out" 2>&1 <<SQL &
begin;
select user_id from public.profiles where user_id = '${USER_ID}'::uuid for update;
select pg_sleep(1.8);
commit;
SQL
first_pid=$!
sleep 0.2
if run_sql >"$TMP_DIR/expired-after-lock-wait.out" 2>&1 <<SQL
set role service_role;
select public.begin_delivery_transport('${job_id}'::uuid, '${token}'::uuid);
reset role;
SQL
then
  echo "Expired claim unexpectedly started transport after lock wait" >&2
  exit 1
fi
wait "$first_pid"
grep -Fq "Delivery claim is not authorized" "$TMP_DIR/expired-after-lock-wait.out"

# A stale token must fail while a separate logical job has a live lease.
IFS='|' read -r stale_job_id stale_token < <(create_claimed_job "2027-01-11")
if run_sql >"$TMP_DIR/stale-token.out" 2>&1 <<SQL
set role service_role;
select public.begin_delivery_transport('${stale_job_id}'::uuid, 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid);
reset role;
SQL
then
  echo "Stale claim token unexpectedly started transport" >&2
  exit 1
fi
grep -Fq "Delivery claim is not authorized" "$TMP_DIR/stale-token.out"

echo "atomic_delivery_transport_concurrency: PASS"
echo "Verified: revocation-first, transport-first, suspension-first, transport-before-suspension, expiry-after-lock-wait, stale-token rejection, browser/service-role privileges."
