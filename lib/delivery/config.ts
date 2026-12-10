import "server-only";

import { getSupabaseServerIdentity } from "../supabase/config";

export type DisabledDeliveryRuntimeConfig = {
  enabled: false;
};

export type EnabledDeliveryRuntimeConfig = {
  enabled: true;
  provider: "resend";
  environment: "development" | "test" | "preview" | "production";
  supabaseProjectRef: string;
  supabaseUrl: string;
  supabaseServiceRoleKey: string;
  resendApiKey: string;
  fromEmail: string;
  siteOrigin: string;
  batchSize: number;
};

export type DeliveryRuntimeConfig =
  | DisabledDeliveryRuntimeConfig
  | EnabledDeliveryRuntimeConfig;

function requireValue(env: Record<string, string | undefined>, name: string) {
  const value = env[name];
  if (
    !value ||
    value !== value.trim() ||
    /[\r\n]/.test(value) ||
    /(?:YOUR_|REPLACE_)/i.test(value)
  ) {
    throw new Error(`Missing or malformed delivery configuration: ${name}`);
  }
  return value;
}

function requireHttpsOrigin(value: string, name: string) {
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    throw new Error(`Invalid delivery configuration URL: ${name}`);
  }

  if (parsed.protocol !== "https:" || parsed.username || parsed.password) {
    throw new Error(`Delivery configuration must use a credential-free HTTPS URL: ${name}`);
  }

  return parsed.origin;
}

export function parseDeliveryRuntimeConfig(
  env: Record<string, string | undefined>,
): DeliveryRuntimeConfig {
  if (env.DELIVERY_ENABLED !== "true") {
    return { enabled: false };
  }

  const identity = getSupabaseServerIdentity(env);
  const provider = requireValue(env, "DELIVERY_PROVIDER");
  if (provider !== "resend") {
    throw new Error("Unsupported delivery provider.");
  }

  const supabaseUrl = requireValue(env, "SUPABASE_URL");
  if (supabaseUrl !== identity.url) {
    throw new Error("Delivery Supabase URL does not match the validated project identity.");
  }

  const siteOrigin = requireHttpsOrigin(
    requireValue(env, "NEXT_PUBLIC_SITE_URL"),
    "NEXT_PUBLIC_SITE_URL",
  );

  const fromEmail = requireValue(env, "DELIVERY_FROM_EMAIL");
  if (
    fromEmail.length > 320 ||
    /[\r\n]/.test(fromEmail) ||
    !fromEmail.includes("@")
  ) {
    throw new Error("DELIVERY_FROM_EMAIL is invalid.");
  }

  const rawBatchSize = env.DELIVERY_BATCH_SIZE?.trim() || "25";
  const batchSize = Number.parseInt(rawBatchSize, 10);
  if (!Number.isInteger(batchSize) || String(batchSize) !== rawBatchSize || batchSize < 1 || batchSize > 100) {
    throw new Error("DELIVERY_BATCH_SIZE must be an integer between 1 and 100.");
  }

  return {
    enabled: true,
    provider,
    environment: identity.environment,
    supabaseProjectRef: identity.projectRef,
    supabaseUrl: identity.url,
    supabaseServiceRoleKey: requireValue(env, "SUPABASE_SERVICE_ROLE_KEY"),
    resendApiKey: requireValue(env, "RESEND_API_KEY"),
    fromEmail,
    siteOrigin,
    batchSize,
  };
}
