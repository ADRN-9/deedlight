#!/usr/bin/env bash
set -euo pipefail

: "$DATABASE_URL"
if [[ "$DEEDLIGHT_TEST_DISPOSABLE" != "1" ]]; then
  echo "Refusing migration-order tests: DEEDLIGHT_TEST_DISPOSABLE=1 is required." >&2
  exit 3
fi
command -v psql >/dev/null 2>&1 || { echo "psql is required" >&2; exit 2; }

readonly DB_NAME="deedlight_migration_order_test"
readonly TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -v deedlight_disposable_test=true -v deedlight_expected_database="$DB_NAME" \
  -f scripts/test-delivery-migration-preflight-base.sql

run_sql() { psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 "$@"; }
expect_failure() {
  local path expected label output
  path="$1"
  expected="$2"
  label="$3"
  output="$TMP_DIR/$label.out"
  if [[ -e "$output" ]]; then
    echo "Migration preflight output path was reused: $output" >&2
    exit 1
  fi
  if psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$path" >"$output" 2>&1; then
    echo "Expected $path to fail closed, but it succeeded." >&2
    cat "$output" >&2
    exit 1
  fi
  if [[ ! -s "$output" ]]; then
    echo "Expected $path to write its failure output to $output." >&2
    exit 1
  fi
  grep -Fq "$expected" "$output" || { echo "$path failed for an unexpected reason (output: $output):" >&2; cat "$output" >&2; exit 1; }
}
assert_sql() {
  local sql="$1" expected="$2" actual
  actual="$(run_sql -c "$sql")"
  [[ "$actual" == "$expected" ]] || { echo "Expected $expected, got $actual: $sql" >&2; exit 1; }
}

readonly M024="supabase/migrations/202612050024_resend_provider_event_suppression.sql"
readonly M025="supabase/migrations/202612050025_delivery_global_kill_switch.sql"
readonly M026="supabase/migrations/202612050026_delivery_claim_lease_clock.sql"

expect_failure "$M025" "complete provider-event persistence" "m025-before-m024"
assert_sql "select (to_regclass('public.delivery_runtime_control') is null and to_regprocedure('public.set_delivery_enabled(boolean,text)') is null)::text" "true"

run_sql -c "create table public.delivery_runtime_control(singleton_id boolean primary key, enabled boolean not null); insert into public.delivery_runtime_control values(true,true)"
expect_failure "$M024" "conflicting or partially installed migration 025 kill-switch state" "m024-conflicting-switch"
assert_sql "select enabled::text from public.delivery_runtime_control where singleton_id" "true"
assert_sql "select (to_regclass('public.delivery_provider_events') is null and to_regclass('public.delivery_recipient_suppressions') is null)::text" "true"
run_sql -c "drop table public.delivery_runtime_control"

run_sql -c "insert into public.delivery_ledger(user_id,kind,delivery_key,scheduled_for,state,attempt_count,sent_at,provider_result_id) values ('00000000-0000-0000-0000-000000000002','weekly_newsletter','weekly:migration-duplicate-a',clock_timestamp()-interval '2 days','sent',1,clock_timestamp(),'deedlight-duplicate-provider-result'),('00000000-0000-0000-0000-000000000002','weekly_newsletter','weekly:migration-duplicate-b',clock_timestamp()-interval '1 day','sent',1,clock_timestamp(),'deedlight-duplicate-provider-result')"
expect_failure "$M024" "duplicate non-null provider_result_id values" "m024-duplicate-provider-result"
assert_sql "select (to_regclass('public.delivery_provider_events') is null and to_regclass('public.delivery_ledger_provider_result_id_unique') is null)::text" "true"
run_sql -c "delete from public.delivery_ledger where delivery_key in ('weekly:migration-duplicate-a','weekly:migration-duplicate-b')"


# Inject failure after migration 024 has created its tables, indexes, trigger,
# functions and grants, and has replaced the pre-existing transport RPC.
readonly BEFORE_024_TRANSPORT="$(run_sql -c "select md5(pg_get_functiondef('public.begin_delivery_transport(uuid,uuid)'::regprocedure) || '|' || has_function_privilege('anon','public.begin_delivery_transport(uuid,uuid)','EXECUTE')::text || '|' || has_function_privilege('authenticated','public.begin_delivery_transport(uuid,uuid)','EXECUTE')::text || '|' || has_function_privilege('service_role','public.begin_delivery_transport(uuid,uuid)','EXECUTE')::text)")"
run_sql <<'SQL'
create function public.deedlight_test_abort_024() returns event_trigger
language plpgsql as $$
declare v_command record;
begin
  if tg_tag = 'CREATE FUNCTION' then
    for v_command in select * from pg_event_trigger_ddl_commands() loop
      if v_command.object_identity ilike '%begin_delivery_transport%' then
        raise exception 'deedlight_injected_024_rollback';
      end if;
    end loop;
  end if;
