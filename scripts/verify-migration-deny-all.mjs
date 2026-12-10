import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const packageJson = JSON.parse(readFileSync(path.join(root, "package.json"), "utf8"));
const scripts = Object.entries(packageJson.scripts ?? {});
const bypasses = scripts.filter(([name, command]) =>
  /^supabase:/i.test(name) ||
  /(?:^|[;&|\s])(?:npx\s+)?supabase\s+(?:link|db\s+(?:push|reset)|migration\s+(?:up|repair))\b/i.test(command),
);

assert.deepEqual(bypasses, [], "package.json must not expose a Supabase migration command");

const workflowDir = path.join(root, ".github", "workflows");
const workflowFiles = readdirSync(workflowDir)
  .filter(name => /\.ya?ml$/i.test(name))
  .sort();

for (const name of workflowFiles) {
  const source = readFileSync(path.join(workflowDir, name), "utf8");
  assert.doesNotMatch(
    source,
    /(?:supabase\/setup-cli|(?:npx\s+)?supabase\s+(?:link|db\s+(?:push|reset)|migration\s+(?:up|repair))|supabase\/migrations\/|run_in_sql_editor_all\.sql)/i,
    "workflow " + name + " must not provide a migration execution path",
  );
}

assert.ok(!workflowFiles.includes("supabase-migrations.yml"),
  "legacy manually dispatchable migration workflow must be absent");

const sqlBundle = readFileSync(path.join(root, "supabase", "run_in_sql_editor_all.sql"), "utf8");
assert.match(sqlBundle, /^-- DEEDLIGHT SECURITY NOTICE: MANUAL SQL EDITOR BUNDLE/m);
assert.match(sqlBundle, /DO NOT EXECUTE AGAINST ANY HOSTED PROJECT/i);

console.log("Migration deny-all repository boundary: PASS");
