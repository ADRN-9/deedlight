# Provider Failure and Delivery-Event Acceptance

## Outbound provider boundary

The Resend adapter sends one logical delivery with a stable key derived from delivery kind and ledger job ID. The worker separately bounds retries to five attempts and refuses another send at or beyond the 23-hour provider-idempotency safety horizon.

Mocked outbound acceptance is in `scripts/test-delivery-transport.mjs`. It covers retryable HTTP 408/429/5xx, permanent HTTP/authentication failures, definite and ambiguous 409 conflicts, network failures, timeouts, malformed/unreadable/oversized success responses, stable request keys and bodies, terminal failure behavior, and the provider retry horizon.

The PostgreSQL reliability and transport suites cover bounded five-attempt exhaustion, expired claims, stale-token rejection, terminal-state preservation, consent withdrawal, suspension, Auth-trigger lock order, transaction rollback, and final transport authorization. The scheduler retains `DELIVERY_ENABLED=false` as its first no-work gate and now also reads the durable private global kill switch before enqueueing and before every provider request. See `docs/DELIVERY_PROVIDER_OPERATIONS.md`.

## Provider event ingress added in this increment

- `POST /api/webhooks/resend` reads a bounded raw request body and verifies the Svix HMAC signature before parsing JSON. Runtime configuration requires server-only `RESEND_WEBHOOK_SECRET`, `SUPABASE_URL`, and `SUPABASE_SERVICE_ROLE_KEY`; none is committed or exposed as `NEXT_PUBLIC_*`.
- The signature check requires `svix-id`, `svix-timestamp`, and `svix-signature`, enforces a five-minute timestamp tolerance, and accepts only a valid v1 signature.
- Supported event types are `email.bounced`, `email.complained`, `email.delivered`, `email.delivery_delayed`, and `email.suppressed`. Unknown event types are acknowledged without mutation.
- Resend `Permanent` bounces map to hard bounce; `Transient` bounces map to soft bounce. Hard bounces, complaints, and provider suppression create a durable recipient-level stop.
- Soft-bounce policy: the third distinct soft-bounce event for one member within a rolling seven-day window creates a 24-hour delivery cooldown. Additional soft bounces during the cooldown extend it by 24 hours from the latest event. The cooldown expires automatically; it does not create a permanent suppression. Delivered/delayed events never clear permanent suppression or the cooldown.
- Provider event IDs are unique. Exact replays are idempotent; reuse with conflicting event content fails closed.
- Each outbound message includes the server-generated `deedlight_ledger_id` Resend tag. After signature verification, the correlated event RPC validates the tag against the exact ledger row and any persisted provider message ID. This binds early complaints and hard bounces even when `mark_delivery_sent` fails after claim expiry. Legacy untagged events bind only through an exact `delivery_ledger.provider_result_id` match. Unbound complaints, hard bounces and provider-suppression events return a retryable persistence failure instead of an HTTP acknowledgement. Recipient email is never used to select a DeedLight member; conflicting tags and message IDs fail closed.
- Once bound, the event uses the ledger's stable `user_id`, so delayed events still reach the same member after an email-address change. Unmatched provider message IDs remain unbound and have no suppression effect.
- Event records contain provider IDs, event type, ledger/member identifiers, bounce class, and event timestamps—not recipient email or raw provider payload.
- Event and suppression tables have RLS enabled and no direct grants to browser/service roles. The narrow security-definer RPC is executable by service_role only.
- Event ingestion and final `begin_delivery_transport` authorization share a per-member transaction advisory lock. If suppression commits first, the claimed job is cancelled before transport. Final authorization holds a shared lock on the durable switch row while it revalidates consent and suppression. The admin disable operation takes an exclusive lock on that row. If disable commits first, dispatch is paused; if final authorization wins first, that dispatch is logically ordered before the disable. The external request cannot be recalled once that dispatch has been authorized.

## Executable tests

