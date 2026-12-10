const baselineBefore = globalThis.__deedlightEnvReads.length;
await import("./migration-deny-all-process-baseline.mjs");
const baselineDelta = globalThis.__deedlightEnvReads.length - baselineBefore;
const beforeHelper = globalThis.__deedlightEnvReads.length;
const { executeMigration, MigrationDeniedError } = await import("./migration-deny-all.mjs");
const helperImportDelta = globalThis.__deedlightEnvReads.length - beforeHelper;
if (helperImportDelta > baselineDelta) {
  process.stderr.write("DENY_ALL_HELPER_READ_PROCESS_ENV_DURING_IMPORT\n");
  process.exitCode = 1;
} else {
  const beforeCall = globalThis.__deedlightEnvReads.length;
  try {
    executeMigration();
    process.stderr.write("DENY_ALL_HELPER_RETURNED_UNEXPECTEDLY\n");
    process.exitCode = 1;
  } catch (error) {
    if (!(error instanceof MigrationDeniedError) || error.code !== "MIGRATION_DENIED") {
      process.stderr.write("DENY_ALL_HELPER_FAILED_UNEXPECTEDLY: " + String(error) + "\n");
      process.exitCode = 1;
    } else if (globalThis.__deedlightEnvReads.length !== beforeCall) {
      process.stderr.write("DENY_ALL_HELPER_READ_PROCESS_ENV_DURING_DENIAL\n");
      process.exitCode = 1;
    } else process.stdout.write("DENY_ALL_PROCESS_PROBE: PASS\n");
  }
}
