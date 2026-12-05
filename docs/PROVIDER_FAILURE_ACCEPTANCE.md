# Provider Failure and Delivery-Event Acceptance

## Outbound provider boundary

The Resend adapter sends one logical delivery with a stable key derived from delivery kind and ledger job ID. The worker separately bounds retries to five attempts and refuses another send at or beyond the 23-hour provider-idempotency safety horizon.

Mocked outbound acceptance is in `scripts/test-delivery-transport.mjs`. It covers retryable HTTP 408/429/5xx, permanent HTTP/authentication failures, definite and ambiguous 409 conflicts, network failures, timeouts, malformed/unreadable/oversized success responses, stable request keys and bodies, terminal failure behavior, and the provider retry horizon.

The PostgreSQL reliability and transport suites cover bounded five-attempt exhaustion, expired claims, stale-token rejection, terminal-state preservation, consent withdrawal, suspension, Auth-trigger lock order, transaction rollback, and final transport authorization. The scheduler retains `DELIVERY_ENABLED=false` as its first no-work gate and now also reads the durable private global kill switch before enqueueing and before every provider request. See `docs/DELIVERY_PROVIDER_OPERATIONS.md`.

## Provider event ingress added in this increment

- `POST /api/webhooks/resend` reads a bounded raw request body and verifies the Svix HMAC signature before parsing JSON. Runtime configuration requires server-only `RESEND_WEBHOOK_SECRET`, `SUPABASE_URL`, and `SUPABASE_SERVICE_ROLE_KEY`; none is committed or exposed as `NEXT_PUBLIC_*`.
- The signature check requires `svix-id`, `svix-timestamp`, and `svix-signature`, enforces a five-minute timestamp tolerance, and accepts only a valid v1 signature.
- Supported event types are `email.bounced`, `email.complained`, `email.delivered`, `email.delivery_delayed`, and `email.suppressed`. Unknown event types are acknowledged without mutation.
- Resend `Permanent` bounces map to hard bounce; `Transient` bounces map to soft bounce. Hard bounces, complaints, and provider suppression create a durable recipient-level stop. Soft bounce, delivered, and delayed events are recorded without permanent suppression.
- Provider event IDs are unique. Exact replays are idempotent; reuse with conflicting event content fails closed.
- Event records contain provider IDs, event type, mapped member ID, bounce class, and event timestamps—not recipient email or raw provider payload.
- Event and suppression tables have RLS enabled and no direct grants to browser/service roles. The narrow security-definer RPC is executable by service_role only.
- Event ingestion and final `begin_delivery_transport` authorization share a per-member transaction advisory lock. If suppression commits first, the claimed job is cancelled before transport. If final authorization commits first, an already-authorized external request may complete, but subsequent sends are suppressed.

## Executable tests

- `scripts/test-provider-webhook.mjs`: mocked signature verification, stale/invalid signatures, modified payloads, malformed payloads, hard/soft classification, complaint, delivered/delayed events, unknown event types, recipient cardinality, and body-size limits.
- `scripts/test-provider-event-suppression.sql`: disposable PostgreSQL coverage for hard bounce, soft bounce, complaint, provider suppression, replay deduplication, conflicting event IDs, rollback atomicity, least-privilege grants, and suppression cancelling a previously claimed delivery.
- `scripts/verify-provider-webhook.mjs`: static security-boundary assertions.
- `scripts/test-atomic-delivery-transport-concurrency.sh`: consent withdrawal, Auth email update, suspension, expiry, stale-token, and both provider-event/transport lock-order races.
- `scripts/test-delivery-global-kill-switch.sql`: disposable PostgreSQL coverage for kill-switch authorization, least-privilege access, pause/release behavior, retry-budget preservation, and idempotency-marker preservation.
- `scripts/test-delivery-transport.mjs`: mocked retry-exhaustion accounting and deterministic mid-batch disablement.

All provider interactions in CI are mocked. The webhook test does not contact Resend or send email.

## Remaining acceptance gaps

The code and disposable tests are an initial executable provider-event boundary, not Production acceptance. Still required:

1. Exact-head hosted CI must pass the two-session provider-event/transport lock-order tests and the new global kill-switch suite.
2. Operational suppression review and a controlled member-support/remediation process. No automated suppression-clear RPC is provided.
3. Review the account-level policy: suppression is currently keyed to the DeedLight member ID, so a hard bounce/complaint suppresses all DeedLight outbound email for that member, including after an email-address change. This is deliberately conservative and needs product/security owner confirmation.
4. Provider dashboard configuration, webhook secret provisioning, signature verification against a real provider-signed sample, and delivery of provider events remain unperformed.
5. Independent technical review and exact-head hosted CI must pass before this increment is accepted.

The database stores a member identifier rather than the recipient address or raw payload. Access remains private. A Production decision must still consider the retention and operational handling of these event records.

## Global kill switch and retry accounting

The new `delivery_runtime_control` singleton provides a durable database-side stop that is re-read before each send. Paused jobs return to the queue without consuming a retry attempt; a new, unused transport marker is cleared, while a prior possibly-ambiguous marker is retained. SQL retry result `false` is the documented terminal `retry_exhausted` transition and is counted as a failed delivery. Operational procedures and rollback are documented in `docs/DELIVERY_PROVIDER_OPERATIONS.md`.

## Release gate

Production provider activation remains **NO-GO**. HTTP 2xx from the send API is only provider acceptance, not proof of delivery or inbox placement. No real provider activation, email sending, credentials, hosted database mutation, deployment, merge, or Production operation is part of this work.
