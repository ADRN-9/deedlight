import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const packageJson = JSON.parse(readFileSync(path.join(root, "package.json"), "utf8"));
const scripts = Object.entries(packageJson.scripts ?? {});
const bypasses = scripts.filter(([name, command]) => {
  const nameLower = name.toLowerCase();
  const commandLower = command.toLowerCase();
  return ["supabase", "migrat", "psql"].some(token =>
    nameLower.includes(token) || commandLower.includes(token));
});

assert.deepEqual(bypasses, [], "package.json must not expose database migration aliases");

const workflowDir = path.join(root, ".github", "workflows");
const workflowFiles = readdirSync(workflowDir)
  .filter(name => name.endsWith(".yml") || name.endsWith(".yaml"))
  .sort();

const forbiddenWorkflowTokens = [
  "supabase/setup-cli",
  "supabase link",
  "supabase db push",
  "supabase db reset",
  "supabase migration up",
  "supabase migration repair",
  "supabase/migrations/",
  "run_in_sql_editor_all.sql",
];

for (const name of workflowFiles) {
  const source = readFileSync(path.join(workflowDir, name), "utf8").toLowerCase();
  for (const token of forbiddenWorkflowTokens) {
    assert.ok(!source.includes(token),
      "workflow " + name + " contains forbidden migration entry point: " + token);
  }

  const lines = source.split("\n");
  for (let index = 0; index < lines.length; index += 1) {
    if (!lines[index].includes("psql")) continue;
    const commandBlock = lines.slice(index, index + 10).join(" ");
    const marker = "--file ";
    const markerIndex = commandBlock.indexOf(marker);
    assert.ok(markerIndex >= 0, "workflow " + name + " has a psql call without an explicit test SQL file");
    const sqlPath = commandBlock.slice(markerIndex + marker.length).trim().split(" ")[0];
    assert.ok(sqlPath.startsWith("scripts/test-") && sqlPath.endsWith(".sql"),
      "workflow " + name + " may only run explicitly named disposable test SQL files");
  }
}

assert.ok(!workflowFiles.includes("supabase-migrations.yml"),
  "legacy manually dispatchable migration workflow must be absent");

const sqlBundle = readFileSync(path.join(root, "supabase", "run_in_sql_editor_all.sql"), "utf8");
assert.ok(sqlBundle.startsWith("-- DEEDLIGHT SECURITY NOTICE: MANUAL SQL EDITOR BUNDLE"));
assert.ok(sqlBundle.includes("DO NOT EXECUTE AGAINST ANY HOSTED PROJECT"));

console.log("Migration deny-all repository boundary: PASS");
