#!/usr/bin/env bash
set -euo pipefail

: "\${DATABASE_URL:?DATABASE_URL is required}"
command -v psql >/dev/null 2>&1 || { echo "psql is required" >&2; exit 2; }

readonly TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

expect_rejected() {
  local label="$1"
  shift
  if "$@" >"$TMP_DIR/$label.out" 2>&1; then
    echo "Unsafe DeedLight test target unexpectedly accepted: $label" >&2
    cat "$TMP_DIR/$label.out" >&2
    exit 1
  fi
}

expect_rejected shell_without_opt_in \
  env -u DEEDLIGHT_TEST_DISPOSABLE bash scripts/test-atomic-delivery-transport-concurrency.sh

readonly WRONG_DATABASE_URL="\${DATABASE_URL%/*}/postgres"
expect_rejected shell_unknown_database \
  env DEEDLIGHT_TEST_DISPOSABLE=1 DATABASE_URL="$WRONG_DATABASE_URL" \
  bash scripts/test-atomic-delivery-transport-concurrency.sh

expect_rejected sql_without_opt_in \
  psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -v deedlight_expected_database=deedlight_transport_test \
  -f scripts/test-gentle-delivery-transport.sql

expect_rejected sql_unknown_database \
  psql "$WRONG_DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -v deedlight_disposable_test=true \
  -v deedlight_expected_database=postgres \
  -f scripts/test-gentle-delivery-transport.sql

remaining="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -c "
select case
  when to_regclass('public.delivery_ledger') is null
   and to_regclass('auth.users') is null
   and to_regprocedure('public.begin_delivery_transport(uuid,uuid)') is null
  then 'clean'
  else 'mutated'
end
")"
[[ "$remaining" == "clean" ]] || {
  echo "Rejected test targets mutated the disposable database: $remaining" >&2
  exit 1
}

echo "disposable_database_preflight_negative_tests: PASS"
