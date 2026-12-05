import fs from "node:fs";
import path from "node:path";
import process from "node:process";

const root = process.cwd();
const read = (file) => fs.readFileSync(path.join(root, file), "utf8");
const fail = (message) => {
  console.error(`Gentle delivery transport assertion failed: ${message}`);
  process.exit(1);
};
const expect = (condition, message) => {
  if (!condition) fail(message);
};

const migration = read("supabase/migrations/202609230021_gentle_delivery_transport.sql");
const atomicMigration = read("supabase/migrations/202612040023_atomic_delivery_transport_authorization.sql");
const moderationMigration = read("supabase/migrations/202608100011_sprint9_3_moderation_aware_members.sql");
const profileMigration = read("supabase/migrations/202608060009_sprint9_profiles_privacy.sql");
const initialMigration = read("supabase/migrations/202607210001_initial_schema.sql");
const newsletterMigration = read("supabase/migrations/202608130016_sprint11_3_invitations_newsletter_foundation.sql");
const transportTest = read("scripts/test-gentle-delivery-transport.sql");
const concurrencyTest = read("scripts/test-atomic-delivery-transport-concurrency.sh");
const disposablePreflight = read("scripts/test-disposable-database-preflight.sql");
const safetyTest = read("scripts/test-disposable-database-safety.sh");
const workflow = read(".github/workflows/pr-validation.yml");
const aggregate = read("supabase/run_in_sql_editor_all.sql");
const config = read("lib/delivery/config.ts");
const resend = read("lib/delivery/resend-transport.ts");
const runner = read("lib/delivery/run-delivery.ts");
const scheduler = read("lib/delivery/scheduler.ts");
const runtime = read("lib/delivery/supabase-runtime.ts");
const message = read("lib/delivery/message.ts");
const worker = read("custom-worker.ts");
const wrangler = read("wrangler.jsonc");

expect(
  aggregate.includes(migration.trim()),
  "migration 021 must be mirrored verbatim in run_in_sql_editor_all.sql",
);

expect(
  aggregate.includes(atomicMigration.trim()),
  "migration 023 must be mirrored verbatim in run_in_sql_editor_all.sql",
);

const authUserLock = atomicMigration.indexOf("from auth.users u\n  where u.id = v_user_id\n  for share;");
const profileLock = atomicMigration.indexOf("from public.profiles p\n  where p.user_id = v_user_id\n  for update;");
const preferenceLock = atomicMigration.indexOf("from public.newsletter_preferences np\n    where np.user_id = v_user_id\n    for update;");
const ledgerLock = atomicMigration.indexOf("from public.delivery_ledger dl\n  where dl.id = p_job_id\n  for update;");
const leaseClock = atomicMigration.indexOf("v_now := clock_timestamp();", ledgerLock);
expect(authUserLock >= 0 && profileLock > authUserLock && preferenceLock > profileLock && ledgerLock > preferenceLock,
  "atomic transport must lock Auth user, profile, preference, then ledger");
expect(leaseClock > ledgerLock, "claim expiry must use clock_timestamp after all row locks");
expect(
  atomicMigration.includes("to_regprocedure('public.record_invitation_acceptance(uuid,text)') is null"),
  "migration must fail closed if the signup invitation dependency is missing",
);
expect(atomicMigration.includes("from public, anon, authenticated, service_role;"),
  "preference direct-write privileges must be revoked");
expect(runner.includes('transportStart.outcome === "cancelled"'),
  "runner must stop before sending on atomic cancellation");
expect(runtime.includes('result.outcome === "cancelled"'),
  "runtime must parse the explicit cancelled transport outcome");

const signupProfileLock = atomicMigration.indexOf("from public.profiles p\n  where p.user_id = new.id\n  for update;");
const signupPreferenceLock = atomicMigration.indexOf("from public.newsletter_preferences np\n    where np.user_id = new.id\n    for update;");
expect(signupProfileLock >= 0 && signupPreferenceLock > signupProfileLock,
  "signup-trigger writes must lock profile before newsletter preference");
expect(atomicMigration.includes("revoke all privileges\non table public.daily_reminder_preferences\nfrom public, anon, authenticated, service_role;"),
  "daily preference direct-write grants must be closed");
expect(atomicMigration.includes("revoke all privileges\non table public.newsletter_preferences\nfrom public, anon, authenticated, service_role;"),
  "newsletter preference direct-write grants must be closed");
