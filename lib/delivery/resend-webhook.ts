export type ResendProviderEvent = {
  eventId: string;
  eventType:
    | "email.bounced"
    | "email.complained"
    | "email.delivered"
    | "email.delivery_delayed"
    | "email.suppressed";
  providerEmailId: string;
  recipientEmail: string;
  bounceClass: "hard" | "soft" | null;
  occurredAt: string;
  deliveryLedgerId: string | null;
};

const MAX_CLOCK_SKEW_SECONDS = 5 * 60;
const MAX_BODY_BYTES = 64 * 1024;

function decodeBase64(value: string): Uint8Array {
  const binary = atob(value);
  return Uint8Array.from(binary, (character) => character.charCodeAt(0));
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isEmail(value: unknown): value is string {
  return typeof value === "string" &&
    value.length >= 3 &&
    value.length <= 320 &&
    !/\s/.test(value) &&
    /^[^@]+@[^@]+\.[^@]+$/.test(value);
}

function senderAddress(value: unknown): string | null {
  if (typeof value !== "string" || value.length > 400) return null;
  const trimmed = value.trim();
  const bracketed = /^.*<([^<>]+)>$/.exec(trimmed);
  const address = (bracketed?.[1] ?? trimmed).trim().toLowerCase();
  return isEmail(address) ? address : null;
}

export async function verifyResendWebhookSignature(input: {
  payload: string | Uint8Array;
  webhookSecret: string;
  id: string | null;
  timestamp: string | null;
  signature: string | null;
  nowSeconds?: number;
}): Promise<boolean> {
  const { payload, webhookSecret, id, timestamp, signature } = input;
  if (
    !webhookSecret.startsWith("whsec_") ||
    !id ||
    id.length > 255 ||
    !/^[A-Za-z0-9._-]+$/.test(id) ||
    !timestamp ||
    !/^\d{1,12}$/.test(timestamp) ||
    !signature ||
    signature.length > 4096
  ) return false;

  const timestampSeconds = Number(timestamp);
  const nowSeconds = input.nowSeconds ?? Math.floor(Date.now() / 1000);
  if (
    !Number.isSafeInteger(timestampSeconds) ||
    Math.abs(nowSeconds - timestampSeconds) > MAX_CLOCK_SKEW_SECONDS
  ) return false;

  let secretBytes: Uint8Array;
  try {
    secretBytes = decodeBase64(webhookSecret.slice("whsec_".length));
  } catch {
    return false;
  }
  if (secretBytes.length < 16) return false;

  let key: CryptoKey;
  try {
    key = await crypto.subtle.importKey(
      "raw",
      toArrayBuffer(secretBytes),
      { name: "HMAC", hash: "SHA-256" },
      false,
      ["verify"],
    );
  } catch {
    return false;
  }

  const payloadBytes = typeof payload === "string" ? new TextEncoder().encode(payload) : payload;
  const signedPrefix = new TextEncoder().encode(`${id}.${timestamp}.`);
  const signedContent = new Uint8Array(signedPrefix.length + payloadBytes.length);
  signedContent.set(signedPrefix);
  signedContent.set(payloadBytes, signedPrefix.length);
  const signatures = signature.split(/\s+/).flatMap((part) => {
    const match = /^v1,([A-Za-z0-9+/]+={0,2})$/.exec(part);
    if (!match) return [];
    try {
      return [decodeBase64(match[1])];
    } catch {
      return [];
    }
  });

  for (const candidate of signatures) {
    try {
      if (await crypto.subtle.verify("HMAC", key, toArrayBuffer(candidate), toArrayBuffer(signedContent))) return true;
    } catch {
      return false;
    }
  }
  return false;
}

export function parseResendProviderEvent(
  eventId: string,
  payload: string,
  expectedSender: string,
): ResendProviderEvent | null {
  if (payload.length > MAX_BODY_BYTES) throw new Error("Webhook payload is too large.");

  let parsed: unknown;
  try {
    parsed = JSON.parse(payload);
  } catch {
    throw new Error("Webhook payload is not valid JSON.");
  }
  if (!isRecord(parsed) || typeof parsed.type !== "string") {
    throw new Error("Webhook event shape is invalid.");
  }

  const supported = new Set([
    "email.bounced",
    "email.complained",
    "email.delivered",
    "email.delivery_delayed",
    "email.suppressed",
  ]);
  if (!supported.has(parsed.type)) return null;

  const data = parsed.data;
  if (!isRecord(data)) throw new Error("Webhook event data is invalid.");
  const expectedSenderAddress = senderAddress(expectedSender);
  const actualSenderAddress = senderAddress(data.from);
  if (!expectedSenderAddress || !actualSenderAddress) {
    throw new Error("Webhook sender identity is invalid.");
  }
  if (actualSenderAddress !== expectedSenderAddress) return null;

  const recipients = data.to;
  if (!Array.isArray(recipients) || recipients.length !== 1 || !isEmail(recipients[0])) {
    throw new Error("Webhook must identify exactly one valid recipient.");
  }
  if (
    typeof data.email_id !== "string" ||
    data.email_id.length < 1 ||
    data.email_id.length > 255
  ) throw new Error("Webhook provider email ID is invalid.");

  let deliveryLedgerId: string | null = null;
  if (data.tags !== undefined && data.tags !== null) {
    if (!isRecord(data.tags)) throw new Error("Webhook tags are invalid.");
    const taggedLedgerId = data.tags.deedlight_ledger_id;
    if (taggedLedgerId !== undefined) {
      if (
        typeof taggedLedgerId !== "string" ||
        !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(taggedLedgerId)
      ) throw new Error("Webhook delivery ledger tag is invalid.");
      deliveryLedgerId = taggedLedgerId.toLowerCase();
    }
  }

  const occurredAt = typeof parsed.created_at === "string"
    ? new Date(parsed.created_at)
    : new Date(Number.NaN);
  if (Number.isNaN(occurredAt.getTime())) {
    throw new Error("Webhook event timestamp is invalid.");
  }

  let bounceClass: "hard" | "soft" | null = null;
  if (parsed.type === "email.bounced") {
    if (!isRecord(data.bounce)) {
      throw new Error("Bounce classification is missing.");
    }
    const bounceType = data.bounce.type;
    if (bounceType === "Permanent") bounceClass = "hard";
    else if (bounceType === "Transient") bounceClass = "soft";
    else throw new Error("Bounce classification is unsupported.");
  }

  return {
    eventId,
    eventType: parsed.type as ResendProviderEvent["eventType"],
    providerEmailId: data.email_id,
    recipientEmail: recipients[0].trim().toLowerCase(),
    bounceClass,
    occurredAt: occurredAt.toISOString(),
    deliveryLedgerId,
  };
}

export const RESEND_WEBHOOK_MAX_BODY_BYTES = MAX_BODY_BYTES;
