import assert from "node:assert/strict";
import test from "node:test";
import { webcrypto } from "node:crypto";

import {
  parseResendProviderEvent as parseProviderEvent,
  verifyResendWebhookSignature,
} from "../lib/delivery/resend-webhook.ts";
import { createResendWebhookHandler } from "../lib/delivery/resend-webhook-handler.ts";

const parseResendProviderEvent = (eventId, body) =>
  parseProviderEvent(eventId, body, "Deedlight <hello@example.test>");

if (!globalThis.crypto) globalThis.crypto = webcrypto;

const secretBytes = Buffer.from("deedlight-test-webhook-secret-32-bytes", "utf8");
const secret = `whsec_${secretBytes.toString("base64")}`;
const nowSeconds = 1_800_000_000;

async function signedHeaders(payload, overrides = {}) {
  const id = "evt_test_123";
  const timestamp = String(nowSeconds);
  const key = await webcrypto.subtle.importKey(
    "raw",
    secretBytes,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await webcrypto.subtle.sign(
    "HMAC",
    key,
    new TextEncoder().encode(`${id}.${timestamp}.${payload}`),
  );
  return {
    id,
    timestamp,
    signature: `v1,${Buffer.from(signature).toString("base64")}`,
    ...overrides,
  };
}

function payload(type, data = {}) {
  return JSON.stringify({
    type,
    created_at: "2026-12-05T08:00:00.000Z",
    data: {
      email_id: "re_123456789",
      from: "Deedlight <hello@example.test>",
      to: ["member@example.test"],
      ...data,
    },
  });
}

test("Resend webhook accepts a valid signature over the exact raw body", async () => {
  const body = payload("email.delivered");
  const headers = await signedHeaders(body);
  assert.equal(await verifyResendWebhookSignature({
    payload: body,
    webhookSecret: secret,
    ...headers,
    nowSeconds,
  }), true);
});

test("Resend webhook accepts any valid v1 signature in a multi-signature header", async () => {
  const body = payload("email.delivered");
  const headers = await signedHeaders(body);
  assert.equal(await verifyResendWebhookSignature({
    payload: body,
    webhookSecret: secret,
    ...headers,
    signature: `v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= ${headers.signature}`,
    nowSeconds,
  }), true);
});

test("Resend webhook rejects modified bodies and wrong secrets", async () => {
  const body = payload("email.delivered");
  const headers = await signedHeaders(body);
  assert.equal(await verifyResendWebhookSignature({
    payload: `${body} `,
    webhookSecret: secret,
    ...headers,
    nowSeconds,
  }), false);
  assert.equal(await verifyResendWebhookSignature({
    payload: body,
    webhookSecret: `whsec_${Buffer.from("different secret bytes 123456789").toString("base64")}`,
    ...headers,
    nowSeconds,
  }), false);
});

test("Resend webhook rejects stale timestamps and malformed signature headers", async () => {
  const body = payload("email.delivered");
  const headers = await signedHeaders(body);
  assert.equal(await verifyResendWebhookSignature({
    payload: body,
    webhookSecret: secret,
    ...headers,
    nowSeconds: nowSeconds + 301,
  }), false);
  assert.equal(await verifyResendWebhookSignature({
    payload: body,
    webhookSecret: secret,
    ...headers,
    signature: "v2,invalid",
    nowSeconds,
  }), false);
  assert.equal(await verifyResendWebhookSignature({
    payload: body,
    webhookSecret: secret,
    ...headers,
    id: "bad id with spaces",
    nowSeconds,
  }), false);
});

test("Resend webhook rejects missing, malformed and undersized secrets", async () => {
  const body = payload("email.delivered");
  const headers = await signedHeaders(body);
  for (const webhookSecret of ["", "wrong_prefix_secret", "whsec_not-base64", `whsec_${Buffer.from("short").toString("base64")}`]) {
    assert.equal(await verifyResendWebhookSignature({
      payload: body,
      webhookSecret,
      ...headers,
      nowSeconds,
    }), false);
  }
});

test("permanent Resend bounce is classified as a hard bounce", () => {
  const event = parseResendProviderEvent("evt_hard", payload("email.bounced", {
    bounce: { type: "Permanent", subType: "General", message: "redacted" },
  }));
  assert.equal(event?.bounceClass, "hard");
  assert.equal(event?.eventType, "email.bounced");
  assert.equal(event?.recipientEmail, "member@example.test");
});

test("transient Resend bounce is classified as a soft bounce", () => {
  const event = parseResendProviderEvent("evt_soft", payload("email.bounced", {
    bounce: { type: "Transient", subType: "MailboxFull", message: "redacted" },
  }));
  assert.equal(event?.bounceClass, "soft");
});

test("provider complaint is represented as a distinct event without storing its payload", () => {
  const event = parseResendProviderEvent("evt_complaint", payload("email.complained"));
  assert.equal(event?.eventType, "email.complained");
  assert.equal(event?.bounceClass, null);
  assert.equal("rawPayload" in (event ?? {}), false);
});

test("signed Resend ledger tags are parsed as canonical delivery UUIDs", () => {
  const ledgerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const event = parseResendProviderEvent("evt_tagged", payload("email.complained", {
    tags: { deedlight_ledger_id: ledgerId.toUpperCase() },
  }));
  assert.equal(event?.deliveryLedgerId, ledgerId);
  assert.equal(parseResendProviderEvent("evt_untagged", payload("email.delivered"))?.deliveryLedgerId, null);
});

test("malformed DeedLight ledger tags fail closed", () => {
  assert.throws(() => parseResendProviderEvent("evt_bad_tag", payload("email.complained", {
    tags: { deedlight_ledger_id: "not-a-uuid" },
  })));
  assert.throws(() => parseResendProviderEvent("evt_bad_tags", payload("email.complained", {
    tags: [],
  })));
});

test("delivered and delayed events never become bounce suppressions", () => {
  for (const type of ["email.delivered", "email.delivery_delayed"]) {
    const event = parseResendProviderEvent(`evt_${type}`, payload(type));
    assert.equal(event?.eventType, type);
    assert.equal(event?.bounceClass, null);
  }
});

test("unsupported provider events are acknowledged without mutation", () => {
  assert.equal(parseResendProviderEvent("evt_opened", payload("email.opened")), null);
});

test("malformed supported events fail closed", () => {
  assert.throws(() => parseResendProviderEvent("evt_bad", "{"));
  assert.throws(() => parseResendProviderEvent("evt_bad", payload("email.bounced")));
  assert.throws(() => parseResendProviderEvent("evt_bad", payload("email.bounced", {
    bounce: { type: "Unknown" },
  })));
  assert.throws(() => parseResendProviderEvent("evt_bad", payload("email.delivered", {
    to: ["one@example.test", "two@example.test"],
  })));
  assert.throws(() => parseResendProviderEvent("evt_bad", payload("email.delivered", {
    to: ["not-an-email"],
  })));
});

test("provider event payload timestamps and identifiers are validated", () => {
  const invalidTime = JSON.stringify({
    type: "email.delivered",
    created_at: "not-a-date",
    data: { email_id: "re_1", from: "Deedlight <hello@example.test>", to: ["member@example.test"] },
  });
  assert.throws(() => parseResendProviderEvent("evt_bad", invalidTime));
  assert.throws(() => parseResendProviderEvent("evt_bad", payload("email.delivered", {
    email_id: "",
  })));
});

test("provider event body size is bounded", () => {
  assert.throws(() => parseResendProviderEvent("evt_big", " ".repeat(64 * 1024 + 1)));
});

test("Resend webhook verifies original raw bytes without decode/re-encode normalization", async () => {
  const body = payload("email.delivered");
  const headers = await signedHeaders(body);
  const rawBytes = Uint8Array.from(Buffer.from(body, "utf8"));
  assert.equal(await verifyResendWebhookSignature({
    payload: rawBytes,
    webhookSecret: secret,
    ...headers,
    nowSeconds,
  }), true);
});

test("provider events from another sender are ignored and missing sender identity is rejected", () => {
  const unrelated = parseResendProviderEvent("evt_other_sender", payload("email.complained", {
    from: "Other Product <other@example.test>",
  }));
  assert.equal(unrelated, null);
  const missing = JSON.stringify({
    type: "email.complained",
    created_at: "2026-12-05T08:00:00.000Z",
    data: { email_id: "re_123", to: ["member@example.test"] },
  });
  assert.throws(() => parseResendProviderEvent("evt_missing_sender", missing));
});


function webhookRequest(body, headers = {}) {
  return new Request("https://deedlight.test/api/webhooks/resend", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      ...headers,
    },
    body,
  });
}

