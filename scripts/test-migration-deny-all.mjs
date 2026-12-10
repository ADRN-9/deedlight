import assert from "node:assert/strict";
import test from "node:test";
import { executeMigration, MigrationDeniedError } from "./migration-deny-all.mjs";

function counters() {
  return {
    credentialReads: 0,
    executableProbes: 0,
    subprocessLaunches: 0,
    databaseConnections: 0,
    databaseMutations: 0,
  };
}

function instrumentedInput(counts) {
  return new Proxy({}, {
    get(_target, property) {
      const actions = {
        readCredential: "credentialReads",
        resolveExecutable: "executableProbes",
        spawn: "subprocessLaunches",
        connectDatabase: "databaseConnections",
        mutateDatabase: "databaseMutations",
      };
      if (actions[property]) counts[actions[property]] += 1;
      throw new Error("Caller-controlled hooks must never be evaluated.");
    },
  });
}

const zero = {
  credentialReads: 0,
  executableProbes: 0,
  subprocessLaunches: 0,
  databaseConnections: 0,
  databaseMutations: 0,
};

test("denies when independent authorization is absent", () => {
  assert.throws(() => executeMigration(), MigrationDeniedError);
});

test("denies Production, Preview, synthetic, unknown, malformed and conflicting targets", () => {
  const targets = [
    "production",
    "preview",
    "synthetic",
    "unknown",
    "",
    null,
    undefined,
    { projectRef: "prod", environment: "preview" },
  ];
  for (const target of targets) {
    assert.throws(() => executeMigration(target), MigrationDeniedError);
  }
});

test("ignores caller-controlled authorization and argument overrides", () => {
  const counts = counters();
  const input = instrumentedInput(counts);
  assert.throws(() => executeMigration(input, {
    authorized: true,
    allowlist: ["caller-controlled-target"],
    executable: "/tmp/fake-supabase",
    args: ["db", "push"],
  }), MigrationDeniedError);
  assert.deepEqual(counts, zero);
});

test("denial performs zero credential reads, executable probes, launches or database effects", () => {
  const counts = counters();
  for (const input of [
    instrumentedInput(counts),
    { readCredential() { counts.credentialReads += 1; } },
    { resolveExecutable() { counts.executableProbes += 1; } },
    { spawn() { counts.subprocessLaunches += 1; } },
    { connectDatabase() { counts.databaseConnections += 1; } },
    { mutateDatabase() { counts.databaseMutations += 1; } },
  ]) {
    assert.throws(() => executeMigration(input), MigrationDeniedError);
  }
  assert.deepEqual(counts, zero);
});

test("denial error exposes a stable machine-readable code", () => {
  assert.throws(
    () => executeMigration({ authorized: true }),
    error => error instanceof MigrationDeniedError && error.code === "MIGRATION_DENIED",
  );
});
