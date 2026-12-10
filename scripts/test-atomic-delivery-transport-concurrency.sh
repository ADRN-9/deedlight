#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL is required}"
if [[ "${DEEDLIGHT_TEST_DISPOSABLE:-}" != "1" ]]; then
  echo "Refusing Deedlight concurrency tests: DEEDLIGHT_TEST_DISPOSABLE=1 is required." >&2
  exit 3
fi
command -v psql >/dev/null 2>&1 || { echo "psql is required" >&2; exit 2; }

readonly USER_ID="00000000-0000-0000-0000-000000000002"
readonly DAILY_USER_ID="00000000-0000-0000-0000-000000000001"
readonly ADMIN_ID="00000000-0000-0000-0000-000000000007"
readonly PREFLIGHT_DATABASE="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -c "
select case
  when current_database() = 'deedlight_transport_test'
   and current_setting('server_version_num')::integer between 160000 AND 169999
   and (
     select shobj_description(oid, 'pg_database')
     from pg_database where datname = current_database()
   ) = 'DEEDLIGHT_DISPOSABLE_TEST_ONLY'
  then 'approved' else 'rejected'
end
")"
if [[ "$PREFLIGHT_DATABASE" != "approved" ]]; then
  echo "Refusing Deedlight concurrency tests: unapproved database identity or missing disposable marker." >&2
  exit 3
fi
readonly PREFLIGHT_IDENTITIES="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -c "
select case
  when (select email from auth.users where id = '$USER_ID'::uuid) = 'delivery-current@example.test'
   and (select email from auth.users where id = '$DAILY_USER_ID'::uuid) = 'one@example.test'
   and (select email from auth.users where id = '$ADMIN_ID'::uuid) = 'delivery-admin@example.test'
   and (select role from public.profiles where user_id = '$ADMIN_ID'::uuid) = 'admin'
   and not exists (
     select 1 from auth.users
     where id in (
       '00000000-0000-0000-0000-000000000021',
       '00000000-0000-0000-0000-000000000022'
     )
   )
  then 'approved' else 'rejected'
end
")"
if [[ "$PREFLIGHT_IDENTITIES" != "approved" ]]; then
  echo "Refusing Deedlight concurrency tests: fixed test identities are missing, unexpected, or already occupied." >&2
  exit 3
fi

readonly TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

run_sql() {
  psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 "$@"
}

run_named_sql() {
  local app_name="$1" output="$2"
  shift 2
  PGAPPNAME="$app_name" psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 "$@" >"$output" 2>&1
}

create_barrier() {
  run_sql -c "insert into public.deedlight_test_barriers(barrier_name,released) values ('$1',false) on conflict (barrier_name) do update set released=false"
}

release_barrier() {
  run_sql -c "update public.deedlight_test_barriers set released=true where barrier_name='$1'"
}

wait_for_activity() {
  local app_name="$1" fragment="$2" mode="$3" count
  for _ in $(seq 1 1000); do
    count="$(run_sql -c "select count(*) from pg_stat_activity where application_name='$app_name' and query like '%$fragment%' and (('$mode'='active' and state='active') or ('$mode'='lock' and wait_event_type='Lock') or ('$mode'='sleep' and state='active' and wait_event='PgSleep'))")"
    if [[ "$count" =~ ^[1-9][0-9]*$ ]]; then return 0; fi
    sleep 0.05
  done
  echo "Timed out waiting for PostgreSQL session $app_name ($mode, query contains $fragment)." >&2
  run_sql -c "select application_name,state,wait_event_type,wait_event,left(query,180) from pg_stat_activity where application_name like 'deedlight-%'" >&2 || true
  return 1
}

create_claimed_job() {
  local week="$1" result
  result="$(run_sql <<SQL
insert into public.weekly_goodness_features (week_start)
values ('$week'::date)
on conflict (week_start) do nothing;

update public.newsletter_preferences
set weekly_enabled = true,
    consented_at = coalesce(consented_at, clock_timestamp()),
    unsubscribed_at = null,
    consent_source = coalesce(consent_source, 'settings')
where user_id = '$USER_ID'::uuid;

insert into public.delivery_ledger (user_id,kind,delivery_key,scheduled_for)
values ('$USER_ID'::uuid,'weekly_newsletter','weekly:$week',clock_timestamp()-interval '1 second');

set role service_role;
select job_id::text || '|' || claim_token::text
from public.claim_delivery_jobs(clock_timestamp(),100)
where delivery_key='weekly:$week'
limit 1;
reset role;
SQL
)"
  [[ "$result" == *"|"* ]] || { echo "Could not create claimed job: $result" >&2; exit 1; }
  printf '%s\n' "$result"
}

create_sent_provider_result() {
  local key="$1" provider_result_id="$2"
  run_sql -c "insert into public.delivery_ledger
    (user_id,kind,delivery_key,scheduled_for,state,sent_at,provider_result_id)
    values ('$USER_ID'::uuid,'weekly_newsletter','weekly:provider-result:$key',
      clock_timestamp()-interval '1 hour','sent',
      clock_timestamp()-interval '1 hour','$provider_result_id')"
}

