import { resolvePublicSupabaseProjectIdentity } from "./identity";

const browserEnvironment = {
  environment: process.env.NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT,
  expectedProjectRef: process.env.NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF,
  url: process.env.NEXT_PUBLIC_SUPABASE_URL,
  anonKey: process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY,
};

export function getSupabaseBrowserConfig(
  env: Record<string, string | undefined> = browserEnvironment,
) {
  const identity = resolvePublicSupabaseProjectIdentity({
    environment: env.environment,
    expectedProjectRef: env.expectedProjectRef,
    url: env.url,
  });
  const anonKey = env.anonKey ?? "";

  if (
    anonKey !== anonKey.trim() ||
    /[\r\n]/.test(anonKey) ||
    /(?:YOUR_|REPLACE_)/i.test(anonKey)
  ) {
    throw new Error("NEXT_PUBLIC_SUPABASE_ANON_KEY is malformed.");
  }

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