test("HTTP webhook route rejects missing signatures without persistence", async () => {
  let persisted = 0;
  const handler = createResendWebhookHandler({
    webhookSecret: secret,
    senderEmail: "hello@example.test",
    nowSeconds,
    async recordEvent() { persisted += 1; return { data: { status: "recorded" }, error: null }; },
  });
  const response = await handler(webhookRequest(payload("email.complained")));
  assert.equal(response.status, 401);
  assert.equal(persisted, 0);
});

test("HTTP webhook route rejects invalid and stale signatures without persistence", async () => {
  let persisted = 0;
  const handler = createResendWebhookHandler({
    webhookSecret: secret,
    senderEmail: "hello@example.test",
    nowSeconds,
    async recordEvent() { persisted += 1; return { data: { status: "recorded" }, error: null }; },
  });
  const body = payload("email.complained");
  const valid = await signedHeaders(body);
  const invalid = await handler(webhookRequest(body, {
    "svix-id": valid.id,
    "svix-timestamp": valid.timestamp,
    "svix-signature": "v1,invalid",
  }));
  assert.equal(invalid.status, 401);

  const stale = await signedHeaders(body, { timestamp: String(nowSeconds - 301) });
  const staleResponse = await handler(webhookRequest(body, {
    "svix-id": stale.id,
    "svix-timestamp": stale.timestamp,
    "svix-signature": stale.signature,
  }));
  assert.equal(staleResponse.status, 401);
  assert.equal(persisted, 0);
});