create_daily_claimed_job() {
  local offset="$1" day result
  day="$(run_sql -c "select (timezone('UTC',clock_timestamp())::date - $offset::integer)::text")"
  result="$(run_sql <<SQL
update public.daily_reminder_preferences
set daily_enabled=true,reminder_time='00:00',timezone='UTC'
where user_id='$DAILY_USER_ID'::uuid;
insert into public.delivery_ledger(user_id,kind,delivery_key,scheduled_for)
values ('$DAILY_USER_ID'::uuid,'daily_reminder','daily:$day',('$day'::date::timestamp at time zone 'UTC'));
set role service_role;
select job_id::text || '|' || claim_token::text
from public.claim_delivery_jobs(clock_timestamp(),100)
where delivery_key='daily:$day'
limit 1;
reset role;
SQL
)"
  [[ "$result" == *"|"* ]] || { echo "Could not create daily claimed job: $result" >&2; exit 1; }
  printf '%s\n' "$result"
}

assert_outcome() {
  local output="$1" expected="$2"
  grep -Fq "\"outcome\": \"$expected\"" "$output" || {
    echo "Expected outcome $expected; got:" >&2
    cat "$output" >&2
    exit 1
  }
}

run_transport() {
  local app="$1" job="$2" token="$3" output="$4"
  run_named_sql "$app" "$output" <<SQL
set role service_role;
select public.begin_delivery_transport('$job'::uuid,'$token'::uuid);
reset role;
SQL
}

assert_ledger_unchanged() {
  local job="$1" expected_state="$2" result
  result="$(run_sql -c "select state || '|' || coalesce(transport_started_at::text,'NULL') from public.delivery_ledger where id='$job'::uuid")"
  [[ "$result" == "$expected_state|NULL" ]] || {
    echo "Partial ledger mutation after rollback: $result" >&2
    exit 1
  }
}

reset_member_state() {
  run_sql <<SQL
delete from public.delivery_recipient_suppressions
where user_id in ('$USER_ID'::uuid, '$DAILY_USER_ID'::uuid);
delete from public.delivery_provider_events
where recipient_user_id in ('$USER_ID'::uuid, '$DAILY_USER_ID'::uuid);
delete from public.delivery_ledger
where user_id in ('$USER_ID'::uuid, '$DAILY_USER_ID'::uuid);
delete from public.delivery_recipient_soft_bounce_cooldowns
where user_id in ('$USER_ID'::uuid, '$DAILY_USER_ID'::uuid);
update public.profiles set is_suspended=false where user_id='$USER_ID'::uuid;
update public.newsletter_preferences
set weekly_enabled=true,consented_at=coalesce(consented_at,clock_timestamp()),
    unsubscribed_at=null,consent_source=coalesce(consent_source,'settings')
where user_id='$USER_ID'::uuid;
update public.daily_reminder_preferences
set daily_enabled=true,reminder_time='00:00',timezone='UTC'
where user_id='$DAILY_USER_ID'::uuid;
update auth.users set email='two@example.test',email_confirmed_at=clock_timestamp()
where id='$USER_ID'::uuid;
SQL
}

