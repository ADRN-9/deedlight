import "server-only";

import { getSupabaseServerIdentity } from "./build-identity";

export { getSupabaseServerIdentity } from "./build-identity";

function readAnonKey(env: Record<string, string | undefined>): string {
  const value = env.NEXT_PUBLIC_SUPABASE_ANON_KEY ?? "";
  if (
    value !== value.trim() ||
    /[\r\n]/.test(value) ||
    /(?:YOUR_|REPLACE_)/i.test(value)
  ) {
    throw new Error("NEXT_PUBLIC_SUPABASE_ANON_KEY is malformed.");
  }
  return value;
}

export function getSupabaseConfig(
  env: Record<string, string | undefined> = process.env,
) {
  const identity = getSupabaseServerIdentity(env);
  const anonKey = readAnonKey(env);

  return {
    url: identity.url,
    projectRef: identity.projectRef,
    environment: identity.environment,
    anonKey,
    isConfigured: Boolean(anonKey),
    rawUrlIsValid: true,
    urlFallbackUsed: false,
  };
}