end;
$$;
create event trigger deedlight_test_abort_024 on ddl_command_end
execute function public.deedlight_test_abort_024();
SQL
expect_failure "$M024" "deedlight_injected_024_rollback" "m024-injected-rollback"
assert_sql "select (to_regclass('public.delivery_provider_events') is null and to_regclass('public.delivery_recipient_suppressions') is null and to_regclass('public.delivery_recipient_soft_bounce_cooldowns') is null and to_regclass('public.delivery_ledger_provider_result_id_unique') is null and to_regclass('public.delivery_provider_events_pending_email_id_idx') is null and to_regprocedure('public.apply_resend_provider_event_effects(uuid)') is null and to_regprocedure('public.bind_pending_resend_provider_events()') is null and to_regprocedure('public.record_resend_provider_event(text,text,text,text,text,timestamp with time zone)') is null and not exists (select 1 from pg_trigger where tgrelid=to_regclass('public.delivery_ledger') and tgname='delivery_ledger_bind_pending_resend_events' and not tgisinternal))::text" "true"
assert_sql "select md5(pg_get_functiondef('public.begin_delivery_transport(uuid,uuid)'::regprocedure) || '|' || has_function_privilege('anon','public.begin_delivery_transport(uuid,uuid)','EXECUTE')::text || '|' || has_function_privilege('authenticated','public.begin_delivery_transport(uuid,uuid)','EXECUTE')::text || '|' || has_function_privilege('service_role','public.begin_delivery_transport(uuid,uuid)','EXECUTE')::text)" "$BEFORE_024_TRANSPORT"
run_sql -c "drop event trigger deedlight_test_abort_024; drop function public.deedlight_test_abort_024()"

run_sql -f "$M024"
assert_sql "select (pg_get_functiondef('public.begin_delivery_transport(uuid,uuid)'::regprocedure) like '%transport_started_previously%')::text" "true"

readonly BEFORE_026="$(run_sql -c "select md5(pg_get_functiondef('public.mark_delivery_sent(uuid,uuid,text)'::regprocedure))")"
expect_failure "$M026" "complete migration 024/025 provider-event" "m026-before-m025"
assert_sql "select md5(pg_get_functiondef('public.mark_delivery_sent(uuid,uuid,text)'::regprocedure))" "$BEFORE_026"
run_sql -c "create table public.delivery_runtime_control(singleton_id boolean primary key, enabled boolean not null); insert into public.delivery_runtime_control values(true,false)"
expect_failure "$M026" "complete migration 024/025 provider-event" "m026-conflicting-switch"
assert_sql "select md5(pg_get_functiondef('public.mark_delivery_sent(uuid,uuid,text)'::regprocedure))" "$BEFORE_026"
run_sql -c "drop table public.delivery_runtime_control"

run_sql -c "create table public.delivery_runtime_control(singleton_id boolean primary key, enabled boolean not null)"
expect_failure "$M025" "already or partially installed global kill-switch state" "m025-partial-switch"
assert_sql "select (to_regclass('public.delivery_runtime_control_events') is null and to_regprocedure('public.set_delivery_enabled(boolean,text)') is null)::text" "true"
run_sql -c "drop table public.delivery_runtime_control"

run_sql <<'SQL'
create function public.deedlight_test_abort_025() returns event_trigger
language plpgsql as $$
declare v_command record;
begin
  for v_command in select * from pg_event_trigger_ddl_commands() loop
    if v_command.object_identity ilike '%set_delivery_enabled%' then
      raise exception 'deedlight_injected_025_rollback';
    end if;
  end loop;
end;
$$;
create event trigger deedlight_test_abort_025 on ddl_command_end
execute function public.deedlight_test_abort_025();
SQL
expect_failure "$M025" "deedlight_injected_025_rollback" "m025-injected-rollback"
assert_sql "select (to_regclass('public.delivery_runtime_control') is null and to_regclass('public.delivery_runtime_control_events') is null and to_regprocedure('public.set_delivery_enabled(boolean,text)') is null)::text" "true"
run_sql -c "drop event trigger deedlight_test_abort_025; drop function public.deedlight_test_abort_025()"

run_sql -f "$M025"
readonly BEFORE_026_SENT="$(run_sql -c "select md5(pg_get_functiondef('public.mark_delivery_sent(uuid,uuid,text)'::regprocedure))")"
run_sql <<'SQL'
create function public.deedlight_test_abort_026() returns event_trigger
language plpgsql as $$
declare v_command record;
begin
  for v_command in select * from pg_event_trigger_ddl_commands() loop
    if v_command.object_identity ilike '%mark_delivery_sent%' then
      raise exception 'deedlight_injected_026_rollback';
    end if;
  end loop;
end;
$$;
create event trigger deedlight_test_abort_026 on ddl_command_end
execute function public.deedlight_test_abort_026();
SQL
expect_failure "$M026" "deedlight_injected_026_rollback" "m026-injected-rollback"
assert_sql "select md5(pg_get_functiondef('public.mark_delivery_sent(uuid,uuid,text)'::regprocedure))" "$BEFORE_026_SENT"
run_sql -c "drop event trigger deedlight_test_abort_026; drop function public.deedlight_test_abort_026()"

run_sql -f "$M026"
run_sql -f scripts/test-delivery-migration-security.sql
echo "delivery migration preflights: PASS"
echo "Verified: unique migration failure-output capture; out-of-order 025/026 rejection; 024 conflicting switch, duplicate provider-ID rejection and full mid-DDL rollback; 025/026 DDL rollback; ordered 024 -> 025 -> 026 application."