expect(
  /function public\.set_member_suspension[\s\S]*?from public\.profiles p[\s\S]*?for update/i.test(moderationMigration),
  "suspension and restoration must retain the profile-row serialization lock",
);


for (const fn of ["begin_delivery_transport", "enqueue_current_weekly_goodness_if_curated"]) {
  expect(migration.includes(`function public.${fn}`), `${fn} is missing`);
}
expect((migration.match(/security definer/g) ?? []).length >= 2, "transport RPCs must be security definer");
expect((migration.match(/set search_path = public, auth, pg_temp/g) ?? []).length >= 2, "transport RPCs need constrained search_path");
expect(migration.includes("from public, anon, authenticated"), "browser RPC privileges must be revoked");
expect((migration.match(/to service_role/g) ?? []).length >= 2, "transport RPCs must be service-role only");

expect(config.includes('env.DELIVERY_ENABLED !== "true"'), "delivery kill switch must fail closed");
expect(config.includes('provider !== "resend"'), "unsupported providers must fail closed");
expect(config.includes('requireValue(env, "SUPABASE_SERVICE_ROLE_KEY")'), "service-role key must be mandatory when enabled");
expect(!config.includes("NEXT_PUBLIC_SUPABASE_ANON_KEY"), "delivery config must not use the browser anon key");
expect(!config.includes("normalizeSupabaseUrl"), "delivery config must not use browser URL recovery/fallback");

expect(resend.includes('"Idempotency-Key"'), "provider request must carry an idempotency key");
expect(resend.includes("https://api.resend.com/emails"), "provider endpoint must be explicit");
expect(resend.includes("AbortSignal.timeout"), "provider call must have a bounded timeout");
expect(resend.includes("provider_ambiguous_response"), "ambiguous success must fail safely");
expect(runner.includes("provider_idempotency_window_expired"), "provider idempotency horizon must be enforced");
expect(runner.includes("await gateway.authorize(job)"), "preflight authorization must remain present");
expect(runner.includes("gateway.beginTransport(job)"), "final authorization must use atomic transport start");
expect(atomicMigration.includes("for share;"), "recipient identity must be locked with the Auth user row");
expect(atomicMigration.includes("'recipient_email', v_recipient_email"), "atomic transport start must return the bound recipient");
expect(runtime.includes("result.recipient_email"), "runtime must use the atomically bound recipient");
expect(runtime.includes('error.code === "40P01"'), "confirmed deadlocks must receive bounded retry");
expect(runner.includes('transportStart.outcome === "failed"'), "failed authorization must stop provider invocation");
expect(!runtime.includes("NEXT_PUBLIC_SUPABASE_URL"), "service-role runtime must not use public Supabase config");

expect(!message.match(/reflection|saved light|journey content|offering body/i), "transport template must not include private member content");
expect(message.includes("/settings/reminders"), "daily message needs an opt-out settings path");
expect(message.includes("/settings/newsletter"), "weekly message needs an opt-out settings path");

expect(worker.includes("fetch: handler.fetch"), "custom worker must preserve the generated Next fetch handler");
expect(worker.includes("async scheduled"), "custom worker must expose only the scheduled delivery event");
expect(!worker.includes("/api/"), "scheduler must not add a browser-accessible service-role route");
expect(scheduler.includes("DAILY_DELIVERY_CRON"), "daily scheduler path is missing");
expect(scheduler.includes("WEEKLY_DELIVERY_CRON"), "weekly scheduler path is missing");

const wranglerConfig = JSON.parse(wrangler);
expect(wranglerConfig.main === "./custom-worker.ts", "Wrangler must use the custom worker entrypoint");
expect(Array.isArray(wranglerConfig.triggers?.crons), "Wrangler cron configuration must be explicit");
expect(wranglerConfig.triggers.crons.length === 0, "Production cron triggers must remain disabled before rollout");

function normalizeSql(value) {
  return value.replace(/\$[A-Za-z_][A-Za-z0-9_]*\$|\$\$/g, "dollarquote").replace(/\s+/g, " ").trim().toLowerCase();
}

function functionDefinition(source, name) {
  const start = source.indexOf("create or replace function public." + name + "(");
  if (start < 0) return "";
  const rest = source.slice(start);
  const end = /\n\$[A-Za-z_][A-Za-z0-9_]*\$;|\n\$\$;/.exec(rest);
  return end ? rest.slice(0, end.index + end[0].length) : "";
}

