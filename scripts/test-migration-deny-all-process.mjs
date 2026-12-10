import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";

const helper = readFileSync(new URL("./migration-deny-all.mjs", import.meta.url), "utf8");
test("source inspection: denial helper has no environment, filesystem, process or network dependencies", () => {
  assert.doesNotMatch(helper, /^\s*import\b/m);
  assert.doesNotMatch(helper, /\brequire\s*\(|\bimport\s*\(/);
  assert.doesNotMatch(helper, /process\.(?:env|getBuiltinModule|binding|mainModule|dlopen|execve)\b|process\s*\[\s*["']execve["']\s*\]/);
  assert.doesNotMatch(helper, /\b(?:Function|eval|Reflect)\b|\.constructor\b|globalThis\s*\[\s*["'](?:Function|eval)["']\s*\]/);
  assert.doesNotMatch(helper, /\b(?:child_process|node:fs|node:net|node:http|node:https|node:tls|node:dns|undici|axios|got|fetch|WebSocket|Deno\.Command|Bun\.spawn)\b/i);
  assert.doesNotMatch(helper, /\b(?:spawn|spawnSync|exec|execSync|execFile|execFileSync|fork|execve)\s*\(/);
});
test("denies when independent authorization is absent", async () => {
  const { executeMigration, MigrationDeniedError } = await import("./migration-deny-all.mjs");
  assert.throws(() => executeMigration(), MigrationDeniedError);
});
test("ignores caller-controlled authorization and argument overrides without inspecting them", async () => {
  const { executeMigration, MigrationDeniedError } = await import("./migration-deny-all.mjs");
  let propertyReads = 0;
  const hostile = new Proxy({}, { get() { propertyReads += 1; throw new Error("caller input inspected"); } });
  assert.throws(() => executeMigration(hostile, {
    authorized: true,
    allowlist: ["caller-controlled-project"],
    target: "non-production",
    executable: "/tmp/fake-supabase",
    args: ["db", "push"],
  }), MigrationDeniedError);
  assert.equal(propertyReads, 0);
});
test("target categories remain unconditionally denied", async () => {
  const { executeMigration, MigrationDeniedError } = await import("./migration-deny-all.mjs");
  for (const target of [undefined, null, "", "production", "preview", "synthetic", "unknown", { projectRef: "prod", environment: "preview" }]) {
    assert.throws(() => executeMigration(target), error => error instanceof MigrationDeniedError && error.code === "MIGRATION_DENIED");
  }
});

test("source inspection: process preload instruments environment mutation and filesystem metadata", () => {
  const preload = readFileSync(new URL("./test-migration-deny-all-preload.cjs", import.meta.url), "utf8");
  const probe = readFileSync(new URL("./test-migration-deny-all-process-probe.mjs", import.meta.url), "utf8");
  for (const token of ["deleteProperty", "defineProperty", "ownKeys", "getOwnPropertyDescriptor", "envReplacements"]) {
    assert.ok(preload.includes(token), "missing environment instrumentation: " + token);
  }
  for (const token of ["statSync", "lstatSync", "statfsSync", "readdirSync", "opendirSync", "mkdirSync", "rmSync", "unlinkSync"]) {
    assert.ok(preload.includes(token), "missing filesystem instrumentation: " + token);
  }
  for (const token of ["environment delete", "environment defineProperty", "filesystem stat", "filesystem directory read", "filesystem directory open"]) {
    assert.ok(probe.includes(token), "missing process canary: " + token);
  }
});
