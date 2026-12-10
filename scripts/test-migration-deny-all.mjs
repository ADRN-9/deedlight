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
  try { assert.deepEqual(verifyRepository(root), { workflows: 1, actions: 0, scripts: 0 }); }
  finally { rmSync(root, { recursive: true, force: true }); }
});
test("rejects Reviewer 747 exact workflow -> node script -> spawnSync -> supabase db push fixture", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import { spawnSync } from 'node:child_process';\nspawnSync('supabase', ['db', 'push']);\n",
  }, /Child-process[ /]module|Child-process API/);
});
test("follows transitive local JavaScript imports", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import './lib/runner.mjs';\n",
    "scripts/lib/runner.mjs": "const cp = await import('node:child_process'); cp.execFileSync('supabase', ['db','reset']);\n",
  }, /Child-process module|Dynamic process/);
});
test("follows TypeScript local imports through the configured @ root alias", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import '@/scripts/lib/runner.ts';\n",
    "scripts/lib/runner.ts": "import { spawnSync } from 'node:child_process';\nspawnSync('supabase', ['db', 'push']);\n",
  }, /Child-process[ /]module(?: loader)? import|Child-process API/);
});
test("rejects process.getBuiltinModule access to child_process", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "process.getBuiltinModule('node:child_process').spawnSync('supabase', ['db','push']);\n",
  }, /Dynamic[ /]unsafe builtin module lookup|Process[ /]module loader API/);
});
test("rejects third-party executable wrapper imports", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import { execa } from 'execa/command';\nawait execa('supabase', ['db','push']);\n",
  }, /Child-process[ /]module loader import/);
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
  }, /Child-process[ /]module/);
});
test("follows reusable local workflows", () => {
  rejects({
    ".github/workflows/main.yml": "name: root\non: push\njobs:\n  call:\n    uses: ./.github/workflows/reusable.yml\n",
    ".github/workflows/reusable.yml": "name: nested\non: workflow_call\njobs:\n  migrate:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import 'node:child_process';\n",
  }, /Child-process[ /]module/);
});
test("follows npm run aliases recursively", () => {
  rejects({
    "package.json": JSON.stringify({ scripts: { prepare: "npm run inner", inner: "node scripts/migrate.mjs" } }),
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: npm run prepare\n",
    "scripts/migrate.mjs": "const cp = require('node:child_process');\ncp.spawnSync('supabase', ['link']);\n",
  }, /Child-process[ /]module|Child-process API/);
});
test("rejects shell variables assembled across lines", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: |\n          CMD=supabase\n          $CMD db push\n",
  }, /Dynamic executable|Migration\/database|assembled through variable/);
});
test("follows line-continued local script commands", () => {
  rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node \\\n          scripts/migrate.mjs\n",
    "scripts/migrate.mjs": "import 'node:child_process';\n",
  }, /Child-process[ /]module/);
});
test("follows psql includes only through local disposable test and migration SQL", () => {
  const root = fixture({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: psql --host 127.0.0.1 --port 5432 --dbname deedlight_test --file scripts/test-run.sql\n",
    "scripts/test-run.sql": "\\set ON_ERROR_STOP on\n\\ir ../supabase/migrations/20260101_test_fixture.sql\n",
    "supabase/migrations/20260101_test_fixture.sql": "select 1;\n",
  });
  try { assert.deepEqual(verifyRepository(root), { workflows: 1, actions: 0, scripts: 0 }); }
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


test("traces Node --import, --require and --loader in separate and equals forms", () => {
  const commands = [
    "node --import ./scripts/preload.mjs scripts/migrate.mjs",
    "node --import=./scripts/preload.mjs scripts/migrate.mjs",
    "node --require ./scripts/preload.cjs scripts/migrate.mjs",
    "node --require=./scripts/preload.cjs scripts/migrate.mjs",
    "node --loader ./scripts/preload.mjs scripts/migrate.mjs",
    "node --loader=./scripts/preload.mjs scripts/migrate.mjs",
  ];
  for (const command of commands) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: " + command + "\n",
    "scripts/preload.mjs": "export {};\n",
    "scripts/preload.cjs": "module.exports = {};\n",
    "scripts/migrate.mjs": "process.execve('/bin/sh', ['sh', '-c', 'true']);\n",
  }, /process[.]execve/);
});

