import { createClient } from "@supabase/supabase-js";

import { createResendWebhookHandler } from "@/lib/delivery/resend-webhook-handler";
import { createResendWebhookEventRecorder } from "@/lib/delivery/resend-webhook-runtime";

export const dynamic = "force-dynamic";

export async function POST(request: Request): Promise<Response> {
  const webhookSecret = process.env.RESEND_WEBHOOK_SECRET;
  const senderEmail = process.env.DELIVERY_FROM_EMAIL;

  if (!webhookSecret || !senderEmail) {
    return Response.json({ error: "Webhook service is not configured." }, { status: 503 });
  }

  let recordEvent: ReturnType<typeof createResendWebhookEventRecorder>;
  try {
    // Validate identity before constructing any privileged client. The recorder
    // creates the service-role client only after the handler verifies the signature.
    recordEvent = createResendWebhookEventRecorder(process.env, createClient);
  } catch {
    return Response.json({ error: "Webhook service is not configured." }, { status: 503 });
  }

  const handler = createResendWebhookHandler({
    webhookSecret,
    senderEmail,
    recordEvent,
  });

  return handler(request);
}
