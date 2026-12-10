import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";

const helper = readFileSync(new URL("./migration-deny-all.mjs", import.meta.url), "utf8");
test("source inspection: denial helper has no environment, filesystem, process or network dependencies", () => {
  assert.doesNotMatch(helper, /process\.env|child_process|node:fs|node:net|node:http|node:https|fetch\s*\(|WebSocket|Deno\.Command|Bun\.spawn/);
  assert.doesNotMatch(helper, /\b(?:spawn|spawnSync|exec|execSync|execFile|execFileSync|fork)\s*\(/);
});
test("target categories remain unconditionally denied", async () => {
  const { executeMigration, MigrationDeniedError } = await import("./migration-deny-all.mjs");
  for (const target of [undefined, null, "", "production", "preview", "synthetic", "unknown", { projectRef: "prod", environment: "preview" }]) {
    assert.throws(() => executeMigration(target), error => error instanceof MigrationDeniedError && error.code === "MIGRATION_DENIED");
  }
});