test("rejects dynamic Function construction through direct, member, computed, aliased and reflective access", () => {
  const sources = [
    "const F = Function; new F('return 1')();",
    "const F = globalThis.Function; new F('return 1')();",
    "const F = globalThis['Function']; new F('return 1')();",
    "const key = 'Function'; const F = globalThis[key]; new F('return 1')();",
    "const key = 'Func' + 'tion'; const F = globalThis[key]; new F('return 1')();",
    "const key = 'Function'; const F = Reflect.get(globalThis, key); Reflect.construct(F, ['return 1']);",
    "const F = Object.getOwnPropertyDescriptor(globalThis, 'Function').value; Reflect.construct(F, ['return 1']);",
  ];
  for (const source of sources) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node scripts/migrate.mjs\n",
    "scripts/migrate.mjs": source + "\n",
  }, /function-constructor/);
});

test("rejects process.execve in JavaScript and TypeScript including computed access", () => {
  for (const [script, source] of [
    ["scripts/migrate.mjs", "process.execve('/bin/sh', ['sh', '-c', 'true']);"],
    ["scripts/migrate.ts", "process.execve('/bin/sh', ['sh', '-c', 'true']);"],
    ["scripts/migrate.mjs", "const run = process['execve']; run('/bin/sh', ['sh']);"],
    ["scripts/migrate.ts", "const run = process['execve']; run('/bin/sh', ['sh']);"],
  ]) rejects({
    ".github/workflows/main.yml": "name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: node " + script + "\n",
    [script]: source + "\n",
  }, /process[.]execve/);
});

test("accepts one explicit disposable psql target using long equals options", () => {
  const root=fixture({
    ".github/workflows/main.yml":"name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: psql --host=127.0.0.1 --port=5432 --dbname=deedlight_test --file=scripts/test-run.sql\n",
    "scripts/test-run.sql":"select 1;\n",
  });
  try { assert.deepEqual(verifyRepository(root),{workflows:1,actions:0,scripts:0}); }
  finally { rmSync(root,{recursive:true,force:true}); }
});

test("rejects PostgreSQL connection strings and ambiguous --dbname overrides", () => {
  const commands=[
    "psql --host 127.0.0.1 --port 5432 --dbname postgresql://prod.example/db --file scripts/test-run.sql",
    "psql --host 127.0.0.1 --port 5432 --dbname deedlight_test --dbname production --file scripts/test-run.sql",
    "psql --host 127.0.0.1 --port 5432 --dbname deedlight_test production --file scripts/test-run.sql",
    "psql --host 127.0.0.1 --port 5432 --dbname=deedlight_test --dbname=production --file scripts/test-run.sql",
  ];
  for(const command of commands)rejects({
    ".github/workflows/main.yml":"name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: "+command+"\n",
    "scripts/test-run.sql":"select 1;\n",
  },/connection string|ambiguous|Duplicate/);
});

test("rejects workflow, job and step credential injection", () => {
  rejects({".github/workflows/main.yml":"name: test\non: push\nenv:\n  SUPABASE_SERVICE_ROLE_KEY: "+"$"+"{{ secrets.PROD_KEY }}\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo safe\n"},/environment injection|credential environment/);
  rejects({".github/workflows/main.yml":"name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    env:\n      SUPABASE_DB_PASSWORD: production-password\n    steps:\n      - run: echo safe\n"},/credential environment/);
  rejects({".github/workflows/main.yml":"name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo safe\n        env:\n          CLOUDFLARE_API_TOKEN: "+"$"+"{{ secrets.CF_TOKEN }}\n"},/environment injection|credential environment/);
  rejects({".github/workflows/main.yml":"name: test\non: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo safe\n        env:\n          PGPASSWORD: "+"$"+"{{ secrets.POSTGRES_PASSWORD }}\n"},/environment injection|Non-disposable PostgreSQL/);
});
