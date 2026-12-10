import { spawnSync } from "node:child_process";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

import {
  parseDeedlightEnvironment,
  resolveSupabaseMigrationTarget,
} from "../lib/supabase/identity.ts";
import { getTrustedSupabaseProjectRef } from "../lib/supabase/trusted-project.ts";

function requireCredential(env, name) {
  const value = env[name];
  if (
    typeof value !== "string" ||
    !value ||
    value !== value.trim() ||
    /[\r\n]/.test(value) ||
    /(?:YOUR_|REPLACE_)/i.test(value)
  ) {
    throw new Error(`${name} is required before migration commands can run.`);
  }
  return value;
}

function executeCommand(command, args, env) {
  const result = spawnSync(command, args, { env, stdio: "inherit" });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw new Error(`${command} exited unsuccessfully; migration sequence stopped.`);
  }
}

export function runSupabaseMigrations(
  env,
  runCommand = executeCommand,
) {
  const environment = parseDeedlightEnvironment(env.DEEDLIGHT_ENVIRONMENT);
  const target = resolveSupabaseMigrationTarget({
    environment,
    expectedProjectRef: env.SUPABASE_EXPECTED_PROJECT_REF,
    trustedProjectRef: getTrustedSupabaseProjectRef(environment),
    targetProjectRef: env.SUPABASE_PROJECT_REF,
    url: env.SUPABASE_URL,
  });

  requireCredential(env, "SUPABASE_ACCESS_TOKEN");
  requireCredential(env, "SUPABASE_DB_PASSWORD");

  runCommand("supabase", ["link", "--project-ref", target.projectRef], env);
  runCommand("supabase", ["db", "push"], env);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    runSupabaseMigrations(process.env);
  } catch (error) {
    const message = error instanceof Error ? error.message : "Supabase migration failed closed.";
    process.stderr.write(`${message}\n`);
    process.exitCode = 1;
  }
}
