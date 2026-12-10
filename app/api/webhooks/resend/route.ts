import { createClient } from "@supabase/supabase-js";

import { createResendWebhookHandler } from "@/lib/delivery/resend-webhook-handler";

export const dynamic = "force-dynamic";

export async function POST(request: Request): Promise<Response> {
  const webhookSecret = process.env.RESEND_WEBHOOK_SECRET;
  const supabaseUrl = process.env.SUPABASE_URL;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  const senderEmail = process.env.DELIVERY_FROM_EMAIL;

  if (!webhookSecret || !supabaseUrl || !serviceRoleKey || !senderEmail) {
    return Response.json({ error: "Webhook service is not configured." }, { status: 503 });
  }

  const handler = createResendWebhookHandler({
    webhookSecret,
    senderEmail,
    recordEvent: async (event) => {
      const client = createClient(supabaseUrl, serviceRoleKey, {
        auth: {
          autoRefreshToken: false,
          detectSessionInUrl: false,
          persistSession: false,
        },
      });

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
    },
  });

  return handler(request);
}
