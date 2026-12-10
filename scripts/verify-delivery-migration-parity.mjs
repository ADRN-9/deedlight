import { readFileSync } from "node:fs";

const paths = [
  "supabase/migrations/202612040023_atomic_delivery_transport_authorization.sql",
  "supabase/migrations/202612050024_resend_provider_event_suppression.sql",
  "supabase/migrations/202612050025_delivery_global_kill_switch.sql",
  "supabase/migrations/202612050026_delivery_claim_lease_clock.sql",
];
const migrations = paths.map(path => ({ path, source: readFileSync(path, "utf8") }));
const artifact = readFileSync("supabase/run_in_sql_editor_all.sql", "utf8");
const normalize = source => source.replace(/\r\n/g, "\n").replace(/[\t ]+/g, " ").replace(/\s+/g, " ").trim();
const errors = [];
const assert = (condition, message) => { if (!condition) errors.push(message); };

for (const migration of migrations) {
  assert(normalize(artifact).includes(normalize(migration.source)),
    "missing exact normalized migration block: " + migration.path);
}
function lastFunction(source, name) {
  const pattern = new RegExp("create\\s+(?:or\\s+replace\\s+)?function\\s+public\\." + name + "\\s*\\([\\s\\S]*?\\n\\$\\$;", "ig");
  const matches = [...source.matchAll(pattern)];
  return matches.length ? matches[matches.length - 1][0] : null;
}
const names = [
  "apply_resend_provider_event_effects",
  "bind_pending_resend_provider_events",
  "record_resend_provider_event",
  "begin_delivery_transport",
  "set_delivery_enabled",
  "get_delivery_switch_audit",
  "delivery_is_enabled",
  "release_delivery_claim",
  "authorize_delivery_job",
  "retry_delivery_job",
  "mark_delivery_sent",
  "mark_delivery_failed",
  "claim_delivery_jobs",
];
const finalDefinitions = new Map();
for (const migration of migrations) {
  for (const name of names) {
    const definition = lastFunction(migration.source, name);
    if (definition) finalDefinitions.set(name, definition);
  }
}
for (const name of names) {
  const expected = finalDefinitions.get(name);
  const actual = lastFunction(artifact, name);
  assert(Boolean(expected), "migration chain missing function " + name);
  assert(Boolean(actual), "SQL Editor artifact missing function " + name);
  if (expected && actual) {
    assert(normalize(expected) === normalize(actual), "final SQL function differs: public." + name);
  }
}
const chain = migrations.map(item => item.source).join("\n");
for (const [label, pattern] of [
  ["provider-event binding trigger", /create trigger delivery_ledger_bind_pending_resend_events[\s\S]*?execute function public\.bind_pending_resend_provider_events\(\)/i],
  ["provider-result unique index", /create unique index delivery_ledger_provider_result_id_unique[\s\S]*?where provider_result_id is not null/i],
  ["provider-event RLS", /alter table public\.delivery_provider_events enable row level security/i],
  ["suppression RLS", /alter table public\.delivery_recipient_suppressions enable row level security/i],
  ["cooldown RLS", /alter table public\.delivery_recipient_soft_bounce_cooldowns enable row level security/i],
  ["runtime-control RLS", /alter table public\.delivery_runtime_control enable row level security/i],
  ["runtime-control audit RLS", /alter table public\.delivery_runtime_control_events enable row level security/i],
  ["switch serialization lock", /from public\.delivery_runtime_control[\s\S]*?for share/i],
  ["transport response contract", /'transport_started_previously',\s*v_transport_started_previously/i],
  ["post-lock lease clock", /for update[\s\S]*?v_now\s*:=\s*clock_timestamp\(\)/i],
]) assert(pattern.test(chain), "missing security invariant: " + label);

for (const name of names) {
  const definition = finalDefinitions.get(name);
  if (!definition) continue;
  if (name === "delivery_is_enabled") {
    assert(/security definer/i.test(definition) && /set search_path = public, pg_temp/i.test(definition),
      "delivery_is_enabled must retain SECURITY DEFINER and fixed search_path");
  } else {
    assert(/security definer/i.test(definition) && /set search_path = public, auth, pg_temp/i.test(definition),
      "public." + name + " must retain SECURITY DEFINER and fixed search_path");
  }
}
const migration024 = migrations.find(item => item.path.includes("202612050024")).source;
const migration025 = migrations.find(item => item.path.includes("202612050025")).source;
assert(/revoke all privileges[\s\S]*?on function public\.record_resend_provider_event/i.test(migration024)
  && /grant execute[\s\S]*?on function public\.record_resend_provider_event[\s\S]*?to service_role/i.test(migration024),
  "provider webhook RPC service-role-only ACL missing");
assert(/revoke all privileges[\s\S]*?on table public\.delivery_provider_events/i.test(migration024)
  && /revoke all privileges[\s\S]*?on table public\.delivery_runtime_control/i.test(migration025),
  "private provider/runtime tables privilege revocation missing");

if (errors.length) {
  for (const error of errors) console.error("delivery migration parity: " + error);
  process.exitCode = 1;
  throw new Error("delivery migration parity failed");
}
console.log("delivery migration parity: PASS (exact migration blocks, final function bodies, RLS, ACL, trigger, index and security properties)");