test("HTTP webhook route persists only a verified event", async () => {
  const body = payload("email.complained", {
    tags: { deedlight_ledger_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" },
  });
  const headers = await signedHeaders(body);
  const recorded = [];
  const handler = createResendWebhookHandler({
    webhookSecret: secret,
    senderEmail: "hello@example.test",
    nowSeconds,
    async recordEvent(event) {
      recorded.push(event);
      return { data: { status: "recorded", bound: false }, error: null };
    },
  });
  const response = await handler(webhookRequest(body, {
    "svix-id": headers.id,
    "svix-timestamp": headers.timestamp,
    "svix-signature": headers.signature,
  }));
  assert.equal(response.status, 200);
  assert.equal(recorded.length, 1);
  assert.equal(recorded[0].eventId, headers.id);
  assert.equal(recorded[0].deliveryLedgerId, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa");
});

test("HTTP webhook route fails closed when persistence is unavailable", async () => {
  const body = payload("email.complained");
  const headers = await signedHeaders(body);
  const handler = createResendWebhookHandler({
    webhookSecret: secret,
    senderEmail: "hello@example.test",
    nowSeconds,
    async recordEvent() { return { data: null, error: new Error("unavailable") }; },
  });
  const response = await handler(webhookRequest(body, {
    "svix-id": headers.id,
    "svix-timestamp": headers.timestamp,
    "svix-signature": headers.signature,
  }));
  assert.equal(response.status, 503);
});
