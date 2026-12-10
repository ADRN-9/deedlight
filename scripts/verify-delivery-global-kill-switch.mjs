import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const read = (path) => readFileSync(new URL(`../${path}`, import.meta.url), "utf8");
const migration = read("supabase/migrations/202612050025_delivery_global_kill_switch.sql");
const leaseMigration = read("supabase/migrations/202612050026_delivery_claim_lease_clock.sql");
const dispatchMigration = read("supabase/migrations/202612060027_delivery_dispatch_event_reconciliation.sql");
const recoveryTests = read("scripts/test-provider-event-recovery.sql");
const runtime = read("lib/delivery/supabase-runtime.ts");
const scheduler = read("lib/delivery/scheduler.ts");
const processor = read("lib/delivery/run-delivery.ts");
const types = read("lib/delivery/types.ts");
const unitTests = read("scripts/test-delivery-transport.mjs");
const databaseTests = read("scripts/test-delivery-global-kill-switch.sql");
const transportSql = read("scripts/test-gentle-delivery-transport.sql");
const concurrency = read("scripts/test-atomic-delivery-transport-concurrency.sh");
const workflow = read(".github/workflows/pr-validation.yml");

const expect = (condition, message) => assert.ok(condition, message);

expect(migration.includes("create table public.delivery_runtime_control"), "a durable global control row is required");
expect(migration.includes("enabled boolean not null default false") && migration.includes("values (true, false)"), "the durable kill switch must initialize disabled");
expect(migration.includes("create function public.set_delivery_enabled") && migration.includes("public.is_admin()"), "only an authenticated database admin may enable or disable delivery");
expect(migration.includes("create function public.get_delivery_switch_audit") && migration.includes("to authenticated"), "switch audit history must be readable only through the admin RPC");
expect(databaseTests.includes("get_delivery_switch_audit(5)") && databaseTests.includes("Authenticated admin audit RPC"), "database tests must reject non-admin audit reads and verify admin audit access");
expect(migration.includes("delivery_runtime_control_events") && migration.includes("actor_user_id"), "switch transitions must have a private actor/reason audit trail");
expect(migration.includes("alter table public.delivery_runtime_control enable row level security"), "global control must have RLS enabled");
expect(migration.includes("from public, anon, authenticated, service_role"), "application roles must not read or mutate the control table directly");
expect(migration.includes("create function public.delivery_is_enabled()"), "runtime must have a narrow kill-switch read RPC");
expect(dispatchMigration.includes("for share") && dispatchMigration.includes("delivery_runtime_control"), "final dispatch authorization must hold a shared lock against switch updates");
expect(dispatchMigration.includes("v_provider_result_id is null") && dispatchMigration.includes("non-empty provider result identifier"), "sent-state persistence must reject null and empty provider IDs");
expect(recoveryTests.includes("null provider ID") && recoveryTests.includes("empty provider ID"), "SQL tests must prove null and empty provider result IDs are rejected");
expect(migration.includes("v_soft_bounce_cooldown") && migration.includes("provider_soft_bounce_cooldown"), "durable-switch migration must preserve provider soft-bounce cooldown authorization");
expect(migration.includes("to service_role") && migration.includes("to authenticated"), "read and admin switch RPCs must have distinct least-privilege grants");
expect(databaseTests.includes("delivery_is_enabled() is not false") && databaseTests.includes("Unauthorized test enablement"), "database tests must prove disabled initial state and reject non-admin enablement");
expect(migration.includes("create function public.release_delivery_claim"), "paused claims must be safely released");
expect(migration.includes("attempt_count = greatest(attempt_count - 1, 0)"), "pausing before provider invocation must not consume retry budget");
expect(migration.includes("transport_started_previously"), "transport marker provenance must be returned to the worker");
expect(migration.indexOf("if not public.delivery_is_enabled()") < migration.indexOf("transport_started_at = v_started_at"), "the database kill switch must be checked before transport is marked started");

