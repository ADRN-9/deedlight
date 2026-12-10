const state = globalThis.__deedlightEffects;
const baselineBefore = state.envReads.length;
await import("./migration-deny-all-process-baseline.mjs");
const baselineDelta = state.envReads.length - baselineBefore;
const beforeHelper = {
  envReads: state.envReads.length,
  envWrites: state.envWrites,
  networkAttempts: state.networkAttempts,
  filesystemAttempts: state.filesystemAttempts,
};
const { executeMigration, MigrationDeniedError } = await import("./migration-deny-all.mjs");
const helperImportDelta = state.envReads.length - beforeHelper.envReads;

const fs = process.getBuiltinModule("node:fs");
const fsp = process.getBuiltinModule("node:fs/promises");
const blockedFs = () => { state.filesystemAttempts += 1; throw new Error("FILESYSTEM_ACCESS_BLOCKED_BY_TEST_HARNESS"); };
for (const name of ["readFile", "readFileSync", "open", "openSync", "createReadStream", "writeFile", "writeFileSync", "appendFile", "appendFileSync", "mkdir", "mkdirSync", "rm", "rmSync", "unlink", "unlinkSync"]) {
  if (typeof fs[name] === "function") fs[name] = blockedFs;
}
for (const name of ["readFile", "open", "writeFile", "appendFile", "mkdir", "rm", "unlink"]) {
  if (typeof fsp[name] === "function") fsp[name] = blockedFs;
}

if (helperImportDelta > baselineDelta ||
    state.envWrites !== beforeHelper.envWrites ||
    state.networkAttempts !== beforeHelper.networkAttempts ||
    state.filesystemAttempts !== beforeHelper.filesystemAttempts) {
  process.stderr.write("DENY_ALL_IMPORT_SIDE_EFFECT_DETECTED\n");
  process.exitCode = 1;
} else {
  const beforeCall = {
    envReads: state.envReads.length,
    envWrites: state.envWrites,
    networkAttempts: state.networkAttempts,
    filesystemAttempts: state.filesystemAttempts,
  };
  try {
    executeMigration();
    process.stderr.write("DENY_ALL_HELPER_RETURNED_UNEXPECTEDLY\n");
    process.exitCode = 1;
  } catch (error) {
    const changed = state.envReads.length !== beforeCall.envReads ||
      state.envWrites !== beforeCall.envWrites ||
      state.networkAttempts !== beforeCall.networkAttempts ||
      state.filesystemAttempts !== beforeCall.filesystemAttempts;
    if (!(error instanceof MigrationDeniedError) || error.code !== "MIGRATION_DENIED" || changed) {
      process.stderr.write("DENY_ALL_DENIAL_SIDE_EFFECT_OR_ERROR_DETECTED: " + String(error) + "\n");
      process.exitCode = 1;
    } else process.stdout.write("DENY_ALL_PROCESS_PROBE: PASS\n");
  }
}