# Preserve the direct-write and RPC privilege boundary.
run_sql <<SQL
do \$\$
begin
  if has_table_privilege('service_role','public.daily_reminder_preferences','INSERT')
     or has_table_privilege('service_role','public.daily_reminder_preferences','UPDATE')
     or has_table_privilege('service_role','public.daily_reminder_preferences','DELETE')
     or has_table_privilege('service_role','public.newsletter_preferences','INSERT')
     or has_table_privilege('service_role','public.newsletter_preferences','UPDATE')
     or has_table_privilege('service_role','public.newsletter_preferences','DELETE')
     or has_function_privilege('anon','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or has_function_privilege('authenticated','public.begin_delivery_transport(uuid,uuid)','EXECUTE')
     or not has_function_privilege('service_role','public.begin_delivery_transport(uuid,uuid)','EXECUTE') then
    raise exception 'Delivery least-privilege boundary is incorrect.';
  end if;
end;
\$\$;
SQL

# Load the actual suspension RPC definition from its migration, not a test double.
awk '/^create or replace function public\.set_member_suspension\(/ { capture=1 } capture { print } capture && /^\$\$;$/ { exit }' \
  supabase/migrations/202608100011_sprint9_3_moderation_aware_members.sql >"$TMP_DIR/set_member_suspension.sql"
grep -q "create or replace function public.set_member_suspension" "$TMP_DIR/set_member_suspension.sql"
run_sql -f "$TMP_DIR/set_member_suspension.sql"
run_sql -c "revoke all on function public.set_member_suspension(uuid,boolean,text) from public,anon; grant execute on function public.set_member_suspension(uuid,boolean,text) to authenticated"

# Newsletter revocation commits before transport obtains the profile lock.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-07")
create_barrier "newsletter-revoke-first"
run_named_sql "deedlight-newsletter-revoke-holder" "$TMP_DIR/newsletter-revoke-holder.out" <<SQL &
begin;
select set_config('request.jwt.claim.sub','$USER_ID',true);
set local role authenticated;
select public.set_newsletter_preference(false);
select public.test_wait_for_barrier('newsletter-revoke-first');
commit;
SQL
holder_pid=$!
wait_for_activity "deedlight-newsletter-revoke-holder" "test_wait_for_barrier" active
run_transport "deedlight-newsletter-revoke-transport" "$job_id" "$token" "$TMP_DIR/newsletter-revoke-transport.out" &
transport_pid=$!
wait_for_activity "deedlight-newsletter-revoke-transport" "begin_delivery_transport" lock
release_barrier "newsletter-revoke-first"
wait "$holder_pid"
wait "$transport_pid"
assert_outcome "$TMP_DIR/newsletter-revoke-transport.out" "cancelled"

# Daily preference revocation uses the same deterministic lock handshake.
reset_member_state
IFS='|' read -r job_id token < <(create_daily_claimed_job 1)
create_barrier "daily-revoke-first"
run_named_sql "deedlight-daily-revoke-holder" "$TMP_DIR/daily-revoke-holder.out" <<SQL &
begin;
select set_config('request.jwt.claim.sub','$DAILY_USER_ID',true);
set local role authenticated;
select public.set_daily_reminder_preference(false,'00:00','UTC');
select public.test_wait_for_barrier('daily-revoke-first');
commit;
SQL
holder_pid=$!
wait_for_activity "deedlight-daily-revoke-holder" "test_wait_for_barrier" active
run_transport "deedlight-daily-revoke-transport" "$job_id" "$token" "$TMP_DIR/daily-revoke-transport.out" &
transport_pid=$!
wait_for_activity "deedlight-daily-revoke-transport" "begin_delivery_transport" lock
release_barrier "daily-revoke-first"
wait "$holder_pid"
wait "$transport_pid"
assert_outcome "$TMP_DIR/daily-revoke-transport.out" "cancelled"

# Transport locks consent and ledger before the concurrent newsletter mutation.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-14")
create_barrier "transport-first"
run_sql <<SQL
create or replace function public.test_hold_transport_update()
returns trigger language plpgsql as \$trigger\$
begin
  if new.transport_started_at is distinct from old.transport_started_at then
    perform public.test_wait_for_barrier('transport-first');
  end if;
  return new;
end;
\$trigger\$;
drop trigger if exists deedlight_test_hold_transport on public.delivery_ledger;
create trigger deedlight_test_hold_transport before update of transport_started_at
on public.delivery_ledger for each row execute function public.test_hold_transport_update();
SQL
run_transport "deedlight-transport-first" "$job_id" "$token" "$TMP_DIR/transport-first.out" &
transport_pid=$!
wait_for_activity "deedlight-transport-first" "begin_delivery_transport" active
run_named_sql "deedlight-newsletter-after-transport" "$TMP_DIR/newsletter-after-transport.out" <<SQL &
begin;
select set_config('request.jwt.claim.sub','$USER_ID',true);
set local role authenticated;
select public.set_newsletter_preference(false);
commit;
SQL
mutation_pid=$!
wait_for_activity "deedlight-newsletter-after-transport" "set_newsletter_preference" lock
release_barrier "transport-first"
wait "$transport_pid"
wait "$mutation_pid"
assert_outcome "$TMP_DIR/transport-first.out" "started"
run_sql -c "drop trigger deedlight_test_hold_transport on public.delivery_ledger; drop function public.test_hold_transport_update()"

# Prove auth.users -> profile -> preference -> ledger using the real email-confirmation trigger.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-21")
run_sql -c "update auth.users set email_confirmed_at=null where id='$USER_ID'::uuid"

create_barrier "auth-trigger-profile-release"
create_barrier "auth-update-before-confirmation"
run_sql <<SQL
create or replace function public.test_hold_auth_confirmation_update()
returns trigger language plpgsql as \$trigger\$
begin
  if old.email_confirmed_at is null and new.email_confirmed_at is not null then
    perform public.test_wait_for_barrier('auth-update-before-confirmation');
  end if;
  return new;
end;
\$trigger\$;
do \$\$
begin
  if exists (
    select 1 from pg_trigger
    where tgrelid = 'auth.users'::regclass
      and not tgisinternal
      and tgname = 'deedlight_test_auth_confirmation_barrier'
  ) then
    raise exception 'Auth confirmation barrier trigger already exists.';
  end if;
end;
\$\$;
create trigger deedlight_test_auth_confirmation_barrier
before update of email_confirmed_at on auth.users
for each row execute function public.test_hold_auth_confirmation_update();
SQL

run_named_sql "deedlight-auth-profile-holder" "$TMP_DIR/auth-profile-holder.out" <<SQL &
begin;
select user_id from public.profiles where user_id='$USER_ID'::uuid for update;
select public.test_wait_for_barrier('auth-trigger-profile-release');
commit;
SQL
profile_holder_pid=$!
wait_for_activity "deedlight-auth-profile-holder" "test_wait_for_barrier" active

run_named_sql "deedlight-auth-email-holder" "$TMP_DIR/auth-email-holder.out" <<SQL &
begin;
update auth.users
set email='recipient-trigger@example.test',
    email_confirmed_at=clock_timestamp()
where id='$USER_ID'::uuid;
commit;
SQL
auth_update_pid=$!
wait_for_activity "deedlight-auth-email-holder" "update auth.users" active
release_barrier "auth-update-before-confirmation"
wait_for_activity "deedlight-auth-email-holder" "update auth.users" lock

run_transport "deedlight-auth-email-transport" "$job_id" "$token" "$TMP_DIR/auth-email-transport.out" &
transport_pid=$!
wait_for_activity "deedlight-auth-email-transport" "begin_delivery_transport" lock

release_barrier "auth-trigger-profile-release"
wait "$profile_holder_pid"
wait "$auth_update_pid"
wait "$transport_pid"

grep -Fq "recipient-trigger@example.test" "$TMP_DIR/auth-email-transport.out" || {
  echo "Transport authorization did not bind the address committed by the real Auth confirmation trigger." >&2
  cat "$TMP_DIR/auth-email-transport.out" >&2
  exit 1
}
if grep -Fq "40P01" "$TMP_DIR/auth-email-holder.out" "$TMP_DIR/auth-email-transport.out"; then
  echo "Auth-trigger lock-order scenario deadlocked." >&2
  exit 1
fi
run_sql -c "drop trigger deedlight_test_auth_confirmation_barrier on auth.users; drop function public.test_hold_auth_confirmation_update()"

# Unconfirmed replacement and blank email both fail closed.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2026-12-28")
create_barrier "auth-email-unconfirmed"
run_named_sql "deedlight-auth-unconfirmed-holder" "$TMP_DIR/auth-unconfirmed-holder.out" <<SQL &
begin;
select id from auth.users where id='$USER_ID'::uuid for update;
update auth.users set email='unconfirmed@example.test',email_confirmed_at=null
where id='$USER_ID'::uuid;
select public.test_wait_for_barrier('auth-email-unconfirmed');
commit;
SQL
holder_pid=$!
wait_for_activity "deedlight-auth-unconfirmed-holder" "test_wait_for_barrier" active
run_transport "deedlight-auth-unconfirmed-transport" "$job_id" "$token" "$TMP_DIR/auth-unconfirmed-transport.out" &
transport_pid=$!
wait_for_activity "deedlight-auth-unconfirmed-transport" "begin_delivery_transport" lock
release_barrier "auth-email-unconfirmed"
wait "$holder_pid"
wait "$transport_pid"
assert_outcome "$TMP_DIR/auth-unconfirmed-transport.out" "cancelled"
IFS='|' read -r job_id token < <(create_claimed_job "2027-02-01")
run_sql -c "update auth.users set email='   ',email_confirmed_at=clock_timestamp() where id='$USER_ID'::uuid"
run_transport "deedlight-auth-blank-email" "$job_id" "$token" "$TMP_DIR/auth-blank-email.out"
assert_outcome "$TMP_DIR/auth-blank-email.out" "cancelled"
reset_member_state

# Signup trigger and first-time newsletter preference mutation serialize on the profile row.
run_sql <<SQL
create or replace function public.test_hold_signup_preference()
returns trigger language plpgsql as \$trigger\$
begin
  if new.user_id in ('00000000-0000-0000-0000-000000000021','00000000-0000-0000-0000-000000000022') then
    perform public.test_wait_for_barrier('signup-preference');
  end if;
  return new;
end;
\$trigger\$;
drop trigger if exists deedlight_test_signup_preference on public.newsletter_preferences;
create trigger deedlight_test_signup_preference before insert on public.newsletter_preferences
for each row execute function public.test_hold_signup_preference();
SQL
for signup_case in optin optout; do
  if [[ "$signup_case" == "optin" ]]; then
    signup_id="00000000-0000-0000-0000-000000000021"
    signup_meta='{"newsletter_weekly_opt_in":true}'
    mutation=false
    expected=false
  else
    signup_id="00000000-0000-0000-0000-000000000022"
    signup_meta='{"newsletter_weekly_opt_in":false}'
    mutation=true
    expected=true
  fi
  create_barrier "signup-preference"
  run_named_sql "deedlight-signup-$signup_case" "$TMP_DIR/signup-$signup_case.out" <<SQL &
insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data)
values ('$signup_id'::uuid,'$signup_case@example.test',null,'$signup_meta'::jsonb);
SQL
  signup_pid=$!
  wait_for_activity "deedlight-signup-$signup_case" "insert into auth.users" active
  if run_named_sql "deedlight-signup-pref-race-$signup_case" "$TMP_DIR/signup-pref-race-$signup_case.out" <<SQL
