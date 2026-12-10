import "server-only";

import { createClient, type SupabaseClient } from "@supabase/supabase-js";

import { getSupabaseServerIdentity } from "../supabase/config";

export type ResendWebhookProviderEvent = {
  eventId: string;
  eventType: string;
  providerEmailId: string;
  recipientEmail: string;
  bounceClass: string | null;
  occurredAt: string;
  deliveryLedgerId: string | null;
};

type SupabaseClientFactory = typeof createClient;

function requireServiceRoleKey(env: Record<string, string | undefined>): string {
  const value = env.SUPABASE_SERVICE_ROLE_KEY ?? "";
  if (
    !value ||
    value !== value.trim() ||
    /[\r\n]/.test(value) ||
    /(?:YOUR_|REPLACE_)/i.test(value)
  ) {
    throw new Error("SUPABASE_SERVICE_ROLE_KEY is missing or malformed.");
  }
  return value;
}

export function createResendWebhookEventRecorder(
  env: Record<string, string | undefined> = process.env,
  createServiceClient: SupabaseClientFactory = createClient,
): (event: ResendWebhookProviderEvent) => Promise<{ data: unknown; error: unknown }> {
  const identity = getSupabaseServerIdentity(env);
  const serviceRoleKey = requireServiceRoleKey(env);

  return async (event) => {
    const client = createServiceClient(identity.url, serviceRoleKey, {
      auth: {
        autoRefreshToken: false,
        detectSessionInUrl: false,
        persistSession: false,
      },
    }) as SupabaseClient;

    const { data, error } = await client.rpc("record_resend_provider_event_correlated", {
      p_provider_event_id: event.eventId,
      p_event_type: event.eventType,
      p_provider_email_id: event.providerEmailId,
      p_recipient_email: event.recipientEmail,
      p_bounce_class: event.bounceClass,
      p_occurred_at: event.occurredAt,
      p_delivery_ledger_id: event.deliveryLedgerId,
    });

    if (error) {
      console.error("Resend provider event persistence failed", { eventId: event.eventId });
    }
    return { data, error };
  };
}
