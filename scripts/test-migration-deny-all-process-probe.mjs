const state = globalThis.__deedlightEffects;
if (!state || !state.moduleHooksInstalled || state.instrumentationFailures.length) {
  process.stderr.write("DENY_ALL_PROCESS_INSTRUMENTATION_UNAVAILABLE: " + String(state?.instrumentationFailures) + "\n");
  process.exitCode = 1;
} else {
  const fs = process.getBuiltinModule("node:fs");
  const beforeFsProbe = state.filesystemAttempts;
  state.instrumentationSelfTest = true;
  try { fs.readFileSync(new URL("./migration-deny-all.mjs", import.meta.url), "utf8"); } catch {}
  state.instrumentationSelfTest = false;
  if (state.filesystemAttempts !== beforeFsProbe + 1) {
    process.stderr.write("DENY_ALL_FILESYSTEM_INSTRUMENTATION_INEFFECTIVE\n");
    process.exitCode = 1;
  }

  const beforeEnvProbe = state.envWrites;
  try { process.env.__DEEDLIGHT_DENY_ALL_PROBE__ = "blocked"; } catch {}
  if (state.envWrites !== beforeEnvProbe + 1) {
    process.stderr.write("DENY_ALL_ENVIRONMENT_INSTRUMENTATION_INEFFECTIVE\n");
    process.exitCode = 1;
  }

  const fixtureUrl = new URL("./test-migration-deny-all-process-import-fixture.mjs", import.meta.url).href;
  state.moduleWatchUrls.add(fixtureUrl);
  let moduleImportBlocked = false;
  try { await import("./test-migration-deny-all-process-import-fixture.mjs"); }
  catch (error) { moduleImportBlocked = String(error).includes("MODULE_IMPORT_BLOCKED_BY_TEST_HARNESS"); }
  state.moduleWatchUrls.delete(fixtureUrl);
  if (!moduleImportBlocked || !state.moduleImports.some(event => event.parentURL === fixtureUrl)) {
    process.stderr.write("DENY_ALL_MODULE_IMPORT_INSTRUMENTATION_INEFFECTIVE\n");
    process.exitCode = 1;
  }
  state.moduleImports.length = 0;
  state.moduleLoads.length = 0;

  const baselineBefore = state.envReads.length;
  await import("./migration-deny-all-process-baseline.mjs");
  const baselineDelta = state.envReads.length - baselineBefore;
  const beforeHelper = {
    envReads: state.envReads.length,
    envWrites: state.envWrites,
    networkAttempts: state.networkAttempts,
    filesystemAttempts: state.filesystemAttempts,
    moduleImports: state.moduleImports.length,
    moduleLoads: state.moduleLoads.length
  };
  let helperImportError = null, helper = null;
  try { helper = await import("./migration-deny-all.mjs"); }
  catch (error) { helperImportError = error; }
  const helperImportDelta = state.envReads.length - beforeHelper.envReads;
  const helperChangedState = helperImportError !== null ||
    helperImportDelta > baselineDelta ||
    state.envWrites !== beforeHelper.envWrites ||
    state.networkAttempts !== beforeHelper.networkAttempts ||
    state.filesystemAttempts !== beforeHelper.filesystemAttempts ||
    state.moduleImports.length !== beforeHelper.moduleImports ||
    state.moduleLoads.length !== beforeHelper.moduleLoads;
  if (helperChangedState) {
    process.stderr.write("DENY_ALL_IMPORT_SIDE_EFFECT_DETECTED: " + String(helperImportError || "instrumented side effect") + "\n");
    process.exitCode = 1;
  } else {
    const beforeCall = {
      envReads: state.envReads.length,
      envWrites: state.envWrites,
      networkAttempts: state.networkAttempts,
      filesystemAttempts: state.filesystemAttempts,
      moduleImports: state.moduleImports.length,
      moduleLoads: state.moduleLoads.length
    };
    try {
      helper.executeMigration();
      process.stderr.write("DENY_ALL_HELPER_RETURNED_UNEXPECTEDLY\n");
      process.exitCode = 1;
    } catch (error) {
      const changed = state.envReads.length !== beforeCall.envReads ||
        state.envWrites !== beforeCall.envWrites ||
        state.networkAttempts !== beforeCall.networkAttempts ||
        state.filesystemAttempts !== beforeCall.filesystemAttempts ||
        state.moduleImports.length !== beforeCall.moduleImports ||
        state.moduleLoads.length !== beforeCall.moduleLoads;
      if (!(error instanceof helper.MigrationDeniedError) || error.code !== "MIGRATION_DENIED" || changed) {
        process.stderr.write("DENY_ALL_DENIAL_SIDE_EFFECT_OR_ERROR_DETECTED: " + String(error) + "\n");
        process.exitCode = 1;
      } else process.stdout.write("DENY_ALL_PROCESS_PROBE: PASS\n");
    }
  }
}