select set_config('request.jwt.claim.sub','$signup_id',false);
set role authenticated;
select public.set_newsletter_preference($mutation);
reset role;
SQL
  then
    echo "Newsletter preference mutation unexpectedly succeeded before signup committed." >&2
    exit 1
  fi
  grep -Fq "Member profile is unavailable" "$TMP_DIR/signup-pref-race-$signup_case.out"
  before_commit="$(run_sql -c "select count(*) from public.newsletter_preferences where user_id='$signup_id'::uuid")"
  [[ "$before_commit" == "0" ]] || {
    echo "Uncommitted signup leaked a newsletter preference row: $before_commit" >&2
    exit 1
  }
  release_barrier "signup-preference"
  wait "$signup_pid"
  run_named_sql "deedlight-signup-pref-retry-$signup_case" "$TMP_DIR/signup-pref-retry-$signup_case.out" <<SQL
select set_config('request.jwt.claim.sub','$signup_id',false);
set role authenticated;
select public.set_newsletter_preference($mutation);
reset role;
SQL
  actual="$(run_sql -c "select weekly_enabled::text || '|' || count(*) over()::text from public.newsletter_preferences where user_id='$signup_id'::uuid")"
  [[ "$actual" == "$expected|1" ]] || {
    echo "Signup/preference race produced $actual, expected $expected|1." >&2
    exit 1
  }
