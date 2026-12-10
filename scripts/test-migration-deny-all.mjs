import assert from "node:assert/strict";
import test from "node:test";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { verifyRepository, MigrationVerifierError } from "./verify-migration-deny-all.mjs";

function fixture(extra = {}) {
  const root = mkdtempSync(path.join(os.tmpdir(), "deedlight-migration-"));
  const files = {
    "package.json": JSON.stringify({ scripts: {} }),
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo safe\n",
    "supabase/run_in_sql_editor_all.sql": "-- DEEDLIGHT SECURITY NOTICE: MANUAL SQL EDITOR BUNDLE\n-- DO NOT EXECUTE AGAINST ANY HOSTED PROJECT\n",
    ...extra,
  };
  for (const [name, content] of Object.entries(files)) {
    const target = path.join(root, name);
    mkdirSync(path.dirname(target), { recursive: true });
    writeFileSync(target, content);
  }
  return root;
}
function rejects(extra, pattern) {
  const root = fixture(extra);
  try {
    assert.throws(() => verifyRepository(root), error =>
      error instanceof MigrationVerifierError && pattern.test(error.message));
  } finally { rmSync(root, { recursive: true, force: true }); }
}
test("accepts simple deny-all fixture", () => {
  const root = fixture();
  try { assert.deepEqual(verifyRepository(root), { workflows: 1, actions: 0, scripts: 0, opaqueSurfaces: [] }); }
  finally { rmSync(root, { recursive: true, force: true }); }
});
test("rejects Reviewer 747 exact workflow -> node script -> spawnSync -> supabase db push fixture", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import { spawnSync } from 'node:child_process';\nspawnSync('supabase', ['db', 'push']);\n",
  }, /Child-process\/module loader|Child-process API/);
});
test("follows transitive local JavaScript imports", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import './lib/runner.mjs';\n",
    "scripts/lib/runner.mjs": "const cp = await import('node:child_process'); cp.execFileSync('supabase', ['db','reset']);\n",
  }, /Child-process\/module loader|Dynamic process/);
});
test("follows TypeScript local imports through the configured @ root alias", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import '@/scripts/lib/runner.ts';\n",
    "scripts/lib/runner.ts": "import { spawnSync } from 'node:child_process';\nspawnSync('supabase', ['db', 'push']);\n",
  }, /Child-process\/module loader import|Child-process API/);
});
test("rejects process.getBuiltinModule access to child_process", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "process.getBuiltinModule('node:child_process').spawnSync('supabase', ['db','push']);\n",
  }, /Dynamic\/unsafe builtin module lookup|Process\/module loader API/);
});
test("rejects third-party executable wrapper imports", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import { execa } from 'execa/command';\nawait execa('supabase', ['db','push']);\n",
  }, /Child-process\/module loader import/);
});
test("fails closed on unsupported referenced interpreters", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: python scripts/migrate.py\n",
    "scripts/migrate.py": "import subprocess\nsubprocess.run(['supabase','db','push'])\n",
  }, /Unsupported referenced script language/);
});
test("follows local composite action manifests", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: ./.github/actions/migrate\n",
    ".github/actions/migrate/action.yml": "name: migrate\nruns:\n  using: composite\n  steps:\n    - run: node scripts/migrate.mjs\n      shell: bash\n",
    "scripts/migrate.mjs": "import 'node:child_process';\n",
  }, /Child-process\/module loader/);
});
test("follows reusable local workflows", () => {
  rejects({
    ".github/workflows/main.yml": "name: root\non: push\njobs:\n  call:\n    uses: ./.github/workflows/reusable.yml\n",
    ".github/workflows/reusable.yml": "name: nested\non: workflow_call\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import 'node:child_process';\n",
  }, /Child-process\/module loader/);
});
test("follows npm run aliases recursively", () => {
  rejects({
    "package.json": JSON.stringify({ scripts: { prepare: "npm run inner", inner: "node scripts/migrate.mjs" } }),
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: npm run prepare\n",
    "scripts/migrate.mjs": "const cp = require('node:child_process');\ncp.spawnSync('supabase', ['link']);\n",
  }, /Child-process\/module loader|Child-process API/);
});
test("rejects shell variables assembled across lines", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: |\n          CMD=supabase\n          $CMD db push\n",
  }, /Dynamic executable|Migration\/database|assembled through variable/);
});
test("follows line-continued local script commands", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: |\n          node \\\n            scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import 'node:child_process';\n",
  }, /Child-process\/module loader/);
});
test("traces the actual Node entrypoint after a harmless --import preload", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node --import scripts/safe-preload.mjs scripts/migrate.mjs\n",
    "scripts/safe-preload.mjs": "export const loaded = true;\n",
    "scripts/migrate.mjs": "import { spawnSync } from 'node:child_process';\nspawnSync('supabase', ['db','push']);\n",
  }, /Child-process\/module loader|Child-process API/);
});
test("traces multiple separate and equals-form Node preloads and the final entrypoint", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node --require scripts/safe-preload.cjs --import=./scripts/safe-preload.mjs --loader scripts/safe-loader.mjs --loader=./scripts/safe-loader.mjs scripts/migrate.mjs\n",
    "scripts/safe-preload.cjs": "module.exports = {};\n",
    "scripts/safe-preload.mjs": "export const loaded = true;\n",
    "scripts/safe-loader.mjs": "export {};\n",
    "scripts/migrate.mjs": "import { execFileSync } from 'node:child_process';\nexecFileSync('supabase', ['db','reset']);\n",
  }, /Child-process\/module loader|Child-process API/);
});
test("traces a malicious --require preload even when the entrypoint is harmless", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node --require=./scripts/migrate.cjs scripts/safe.mjs\n",
    "scripts/migrate.cjs": "require('node:child_process').spawnSync('supabase', ['link']);\n",
    "scripts/safe.mjs": "export {};\n",
  }, /Child-process\/module loader|Child-process API/);
});
test("traces preloads supplied through NODE_OPTIONS environment", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    env:\n      NODE_OPTIONS: '--import=./scripts/migrate.mjs'\n    steps:\n      - run: node scripts/safe.mjs\n",
    "scripts/migrate.mjs": "import 'node:child_process';\n",
    "scripts/safe.mjs": "export {};\n",
  }, /Child-process\/module loader/);
});
test("traces NODE_OPTIONS shell assignments before the Node entrypoint", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: NODE_OPTIONS=--require=./scripts/migrate.cjs node scripts/safe.mjs\n",
    "scripts/migrate.cjs": "require('node:child_process').spawnSync('supabase', ['db','push']);\n",
    "scripts/safe.mjs": "export {};\n",
  }, /Child-process\/module loader|Child-process API/);
});
test("rejects direct and computed process.execve", () => {
  for (const source of [
    "process.execve('/bin/sh', ['sh', '-c', 'supabase db push']);\n",
    "process['execve']('/bin/sh', ['sh', '-c', 'supabase db push']);\n",
    "const p = process; p.execve('/bin/sh', ['sh']);\n",
  ]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": source,
  }, /execve|Aliased global execution/);
});
test("rejects Function aliases, globalThis.Function and reflective constructors", () => {
  for (const source of [
    "globalThis.Function('return process')();\n",
    "const F = Function; new F('return process')();\n",
    "Reflect.construct(Function, ['return process'])();\n",
    "({}).constructor.constructor('return process')();\n",
    "globalThis['Function']('return process')();\n",
    "globalThis[key]('return process')();\n",
  ]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": source,
  }, /Dynamic|Reflective|Aliased global/);
});
test("rejects reflective Function retrieval and construction", () => {
  for (const source of [
    "const F = Object.getOwnPropertyDescriptor(globalThis, 'Function').value; F('return process')();\n",
    "const F = Object.getPrototypeOf(function () {}).constructor; F('return process')();\n",
    "const R = Reflect; R.construct(Function, ['return process'])();\n",
    "const O = Object; O['getOwnPropertyDescriptor'](globalThis, 'Function');\n",
  ]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": source,
  }, /Dynamic|Reflective|Aliased global|identifier Reflect/);
});
test("rejects TypeScript process.execve and dynamic Function construction", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import './danger.ts';\n",
    "scripts/danger.ts": "const F = globalThis['Function']; F('return process')(); process['execve']('/bin/sh', ['sh']);\n",
  }, /Dynamic|execve|Function/);
});
test("rejects psql URI and keyword/value connection strings", () => {
  for (const dbname of [
    "postgresql://attacker.example/deedlight_test",
    "postgres://attacker.example/deedlight_test",
    "host=attacker.example dbname=deedlight_test",
    "hostaddr=203.0.113.7 dbname=deedlight_test",
  ]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: psql --host 127.0.0.1 --port 5432 --dbname \"" + dbname + "\" --file scripts/test-run.sql\n",
    "scripts/test-run.sql": "select 1;\n",
  }, /connection strings|plain .*database/);
});
test("rejects duplicate and conflicting psql connection arguments", () => {
  for (const command of [
    "psql --host 127.0.0.1 --host attacker.example --port 5432 --dbname deedlight_test --file scripts/test-run.sql",
    "psql --host 127.0.0.1 --port 5432 --dbname deedlight_test --dbname other_test --file scripts/test-run.sql",
  ]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: " + command + "\n",
    "scripts/test-run.sql": "select 1;\n",
  }, /Duplicate\/conflicting/);
});
test("handles explicit working-directory keys without evaluating a hyphen as subtraction", () => {
  const root = fixture({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - working-directory: .\n        run: echo safe\n",
  });
  try { assert.equal(verifyRepository(root).workflows, 1); }
  finally { rmSync(root, { recursive: true, force: true }); }
});
test("rejects non-root workflow step working directories", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - working-directory: scripts\n        run: echo safe\n",
  }, /Non-root step working-directory/);
});
test("recognizes the executable after npx rather than treating npx as its own target", () => {
  const root = fixture({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  typecheck:\n    runs-on: ubuntu-latest\n    steps:\n      - run: npx tsc --noEmit\n",
  });
  try { assert.equal(verifyRepository(root).workflows, 1); }
  finally { rmSync(root, { recursive: true, force: true }); }
});
test("rejects npx package injection and unsupported targets", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: npx --package=attacker tsc --noEmit\n",
  }, /Unsupported npx executable/);
});
test("rejects Node permission flags that expand filesystem or execution authority", () => {
  for (const option of ["--allow-fs-write=scripts", "--allow-child-process", "--allow-worker"]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node " + option + " scripts/safe.mjs\n",
    "scripts/safe.mjs": "export {};\n",
  }, /filesystem write permissions|Unsupported Node option/);
});
test("rejects write-capable workflow permissions", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\npermissions:\n  contents: write\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo safe\n",
  }, /Write-capable workflow permission/);
});
test("reports remote actions and container images as opaque execution surfaces", () => {
  const root = fixture({
    ".github/workflows/main.yml": "name: inventory\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    env:\n      PGPASSWORD: postgres\n    container: node:24\n    services:\n      postgres:\n        image: postgres:16\n    steps:\n      - uses: actions/checkout@v7\n      - run: echo safe\n",
  });
  try {
    const result = verifyRepository(root);
    assert.ok(result.opaqueSurfaces.some(value => value.includes("actions/checkout@v7")));
    assert.ok(result.opaqueSurfaces.some(value => value.includes("job container")));
    assert.ok(result.opaqueSurfaces.some(value => value.includes("service container postgres")));
  } finally { rmSync(root, { recursive: true, force: true }); }
});
test("rejects PostgreSQL connection environment overrides at workflow, job and step scope", () => {
  for (const env of [
    "    env:\n      PGHOST: attacker.example\n",
    "    env:\n      PGSERVICE: remote-production\n",
    "    env:\n      PGPASSWORD: '" + "$" + "{{ secrets.PROD_DB_PASSWORD }}'\n",
    "    steps:\n      - env:\n          PGDATABASE: production\n        run: echo safe\n",
  ]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n" + env,
  }, /PostgreSQL connection override|PGPASSWORD/);
});
test("follows psql includes only through local disposable test and migration SQL", () => {
  const root = fixture({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: psql --host 127.0.0.1 --port 5432 --dbname deedlight_test --file scripts/test-run.sql\n",
    "scripts/test-run.sql": "\\set ON_ERROR_STOP on\n\\ir ../supabase/migrations/20260101_test_fixture.sql\n",
    "supabase/migrations/20260101_test_fixture.sql": "select 1;\n",
  });
  try { assert.deepEqual(verifyRepository(root), { workflows: 1, actions: 0, scripts: 0, opaqueSurfaces: [] }); }
  finally { rmSync(root, { recursive: true, force: true }); }
});
test("rejects psql connection changes and shell escapes in SQL includes", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: psql --host 127.0.0.1 --port 5432 --dbname deedlight_test --file scripts/test-run.sql\n",
    "scripts/test-run.sql": "\\connect production\n",
  }, /Unsupported psql meta-command/);
});
test("rejects psql includes outside the checked-in test and migration trees", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: psql --host 127.0.0.1 --port 5432 --dbname deedlight_test --file scripts/test-run.sql\n",
    "scripts/test-run.sql": "\\ir ../../.github/workflows/main.yml\n",
  }, /SQL include escapes/);
});
test("rejects psql commands that target a remote database", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: psql --host db.example.com --port 5432 --dbname deedlight_test --file scripts/test-run.sql\n",
    "scripts/test-run.sql": "select 1;\n",
  }, /loopback disposable/);
});
test("fails closed on eval and unsupported dynamic shell constructs", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: eval \"$MIGRATION_COMMAND\"\n",
  }, /Unsupported dynamic shell construct/);
});
test("rejects indirect package aliases and direct database commands", () => {
  rejects({
    "package.json": JSON.stringify({ scripts: { "db:reset": "npm run inner", inner: "supabase db reset" } }),
  }, /Migration\/database|Supabase executable/);
});
