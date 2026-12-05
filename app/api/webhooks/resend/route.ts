import { createClient } from "@supabase/supabase-js";

import {
  parseResendProviderEvent,
  RESEND_WEBHOOK_MAX_BODY_BYTES,
  verifyResendWebhookSignature,
} from "@/lib/delivery/resend-webhook";

export const dynamic = "force-dynamic";

export async function POST(request: Request): Promise<Response> {
  const webhookSecret = process.env.RESEND_WEBHOOK_SECRET;
  const supabaseUrl = process.env.SUPABASE_URL;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  const senderEmail = process.env.DELIVERY_FROM_EMAIL;

  if (!webhookSecret || !supabaseUrl || !serviceRoleKey || !senderEmail) {
    return Response.json({ error: "Webhook service is not configured." }, { status: 503 });
  }

  const contentLength = Number(request.headers.get("content-length") ?? "0");
  if (Number.isFinite(contentLength) && contentLength > RESEND_WEBHOOK_MAX_BODY_BYTES) {
    return Response.json({ error: "Payload too large." }, { status: 413 });
  }

  let payload: string;
  let rawPayload = new Uint8Array(0);
  try {
    if (!request.body) {
      return Response.json({ error: "Request body is required." }, { status: 400 });
    }
    const reader = request.body.getReader();
    const chunks: Uint8Array[] = [];
    let totalBytes = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      totalBytes += value.byteLength;
      if (totalBytes > RESEND_WEBHOOK_MAX_BODY_BYTES) {
        await reader.cancel();
        return Response.json({ error: "Payload too large." }, { status: 413 });
      }
      chunks.push(value);
    }
    const bytes = new Uint8Array(totalBytes);
    let offset = 0;
    for (const chunk of chunks) {
      bytes.set(chunk, offset);
      offset += chunk.byteLength;
    }
    rawPayload = bytes;
    payload = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return Response.json({ error: "Invalid request body." }, { status: 400 });
  }

  const eventId = request.headers.get("svix-id");
  const timestamp = request.headers.get("svix-timestamp");
  const signature = request.headers.get("svix-signature");
  const verified = await verifyResendWebhookSignature({
    payload: rawPayload,
    webhookSecret,
    id: eventId,
    timestamp,
    signature,
  });
  if (!verified || !eventId) {
    return Response.json({ error: "Invalid webhook signature." }, { status: 401 });
  }

  let event;
  try {
    event = parseResendProviderEvent(eventId, payload, senderEmail);
  } catch {
    return Response.json({ error: "Invalid provider event." }, { status: 400 });
  }
  if (!event) {
    return Response.json({ accepted: true, ignored: true }, { status: 202 });
  }

  const client = createClient(supabaseUrl, serviceRoleKey, {
    auth: {
      autoRefreshToken: false,
      detectSessionInUrl: false,
      persistSession: false,
    },
  });

  const { data, error } = await client.rpc("record_resend_provider_event", {
    p_provider_event_id: event.eventId,
    p_event_type: event.eventType,
    p_provider_email_id: event.providerEmailId,
    p_recipient_email: event.recipientEmail,
    p_bounce_class: event.bounceClass,
    p_occurred_at: event.occurredAt,
  });

  if (error || !data || typeof data !== "object") {
    console.error("Resend provider event persistence failed", { eventId: event.eventId });
    return Response.json({ error: "Provider event persistence unavailable." }, { status: 503 });
  }

  return Response.json({ accepted: true });
}