done
run_sql -c "drop trigger deedlight_test_signup_preference on public.newsletter_preferences; drop function public.test_hold_signup_preference()"

# The actual set_member_suspension RPC denies non-admin callers.
if run_named_sql "deedlight-nonadmin-suspension" "$TMP_DIR/nonadmin-suspension.out" <<SQL
select set_config('request.jwt.claim.sub','$USER_ID',false);
set role authenticated;
select public.set_member_suspension('$USER_ID'::uuid,true,'Unauthorized suspension attempt');
reset role;
SQL
then
  echo "Non-admin unexpectedly invoked set_member_suspension." >&2
  exit 1
fi
grep -Fq "42501" "$TMP_DIR/nonadmin-suspension.out" || grep -Fq "Database-backed admin access is required" "$TMP_DIR/nonadmin-suspension.out"

# Suspend holds the target profile row through its audit insert; restore waits then commits second.
create_barrier "moderation-audit"
run_sql <<SQL
create or replace function public.test_hold_moderation_audit()
returns trigger language plpgsql as \$trigger\$
begin
  if new.member_user_id='$USER_ID'::uuid then
    perform public.test_wait_for_barrier('moderation-audit');
  end if;
  return new;
end;
\$trigger\$;
drop trigger if exists deedlight_test_moderation_audit on public.member_moderation_events;
create trigger deedlight_test_moderation_audit before insert on public.member_moderation_events
for each row execute function public.test_hold_moderation_audit();
SQL
run_named_sql "deedlight-admin-suspend" "$TMP_DIR/admin-suspend.out" <<SQL &
select set_config('request.jwt.claim.sub','$ADMIN_ID',false);
set role authenticated;
select public.set_member_suspension('$USER_ID'::uuid,true,'Concurrency suspension test');
reset role;
SQL
suspend_pid=$!
wait_for_activity "deedlight-admin-suspend" "set_member_suspension" active
run_named_sql "deedlight-admin-restore" "$TMP_DIR/admin-restore.out" <<SQL &
select set_config('request.jwt.claim.sub','$ADMIN_ID',false);
set role authenticated;
select public.set_member_suspension('$USER_ID'::uuid,false,'Concurrency restoration test');
reset role;
SQL
restore_pid=$!
wait_for_activity "deedlight-admin-restore" "set_member_suspension" lock
release_barrier "moderation-audit"
wait "$suspend_pid"
wait "$restore_pid"
run_sql -c "drop trigger deedlight_test_moderation_audit on public.member_moderation_events; drop function public.test_hold_moderation_audit()"
run_sql <<SQL
do \$\$
begin
  if (select is_suspended from public.profiles where user_id='$USER_ID'::uuid) then
    raise exception 'Concurrent restoration did not leave the member active.';
  end if;
  if (select count(*) from public.member_moderation_events where member_user_id='$USER_ID'::uuid and actor_user_id='$ADMIN_ID'::uuid and action in ('suspended','restored')) <> 2 then
    raise exception 'Concurrent suspension/restoration did not write both administrator audit events.';
  end if;
end;
\$\$;
SQL