expect(runtime.includes('rpc("delivery_is_enabled")'), "worker must read the durable global switch");
expect(runtime.includes('rpc("release_delivery_claim",'), "worker must release claims paused before provider invocation");
expect(runtime.includes("typeof data !== \"boolean\""), "database control responses must fail closed when malformed");
expect(runtime.includes("return data;"), "retry RPC false must be preserved rather than converted to an exception");
expect(types.includes("Promise<boolean>"), "retry gateway must preserve terminal-exhaustion status");
expect(processor.includes("await isEnabled()"), "processor must fail closed on the preflight global switch read");
expect(processor.includes("isEnabled = async () => false"), "a missing switch callback must fail closed");
expect(processor.includes("beginTransport is the dispatch linearization point"), "the final authorization boundary must be explicit");
expect(!processor.includes("Re-read the global switch after atomic authorization"), "no asynchronous switch check may remain between final authorization and provider invocation");
expect(processor.includes("await gateway.releaseClaim(job, false)"), "preflight pause must preserve any prior idempotency marker");
expect(processor.includes('if (transportStart.outcome === "paused") return "paused"'), "final database authorization must own the pause transition and marker accounting");
expect(processor.includes("return requeued ? \"retried\" : \"failed\""), "SQL retry false must count as terminal failure");
expect(scheduler.includes("await runtime.isDeliveryEnabled()"), "scheduler must check the durable switch before enqueuing");
expect(scheduler.includes("processClaimedDeliveryBatch"), "scheduler must use the guarded per-job batch processor");

expect(unitTests.includes("retry exhaustion is reported as failed"), "unit tests must cover SQL false retry exhaustion");
expect(unitTests.includes("mid-batch kill switch disablement"), "unit tests must prove later batch items are not sent after disablement");
expect(unitTests.includes("missing kill-switch callback fails closed") && unitTests.includes("global kill switch disabled at final dispatch authorization"), "unit tests must prove fail-closed callback and final dispatch behavior");
expect(unitTests.includes("dispatch authorization linearizes before a later kill-switch disable"), "unit tests must document the dispatch linearization ordering");
expect(databaseTests.includes("has_table_privilege('anon'") && databaseTests.includes("has_function_privilege('authenticated'"), "database tests must prove unauthorized access is denied");
expect(databaseTests.includes("attempt_count=0"), "database tests must prove paused claims do not consume retry budget");
expect(databaseTests.includes("transport_started_previously"), "database tests must prove marker provenance");
expect(concurrency.includes("wait_event='PgSleep'"), "two-session tests must detect the nested transport barrier reliably");
expect(concurrency.includes("dispatch-switch-first") && concurrency.includes("switch-disable-first"), "two-session tests must prove both kill-switch/dispatch lock orderings");
expect(databaseTests.includes("for share") && databaseTests.includes("dispatch linearization point"), "database tests must document the final dispatch authorization lock and ordering");
for (const transition of ["lease-authorize-after-lock", "lease-retry-after-lock", "lease-sent-after-lock", "lease-failed-after-lock", "lease-release-after-lock"]) {
  expect(concurrency.includes(transition), "two-session tests must prove expiry after lock wait for every lease transition");
}
expect(leaseMigration.includes("v_now := clock_timestamp()") && leaseMigration.includes("for update"), "lease transitions must sample fresh database time after locking the ledger row");
expect(leaseMigration.includes("claim_now.locked_at"), "new claim leases must start from a post-lock database timestamp");
expect(workflow.includes("node scripts/verify-delivery-global-kill-switch.mjs"), "hosted CI must run kill-switch security assertions");
expect(transportSql.includes("test-delivery-global-kill-switch.sql") && workflow.includes("test-gentle-delivery-transport.sql"), "hosted CI must include disposable kill-switch database behavior");

console.log("Delivery global kill-switch security assertions: PASS");
