import {
  parseResendProviderEvent,
  RESEND_WEBHOOK_MAX_BODY_BYTES,
  verifyResendWebhookSignature,
  type ResendProviderEvent,
} from "./resend-webhook.ts";

export type ResendWebhookHandlerDependencies = {
  webhookSecret: string;
  senderEmail: string;
  nowSeconds?: number;
  recordEvent: (event: ResendProviderEvent) => Promise<{
    data: unknown;
    error: unknown;
  }>;
};

export function createResendWebhookHandler(dependencies: ResendWebhookHandlerDependencies) {
  return async function handleResendWebhook(request: Request): Promise<Response> {
    const contentLength = Number(request.headers.get("content-length") ?? "0");
    if (Number.isFinite(contentLength) && contentLength > RESEND_WEBHOOK_MAX_BODY_BYTES) {
      return Response.json({ error: "Payload too large." }, { status: 413 });
    }

    let payload: string;
    let rawPayload: Uint8Array;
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
      rawPayload = new Uint8Array(totalBytes);
      let offset = 0;
      for (const chunk of chunks) {
        rawPayload.set(chunk, offset);
        offset += chunk.byteLength;
      }
      payload = new TextDecoder("utf-8", { fatal: true }).decode(rawPayload);
    } catch {
      return Response.json({ error: "Invalid request body." }, { status: 400 });
    }

    const eventId = request.headers.get("svix-id");
    const verified = await verifyResendWebhookSignature({
      payload: rawPayload,
      webhookSecret: dependencies.webhookSecret,
      id: eventId,
      timestamp: request.headers.get("svix-timestamp"),
      signature: request.headers.get("svix-signature"),
      nowSeconds: dependencies.nowSeconds,
    });
    if (!verified || !eventId) {
      return Response.json({ error: "Invalid webhook signature." }, { status: 401 });
    }

    let event: ResendProviderEvent | null;
    try {
      event = parseResendProviderEvent(eventId, payload, dependencies.senderEmail);
    } catch {
      return Response.json({ error: "Invalid provider event." }, { status: 400 });
    }
    if (!event) {
      return Response.json({ accepted: true, ignored: true }, { status: 202 });
    }

    try {
      const { data, error } = await dependencies.recordEvent(event);
      if (error || !data || typeof data !== "object" || Array.isArray(data)) {
        return Response.json({ error: "Provider event persistence unavailable." }, { status: 503 });
      }
    } catch {
      return Response.json({ error: "Provider event persistence unavailable." }, { status: 503 });
    }

    return Response.json({ accepted: true }, { status: 200 });
  };
}