# Failed authorization and a trigger-raised transaction error leave the ledger unchanged.
reset_member_state
IFS='|' read -r rollback_job rollback_token < <(create_claimed_job "2027-01-25")
if run_named_sql "deedlight-wrong-token" "$TMP_DIR/wrong-token.out" <<SQL
set role service_role;
select public.begin_delivery_transport('$rollback_job'::uuid,'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid);
reset role;
SQL
then
  echo "Wrong claim token unexpectedly authorized." >&2
  exit 1
fi
assert_ledger_unchanged "$rollback_job" "claimed"
run_sql <<SQL
create or replace function public.test_raise_transport_update()
returns trigger language plpgsql as \$trigger\$
begin
  if new.transport_started_at is distinct from old.transport_started_at then
    raise exception 'forced transaction failure after transport ledger update';
  end if;
  return new;
end;
\$trigger\$;
create trigger deedlight_test_raise_transport before update of transport_started_at
on public.delivery_ledger for each row execute function public.test_raise_transport_update();
SQL
if run_named_sql "deedlight-transaction-error" "$TMP_DIR/transaction-error.out" <<SQL
set role service_role;
select public.begin_delivery_transport('$rollback_job'::uuid,'$rollback_token'::uuid);
reset role;
SQL
then
  echo "Forced transaction error unexpectedly committed." >&2
  exit 1
fi
assert_ledger_unchanged "$rollback_job" "claimed"
run_sql -c "drop trigger deedlight_test_raise_transport on public.delivery_ledger; drop function public.test_raise_transport_update()"

# Claim expiry while waiting for the profile lock is synchronized, not time-based.
reset_member_state
IFS='|' read -r job_id token < <(create_claimed_job "2027-02-15")
create_barrier "expiry-profile-lock"
run_named_sql "deedlight-expiry-lock-holder" "$TMP_DIR/expiry-lock-holder.out" <<SQL &
begin;
select user_id from public.profiles where user_id='$USER_ID'::uuid for update;
select public.test_wait_for_barrier('expiry-profile-lock');
commit;
SQL
holder_pid=$!
wait_for_activity "deedlight-expiry-lock-holder" "test_wait_for_barrier" active
run_transport "deedlight-expiry-transport" "$job_id" "$token" "$TMP_DIR/expiry-transport.out" &
transport_pid=$!
wait_for_activity "deedlight-expiry-transport" "begin_delivery_transport" lock
run_sql -c "update public.delivery_ledger set claim_expires_at=clock_timestamp()-interval '1 second' where id='$job_id'::uuid and claim_token='$token'::uuid"
release_barrier "expiry-profile-lock"
wait "$holder_pid"
if wait "$transport_pid"; then
  echo "Expired claim unexpectedly began transport after lock wait." >&2
  exit 1
fi
grep -Fq "Delivery claim is not authorized" "$TMP_DIR/expiry-transport.out"

# Stale claim tokens fail closed while a different token owns a live lease.
IFS='|' read -r stale_job_id stale_token < <(create_claimed_job "2027-02-22")
if run_named_sql "deedlight-stale-token" "$TMP_DIR/stale-token.out" <<SQL
set role service_role;
select public.begin_delivery_transport('$stale_job_id'::uuid,'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid);
reset role;
SQL
then
  echo "Stale claim token unexpectedly authorized." >&2
  exit 1
fi
grep -Fq "Delivery claim is not authorized" "$TMP_DIR/stale-token.out"

# Deterministic deadlock: each independent session holds one advisory lock before both request the other.
create_barrier "deadlock-a-ready"
create_barrier "deadlock-b-ready"
run_named_sql "deedlight-deadlock-a" "$TMP_DIR/deadlock-a.out" <<SQL &
\set VERBOSITY verbose
begin;
select pg_advisory_xact_lock(73101,1);
select public.test_wait_for_barrier('deadlock-a-ready');
select pg_advisory_xact_lock(73101,2);
commit;
SQL
deadlock_a=$!
wait_for_activity "deedlight-deadlock-a" "test_wait_for_barrier" active
run_named_sql "deedlight-deadlock-b" "$TMP_DIR/deadlock-b.out" <<SQL &
\set VERBOSITY verbose
begin;
select pg_advisory_xact_lock(73101,2);
select public.test_wait_for_barrier('deadlock-b-ready');
select pg_advisory_xact_lock(73101,1);
commit;
SQL
deadlock_b=$!
wait_for_activity "deedlight-deadlock-b" "test_wait_for_barrier" active
release_barrier "deadlock-a-ready"
release_barrier "deadlock-b-ready"
set +e
wait "$deadlock_a"; deadlock_a_status=$?
wait "$deadlock_b"; deadlock_b_status=$?
set -e
[[ "$deadlock_a_status" -ne "$deadlock_b_status" ]] || {
  echo "Expected exactly one PostgreSQL deadlock victim, got $deadlock_a_status / $deadlock_b_status." >&2
  exit 1
}
grep -Fq "40P01" "$TMP_DIR/deadlock-a.out" "$TMP_DIR/deadlock-b.out"


# Provider-event suppression and transport-start share one per-member lock.
# Event wins: a complaint committed first must cancel a waiting transport.
reset_member_state
create_sent_provider_result "event-first" "re-event-first"
IFS='|' read -r event_first_job event_first_token < <(create_claimed_job "2027-03-01")
create_barrier "provider-event-first"
run_named_sql "deedlight-provider-event-first" "$TMP_DIR/provider-event-first.out" <<SQL &
begin;
select pg_advisory_xact_lock(hashtextextended('$USER_ID'::text,0));
select public.test_wait_for_barrier('provider-event-first');
set role service_role;
select public.record_resend_provider_event(
  'evt-concurrency-event-first','email.complained','re-event-first',
  'two@example.test',null,clock_timestamp()
);
reset role;
commit;
SQL
event_pid=$!
wait_for_activity "deedlight-provider-event-first" "test_wait_for_barrier" active
run_transport "deedlight-transport-after-provider-event" "$event_first_job" "$event_first_token" "$TMP_DIR/transport-after-provider-event.out" &
transport_pid=$!
wait_for_activity "deedlight-transport-after-provider-event" "begin_delivery_transport" lock
release_barrier "provider-event-first"
wait "$event_pid"
wait "$transport_pid"
assert_outcome "$TMP_DIR/transport-after-provider-event.out" "cancelled"
run_sql -c "delete from public.delivery_recipient_suppressions where user_id='$USER_ID'::uuid"

# Transport wins: an event waits for the in-flight authorization transaction.
# The first authorization may complete, but every subsequent attempt is blocked.
reset_member_state
create_sent_provider_result "transport-first" "re-event-after-transport"
IFS='|' read -r transport_first_job transport_first_token < <(create_claimed_job "2027-03-08")
create_barrier "provider-transport-first"
run_sql <<SQL
create or replace function public.test_hold_provider_transport()
returns trigger language plpgsql as \$trigger\$
begin
  if new.transport_started_at is distinct from old.transport_started_at then
    perform public.test_wait_for_barrier('provider-transport-first');
  end if;
  return new;
end;
\$trigger\$;
drop trigger if exists deedlight_test_hold_provider_transport on public.delivery_ledger;
create trigger deedlight_test_hold_provider_transport before update of transport_started_at
on public.delivery_ledger for each row execute function public.test_hold_provider_transport();
SQL
run_transport "deedlight-provider-transport-first" "$transport_first_job" "$transport_first_token" "$TMP_DIR/provider-transport-first.out" &
transport_pid=$!
wait_for_activity "deedlight-provider-transport-first" "begin_delivery_transport" active
run_named_sql "deedlight-provider-event-after-transport" "$TMP_DIR/provider-event-after-transport.out" <<SQL &
set role service_role;
select public.record_resend_provider_event(
  'evt-concurrency-transport-first','email.complained','re-event-after-transport',
  'two@example.test',null,clock_timestamp()
);
reset role;
SQL
event_pid=$!
wait_for_activity "deedlight-provider-event-after-transport" "record_resend_provider_event" lock
release_barrier "provider-transport-first"
wait "$transport_pid"
wait "$event_pid"
assert_outcome "$TMP_DIR/provider-transport-first.out" "started"
run_transport "deedlight-provider-transport-retry" "$transport_first_job" "$transport_first_token" "$TMP_DIR/provider-transport-retry.out"
assert_outcome "$TMP_DIR/provider-transport-retry.out" "cancelled"
run_sql -c "drop trigger deedlight_test_hold_provider_transport on public.delivery_ledger; drop function public.test_hold_provider_transport()"

# The durable kill switch and final dispatch authorization serialize on one row.
reset_member_state
run_named_sql "deedlight-switch-enable-for-race" "$TMP_DIR/switch-enable-for-race.out" <<SQL
select set_config('request.jwt.claim.sub','$ADMIN_ID',false);
set role authenticated;
select public.set_delivery_enabled(true,'Enable for deterministic dispatch-lock test');
reset role;
SQL
IFS='|' read -r dispatch_job dispatch_token < <(create_claimed_job "2027-03-15")
create_barrier "dispatch-switch-first"
run_sql <<SQL
create or replace function public.test_hold_dispatch_switch()
returns trigger language plpgsql as \$trigger\$
begin
  if new.transport_started_at is distinct from old.transport_started_at then
    perform public.test_wait_for_barrier('dispatch-switch-first');
  end if;
  return new;
end;
\$trigger\$;
drop trigger if exists deedlight_test_hold_dispatch_switch on public.delivery_ledger;
create trigger deedlight_test_hold_dispatch_switch before update of transport_started_at
on public.delivery_ledger for each row execute function public.test_hold_dispatch_switch();
SQL
run_transport "deedlight-dispatch-switch-first" "$dispatch_job" "$dispatch_token" "$TMP_DIR/dispatch-switch-first.out" &
dispatch_pid=$!
wait_for_activity "deedlight-dispatch-switch-first" "begin_delivery_transport" active
run_named_sql "deedlight-switch-disable-after-dispatch" "$TMP_DIR/switch-disable-after-dispatch.out" <<SQL &
select set_config('request.jwt.claim.sub','$ADMIN_ID',false);
set role authenticated;
select public.set_delivery_enabled(false,'Disable waits behind final dispatch authorization');
reset role;
SQL
switch_pid=$!
wait_for_activity "deedlight-switch-disable-after-dispatch" "set_delivery_enabled" lock
release_barrier "dispatch-switch-first"
wait "$dispatch_pid"
wait "$switch_pid"
assert_outcome "$TMP_DIR/dispatch-switch-first.out" "started"
[[ "$(run_sql -c "select public.delivery_is_enabled()::text")" == "false" ]] || {
  echo "Switch disable did not commit after the already-authorized dispatch." >&2
  exit 1
}
run_sql -c "drop trigger deedlight_test_hold_dispatch_switch on public.delivery_ledger; drop function public.test_hold_dispatch_switch()"

IFS='|' read -r paused_job paused_token < <(create_claimed_job "2027-03-22")
run_transport "deedlight-dispatch-after-switch-disable" "$paused_job" "$paused_token" "$TMP_DIR/dispatch-after-switch-disable.out"
assert_outcome "$TMP_DIR/dispatch-after-switch-disable.out" "paused"

# Reverse ordering: the disable transaction owns the control row first.
run_named_sql "deedlight-switch-enable-before-reverse-race" "$TMP_DIR/switch-enable-before-reverse-race.out" <<SQL
select set_config('request.jwt.claim.sub','$ADMIN_ID',false);
set role authenticated;
select public.set_delivery_enabled(true,'Enable before reverse dispatch-lock test');
reset role;
SQL
IFS='|' read -r switch_first_job switch_first_token < <(create_claimed_job "2027-03-29")
create_barrier "switch-disable-first"
run_named_sql "deedlight-switch-disable-holder" "$TMP_DIR/switch-disable-holder.out" <<SQL &
begin;
select set_config('request.jwt.claim.sub','$ADMIN_ID',true);
set local role authenticated;
select public.set_delivery_enabled(false,'Disable owns the dispatch control row first');
select public.test_wait_for_barrier('switch-disable-first');
commit;
SQL
switch_holder_pid=$!
wait_for_activity "deedlight-switch-disable-holder" "test_wait_for_barrier" active
run_transport "deedlight-dispatch-after-switch-first" "$switch_first_job" "$switch_first_token" "$TMP_DIR/dispatch-after-switch-first.out" &
switch_transport_pid=$!
wait_for_activity "deedlight-dispatch-after-switch-first" "begin_delivery_transport" lock
release_barrier "switch-disable-first"
wait "$switch_holder_pid"
wait "$switch_transport_pid"
assert_outcome "$TMP_DIR/dispatch-after-switch-first.out" "paused"
run_named_sql "deedlight-switch-restore-after-race" "$TMP_DIR/switch-restore-after-race.out" <<SQL
select set_config('request.jwt.claim.sub','$ADMIN_ID',false);
set role authenticated;
select public.set_delivery_enabled(true,'Restore switch after deterministic dispatch-lock test');
reset role;
SQL

# Every lease transition must sample clock_timestamp only after it acquires the ledger row lock.
assert_expired_after_ledger_lock() {
  local label="$1" week="$2" function_name="$3"
  local job_id token holder_pid transition_pid transition_sql
  reset_member_state
  IFS='|' read -r job_id token < <(create_claimed_job "$week")
  case "$function_name" in
    authorize_delivery_job)
      transition_sql="select public.authorize_delivery_job('$job_id'::uuid,'$token'::uuid);"
      ;;
    retry_delivery_job)
      transition_sql="select public.retry_delivery_job('$job_id'::uuid,'$token'::uuid,clock_timestamp()+interval '1 hour','expired_lease_test');"
      ;;
    mark_delivery_sent)
      transition_sql="select public.mark_delivery_sent('$job_id'::uuid,'$token'::uuid,'re-expired-lease-test');"
      ;;
    mark_delivery_failed)
      transition_sql="select public.mark_delivery_failed('$job_id'::uuid,'$token'::uuid,'expired_lease_test');"
      ;;
    release_delivery_claim)
      transition_sql="select public.release_delivery_claim('$job_id'::uuid,'$token'::uuid,false);"
      ;;
    *)
      echo "Unsupported lease transition $function_name." >&2
      exit 2
      ;;
  esac
  create_barrier "$label"
  run_named_sql "deedlight-$label-holder" "$TMP_DIR/$label-holder.out" <<SQL &