- `scripts/test-provider-webhook.mjs`: mocked signature verification, stale/invalid signatures, modified payloads, malformed payloads, hard/soft classification, complaint, delivered/delayed events, unknown event types, recipient cardinality, and body-size limits.
- `scripts/test-provider-event-suppression.sql`: disposable PostgreSQL coverage for early event persistence followed by ledger binding, stable member identity after email change, unmatched provider IDs, hard/soft bounce, the three-in-seven-day cooldown, complaint, provider suppression, replay deduplication, rollback atomicity, least-privilege grants, and suppression cancelling a previously claimed delivery.
- `scripts/test-provider-webhook.mjs` also invokes the actual HTTP handler with missing, invalid, and stale signatures, verifies that no database callback runs for rejected requests, and checks persistence failure returns 503.
- `scripts/verify-provider-webhook.mjs`: static security-boundary assertions.
- `scripts/test-atomic-delivery-transport-concurrency.sh`: existing consent withdrawal, Auth email update, suspension, lock-order, expiry and stale-token race coverage.

All provider interactions in CI are mocked. The webhook test does not contact Resend or send email.

## Remaining acceptance gaps

The code and disposable tests are an initial executable provider-event boundary, not Production acceptance. Still required:

1. The new two-session disposable PostgreSQL race test must pass both provider-event/transport lock orders on hosted CI.
2. Explicit out-of-order event tests, including a delayed/delivered event arriving after a hard bounce or complaint; later non-suppression events must never clear suppression.
3. Operational suppression review and a controlled member-support/remediation process. No automated suppression-clear RPC is provided.
4. Review the account-level policy: suppression is currently keyed to the DeedLight member ID, so a hard bounce/complaint suppresses all DeedLight outbound email for that member, including after an email-address change. This is deliberately conservative and needs product/security owner confirmation.
5. Provider dashboard configuration, webhook secret provisioning, signature verification against a real provider-signed sample, and delivery of provider events remain unperformed.
6. Independent technical review and exact-head hosted CI must pass before this increment is accepted.

The database stores a member identifier rather than the recipient address or raw payload. Access remains private. A Production decision must still consider the retention and operational handling of these event records.

## Suppression review and remediation procedure

1. Treat provider event and suppression records as restricted operational data. Use an approved, read-only service-role support path; never expose event rows, provider message IDs, or member identifiers in browser responses or ordinary logs.
2. Correlate a suppression to the exact `delivery_ledger` row through `delivery_ledger_id` and `provider_result_id`. Do not infer member identity from the current email address or from an unmatched provider event.
3. Verify the provider's event in its dashboard and confirm the event type, timestamp, sender, and provider message ID. A 2xx webhook response alone is not proof of inbox delivery.
4. For hard bounces, complaints, or provider suppressions, keep the member blocked while the evidence is reviewed. A support request or address change alone is not sufficient to clear the block.
5. A future remediation must require documented owner authorization, independent confirmation of corrected address/consent and provider state, and an audited, least-privilege database operation with before/after evidence. No such suppression-clear operation is implemented; do not manually delete or edit suppression/event rows.
6. Preserve original provider events. Corrections must be additive audit records, not deletion or mutation of the evidence that caused the stop.

## Global kill switch and retry accounting

The durable `delivery_runtime_control` singleton initializes disabled. Only an authenticated DeedLight admin can enable or disable it through the narrow `set_delivery_enabled` RPC, which records the actor, state and reason in a private audit table. The server-side `DELIVERY_ENABLED` environment setting remains an independent fail-closed gate. Paused jobs return to the queue without consuming retry budget; prior ambiguous transport markers are preserved. Retry exhaustion is terminal and accounted as a failed delivery.

The lease-clock migration acquires each ledger row lock before sampling `clock_timestamp()` for authorization, retry, sent, failed and claim-release transitions. The two-session suite holds the ledger row lock across lease expiry for every transition and proves stale tokens fail after the lock is released.

## Release gate

Production provider activation remains **NO-GO**. HTTP 2xx from the send API is only provider acceptance, not proof of delivery or inbox placement. No real provider activation, email sending, credentials, hosted database mutation, deployment, merge, or Production operation is part of this work.
