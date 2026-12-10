import {
  parseDeedlightEnvironment,
  resolveSupabaseProjectIdentity,
} from "./identity";
import { getTrustedSupabaseProjectRef } from "./trusted-project";

export type SupabaseServerIdentity = ReturnType<typeof resolveSupabaseProjectIdentity>;

export function getSupabaseServerIdentity(
  env: Record<string, string | undefined> = process.env,
): SupabaseServerIdentity {
  const environment = parseDeedlightEnvironment(env.DEEDLIGHT_ENVIRONMENT);
  const trustedProjectRef = getTrustedSupabaseProjectRef(environment);

  return resolveSupabaseProjectIdentity({
    environment,
    expectedProjectRef: env.SUPABASE_EXPECTED_PROJECT_REF,
    trustedProjectRef,
    publicEnvironment: env.NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT,
    publicExpectedProjectRef: env.NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF,
    url: env.NEXT_PUBLIC_SUPABASE_URL,
    serverUrl: env.SUPABASE_URL,
  });
}

export function assertSupabaseServerIdentity(
  env: Record<string, string | undefined> = process.env,
): SupabaseServerIdentity {
  return getSupabaseServerIdentity(env);
}
