import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const read = (path) => readFileSync(new URL(`../${path}`, import.meta.url), "utf8");
const route = read("app/api/webhooks/resend/route.ts");
const parser = read("lib/delivery/resend-webhook.ts");
const migration = read("supabase/migrations/202612050024_resend_provider_event_suppression.sql");
const webhookTests = read("scripts/test-provider-webhook.mjs");
const databaseTests = read("scripts/test-provider-event-suppression.sql");
const workflow = read(".github/workflows/pr-validation.yml");
const concurrency = read("scripts/test-atomic-delivery-transport-concurrency.sh");

const expect = (condition, message) => assert.ok(condition, message);

const verifyIndex = route.indexOf("const verified = await verifyResendWebhookSignature");
const parseIndex = route.indexOf("event = parseResendProviderEvent");
const clientIndex = route.indexOf("const client = createClient");
const rpcIndex = route.indexOf('client.rpc("record_resend_provider_event"');
expect(verifyIndex >= 0 && parseIndex > verifyIndex && clientIndex > verifyIndex && rpcIndex > parseIndex, "raw provider payload must be verified before client creation and persistence");
expect(route.includes("request.body.getReader()"), "webhook request bodies must be streamed with a strict size bound");
expect(route.includes("payload: rawPayload"), "HMAC verification must use the original request bytes");
expect(!route.includes("request.json()"), "signature verification must use the exact raw request body");
expect(route.includes("RESEND_WEBHOOK_SECRET") && route.includes("DELIVERY_FROM_EMAIL"), "webhook signing secret and sender allowlist must be server-only/configured");
expect(route.includes('client.rpc("record_resend_provider_event"'), "verified events must use the narrow persistence RPC");
expect(parser.includes("svix-id") === false, "signature verifier must receive parsed Svix headers, not read ambient request state");
expect(parser.includes("MAX_CLOCK_SKEW_SECONDS = 5 * 60"), "webhook timestamps must have a bounded replay window");
expect(parser.includes("crypto.subtle.verify"), "webhook signatures must use WebCrypto HMAC verification");
expect(parser.includes("Permanent") && parser.includes("Transient"), "hard and soft Resend bounce classifications must be explicit");
expect(parser.includes("actualSenderAddress !== expectedSenderAddress"), "events from other Resend senders must be ignored");
expect(migration.includes("provider_event_id text not null unique"), "provider event IDs must be durably deduplicated");
expect(migration.includes("alter table public.delivery_provider_events enable row level security"), "provider event records must have RLS enabled");
expect(migration.includes("alter table public.delivery_recipient_suppressions enable row level security"), "suppression records must have RLS enabled");
expect(migration.includes("from public, anon, authenticated, service_role"), "provider event tables must not be directly accessible to browser/service roles");
expect(migration.includes("to service_role"), "verified event persistence must be service-role only");
expect((migration.match(/pg_advisory_xact_lock\(hashtextextended\(v_user_id::text, 0\)\)/g) ?? []).length === 2, "event ingestion and final send authorization must share one recipient lock");
expect(migration.includes("v_authorized := v_authorized and not v_recipient_suppressed"), "suppression must be checked at the final transport authorization boundary");
expect(databaseTests.includes("'hard'") && databaseTests.includes("'soft'"), "database tests must distinguish hard and soft bounces");
expect(databaseTests.includes("'email.complained'"), "database tests must cover provider complaints");
expect(databaseTests.includes("'duplicate'"), "database tests must cover provider event replay");
expect(databaseTests.includes("provider_recipient_suppressed"), "database tests must prove suppression blocks a claimed send");
expect(databaseTests.includes("Force provider-event rollback"), "database tests must prove event/suppression rollback");
expect(concurrency.includes("provider-event-first") && concurrency.includes("provider-transport-first"), "two-session tests must prove both provider-event/transport lock orders");
expect(webhookTests.includes("stale timestamps") && webhookTests.includes("hard bounce") && webhookTests.includes("soft bounce") && webhookTests.includes("complaint") && webhookTests.includes("original raw bytes") && webhookTests.includes("another sender"), "mocked webhook tests must cover raw signature bytes, replay and provider event classification");
expect(workflow.includes("node scripts/verify-provider-webhook.mjs"), "hosted CI must run provider webhook security assertions");
expect(workflow.includes("node --test scripts/test-provider-webhook.mjs"), "hosted CI must run mocked webhook tests");
expect(workflow.includes("test-gentle-delivery-transport.sql"), "hosted CI must run disposable PostgreSQL provider event tests");

console.log("Provider webhook security assertions: PASS");
