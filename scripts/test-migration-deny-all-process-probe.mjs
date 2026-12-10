const state = globalThis.__deedlightEffects;
if (!state || !state.instrumentation) throw new Error("PROCESS_INSTRUMENTATION_NOT_INSTALLED");

const snapshot = () => ({
  envAccesses: state.envAccesses,
  envReads: state.envReads,
  envWrites: state.envWrites,
  envDeletes: state.envDeletes,
  envDefines: state.envDefines,
  envEnumerations: state.envEnumerations,
  envReplacements: state.envReplacements,
  networkAttempts: state.networkAttempts,
  filesystemAttempts: state.filesystemAttempts,
});
const delta = (after, before) => Object.keys(before).filter(key => after[key] !== before[key]);
const beforeBaseline = snapshot();
await import("./migration-deny-all-process-baseline.mjs");
const afterBaseline = snapshot();
const beforeHelper = snapshot();
const { executeMigration, MigrationDeniedError } = await import("./migration-deny-all.mjs");
const afterHelperImport = snapshot();

const baselineObservableCounters = ["envAccesses", "envReads", "envEnumerations", "filesystemAttempts"];
const exceededBaseline = baselineObservableCounters.filter(key =>
  afterHelperImport[key] - beforeHelper[key] > afterBaseline[key] - beforeBaseline[key]
);
const unexpectedImportChanges = delta(afterHelperImport, beforeHelper).filter(key => !baselineObservableCounters.includes(key));
if (exceededBaseline.length) {
  process.stderr.write("DENY_ALL_IMPORT_OBSERVATION_DELTA_EXCEEDED_BASELINE: " + exceededBaseline.join(",") + "\n");
  process.exitCode = 1;
} else if (unexpectedImportChanges.length) {
  process.stderr.write("DENY_ALL_IMPORT_SIDE_EFFECT_DETECTED: " + unexpectedImportChanges.join(",") + "\n");
  process.exitCode = 1;
} else {
  const beforeCall = snapshot();
  try {
    executeMigration();
    process.stderr.write("DENY_ALL_HELPER_RETURNED_UNEXPECTEDLY\n");
    process.exitCode = 1;
  } catch (error) {
    const changed = delta(snapshot(), beforeCall);
    if (!(error instanceof MigrationDeniedError) || error.code !== "MIGRATION_DENIED" || changed.length) {
      process.stderr.write("DENY_ALL_DENIAL_SIDE_EFFECT_OR_ERROR_DETECTED: " + String(error) + " " + changed.join(",") + "\n");
      process.exitCode = 1;
    } else {
      const beforeCanaries = snapshot();
      const expectBlocked = async (label, operation) => {
        try { await operation(); }
        catch { return true; }
        process.stderr.write("PROCESS_INSTRUMENTATION_CANARY_NOT_BLOCKED: " + label + "\n");
        return false;
      };
      const api = state.instrumentation;
      const canaries = await Promise.all([
        expectBlocked("environment delete", () => { delete process.env.__DEEDLIGHT_PROBE_DELETE; }),
        expectBlocked("environment defineProperty", () => Object.defineProperty(process.env, "__DEEDLIGHT_PROBE_DEFINE", { value: "x" })),
        expectBlocked("filesystem stat", () => api.fs.statSync("/etc/passwd")),
        expectBlocked("filesystem lstat", () => api.fs.lstatSync("/etc/passwd")),
        expectBlocked("filesystem statfs", () => api.fs.statfsSync("/etc")),
        expectBlocked("filesystem directory read", () => api.fs.readdirSync("/tmp")),
        expectBlocked("filesystem directory open", () => api.fs.opendirSync("/tmp")),
        expectBlocked("filesystem promises metadata", () => api.fsp.stat("/etc/passwd")),
        expectBlocked("filesystem promises directory read", () => api.fsp.readdir("/tmp")),
        expectBlocked("network fetch", () => globalThis.fetch("http://127.0.0.1/")),
        expectBlocked("TCP connect", () => new api.net.Socket().connect(1, "127.0.0.1")),
        expectBlocked("HTTP request", () => api.http.request("http://127.0.0.1/")),
        expectBlocked("HTTP2 connect", () => api.http2.connect("http://127.0.0.1/")),
        expectBlocked("UDP socket", () => api.dgram.createSocket("udp4")),
        expectBlocked("DNS lookup", () => api.dns.lookup("localhost"))
      ]);
      Object.keys(process.env);
      const afterCanaries = snapshot();
      if (canaries.some(result => !result) ||
          afterCanaries.envDeletes <= beforeCanaries.envDeletes ||
          afterCanaries.envDefines <= beforeCanaries.envDefines ||
          afterCanaries.envEnumerations <= beforeCanaries.envEnumerations ||
          afterCanaries.filesystemAttempts <= beforeCanaries.filesystemAttempts ||
          afterCanaries.networkAttempts <= beforeCanaries.networkAttempts) {
        process.exitCode = 1;
      } else {
        process.stdout.write("DENY_ALL_PROCESS_PROBE: PASS (instrumented Node APIs; not kernel-wide)\n");
      }
    }
  }
}