expect(
  normalizeSql(functionDefinition(transportTest, "handle_new_user")) ===
    normalizeSql(functionDefinition(profileMigration, "handle_new_user")),
  "disposable Auth fixture must use the production handle_new_user definition",
);

for (const trigger of [
  "create trigger on_auth_user_created\nafter insert on auth.users\nfor each row execute function public.handle_new_user();",
  "create trigger on_auth_user_growth_insert\nafter insert on auth.users\nfor each row execute function public.handle_growth_signup();",
  "create trigger on_auth_user_growth_email_confirmed\nafter update of email_confirmed_at on auth.users\nfor each row execute function public.handle_growth_signup();",
]) {
  expect(transportTest.includes(trigger), "disposable fixture must retain the complete production Auth trigger stack");
}
expect(initialMigration.includes("create trigger on_auth_user_created\nafter insert on auth.users\nfor each row execute function public.handle_new_user();"),
  "production signup profile trigger definition changed unexpectedly");
expect(newsletterMigration.includes("create trigger on_auth_user_growth_email_confirmed\nafter update of email_confirmed_at on auth.users\nfor each row execute function public.handle_growth_signup();"),
  "production email-confirmation trigger definition changed unexpectedly");
expect(!transportTest.includes("drop trigger if exists on_auth_user_created on auth.users"),
  "test fixture must never replace the production signup trigger");
expect(!transportTest.includes("test_atomic_signup_profile"),
  "reduced signup-profile trigger fixture must be removed");

expect(disposablePreflight.includes("DEEDLIGHT_DISPOSABLE_TEST_ONLY"),
  "SQL preflight must require the database-level disposable marker");
expect(disposablePreflight.includes("current_setting('server_version_num')::integer between 160000 and 169999"),
  "SQL preflight must require PostgreSQL 16");
expect(disposablePreflight.includes("'deedlight_transport_test'") &&
  disposablePreflight.includes("'deedlight_reliability_test'") &&
  disposablePreflight.includes("'deedlight_test'"),
  "SQL preflight must use an explicit allow-list of disposable database names");
expect(disposablePreflight.includes("deedlight_disposable_test") &&
  disposablePreflight.includes("deedlight_expected_database"),
  "SQL preflight must require explicit opt-in and expected database identity");
expect(concurrencyTest.includes('DEEDLIGHT_TEST_DISPOSABLE:-') &&
  concurrencyTest.includes("DEEDLIGHT_DISPOSABLE_TEST_ONLY") &&
  concurrencyTest.includes("deedlight_transport_test"),
  "shell concurrency entry point must fail closed on unapproved database targets");
expect(concurrencyTest.includes("delivery-admin@example.test") &&
  concurrencyTest.includes("not exists"),
  "shell fixture must verify its fixed identities and reject pre-existing signup identities");
expect(!transportTest.includes("on conflict (id) do update") &&
  !transportTest.includes("on conflict (user_id) do update set role"),
  "fixed Auth/profile fixture identities must never overwrite existing accounts");
expect(safetyTest.includes("shell_without_opt_in") &&
  safetyTest.includes("sql_without_opt_in") &&
  safetyTest.includes("sql_unknown_database") &&
  safetyTest.includes("mutated"),
  "negative safety tests must prove unsafe targets are rejected before mutation");
expect(workflow.includes("COMMENT ON DATABASE deedlight_transport_test IS 'DEEDLIGHT_DISPOSABLE_TEST_ONLY'") &&
  workflow.includes('DEEDLIGHT_TEST_DISPOSABLE: "1"') &&
  workflow.includes("-v deedlight_disposable_test=true"),
  "hosted PostgreSQL fixture must be explicitly marked disposable and opt in");

expect(concurrencyTest.includes("auth-trigger-profile-release") &&
  concurrencyTest.includes("auth-update-before-confirmation") &&
  concurrencyTest.includes("deedlight-auth-email-holder") &&
  concurrencyTest.includes("deedlight-auth-email-transport") &&
  concurrencyTest.includes("recipient-trigger@example.test"),
  "independent-session Auth confirmation lock-order proof is incomplete");
expect(authUserLock >= 0 && profileLock > authUserLock,
  "static verifier must enforce Auth-user-before-profile transport lock order");

console.log("Gentle delivery transport security assertions: PASS");