begin;
select id from public.delivery_ledger where id='$job_id'::uuid for update;
select public.test_wait_for_barrier('$label');
update public.delivery_ledger
set claim_expires_at=clock_timestamp()-interval '1 second'
where id='$job_id'::uuid and claim_token='$token'::uuid;
commit;
SQL
  holder_pid=$!
  wait_for_activity "deedlight-$label-holder" "test_wait_for_barrier" active
  run_named_sql "deedlight-$label-transition" "$TMP_DIR/$label-transition.out" <<SQL &
set role service_role;
$transition_sql
reset role;
SQL
  transition_pid=$!
  wait_for_activity "deedlight-$label-transition" "$function_name" lock
  release_barrier "$label"
  wait "$holder_pid"
  if wait "$transition_pid"; then
    echo "Expired lease unexpectedly passed $function_name after a row-lock wait." >&2
    exit 1
  fi
  grep -Fq "Delivery claim is not authorized" "$TMP_DIR/$label-transition.out" || {
    echo "$function_name did not reject the expired lease after lock acquisition:" >&2
    cat "$TMP_DIR/$label-transition.out" >&2
    exit 1
  }
}

assert_expired_after_ledger_lock "lease-authorize-after-lock" "2027-04-01" "authorize_delivery_job"
assert_expired_after_ledger_lock "lease-retry-after-lock" "2027-04-08" "retry_delivery_job"
assert_expired_after_ledger_lock "lease-sent-after-lock" "2027-04-15" "mark_delivery_sent"
assert_expired_after_ledger_lock "lease-failed-after-lock" "2027-04-22" "mark_delivery_failed"
assert_expired_after_ledger_lock "lease-release-after-lock" "2027-04-29" "release_delivery_claim"

echo "atomic_delivery_transport_concurrency: PASS"
echo "Verified: consent withdrawal, Auth email and suspension races, rollback, post-lock lease expiry across authorize/retry/sent/failed/release, stale tokens, deterministic 40P01, and provider-event/transport lock ordering in both directions."
