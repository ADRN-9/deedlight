# Provider Failure and Delivery-Event Acceptance

## Current executable boundary

The Resend adapter is an outbound request adapter only. It classifies synchronous HTTP/network outcomes and sends a stable idempotency key derived from the logical delivery job. The worker separately bounds retries to five attempts and refuses another send once the 23-hour provider-idempotency safety horizon is reached.

The current repository does **not** contain a Resend webhook endpoint, Svix signature verification, provider-event deduplication, bounce/complaint persistence, or a suppression check in the final authorization-and-transport-start database boundary. HTTP 2xx therefore means only that the provider accepted the API request; it is not evidence of delivery or inbox placement.

Do not enable Production delivery until the asynchronous provider-event path is implemented and independently verified.

## Current mocked-provider acceptance coverage

`scripts/test-delivery-transport.mjs` exercises the outbound adapter and worker with injected fetch/gateway implementations. It must cover:

- HTTP 408, 429 and 5xx as retryable provider responses.
- HTTP 400/404/422 and provider authentication rejection as permanent failures.
- Resend 409 `concurrent_idempotent_requests` as retryable; a definite idempotency payload conflict as permanent; malformed conflict responses as ambiguous/retryable.
- Network failure and request timeout without leaking provider/network details into error codes.
- HTTP success with malformed JSON, unreadable body, missing/empty/oversized provider IDs as ambiguous, never confirmed sent.
- Stable idempotency key and identical payload for repeated attempts of one logical job.
- A permanent provider failure never becoming a sent ledger transition.
- No retry when the next retry delay would reach or exceed the provider idempotency safety boundary.
- Existing PostgreSQL tests retain the five-attempt terminal retry limit, stale-token rejection and bounded retry scheduling.

These tests use mocked provider responses only. They do not call Resend or send email.

## Required asynchronous event acceptance before Production

Implement a separate, narrowly scoped provider-event ingress and database boundary. At minimum:

1. Verify the provider's webhook signature over the exact raw request body using the official signing scheme, enforce a bounded timestamp tolerance, and reject missing, malformed, stale, or invalid signatures before parsing or mutation.
2. Accept only explicitly supported event types. Unknown event types must be acknowledged or rejected according to a documented safe policy and must never mutate consent or delivery state.
3. Validate event identifiers, recipient addresses, message identifiers and event timestamps. Bound payload size and all persisted strings.
4. Persist provider event IDs under a unique constraint so replayed webhook deliveries are idempotent.
5. Record bounce and complaint signals in a private suppression model keyed to the correct recipient identity. Do not expose addresses or event payloads to browser roles or ordinary logs.
6. Recheck suppression inside the same authoritative database transaction/lock boundary that authorizes transport. A queued job or a previously acquired claim must not bypass a newly received bounce/complaint.
7. Define separate policies for hard bounce, soft bounce, complaint, delayed, delivered and transient provider events. Never infer delivery from API acceptance. Avoid treating a delayed/temporary event as a permanent suppression without an explicit policy.
8. Prove concurrent event ingestion versus transport-start ordering, replay idempotency, duplicate/out-of-order events, cross-recipient isolation, authorization denial for browser roles, and fail-closed behavior on persistence/signature errors.
9. Add negative tests proving forged, stale, malformed and unsupported events cannot mutate suppression state or authorize an outbound send.
10. Add a documented operational process for reviewing suppression state and provider-event delivery failures without exposing member data.

## Release gate

Bounce/complaint handling is **NOT IMPLEMENTED** and **NOT ACCEPTED** by the current mocked-provider suite. Production provider activation remains NO-GO until the signed ingress, durable event deduplication, suppression transaction, concurrency tests, and hosted CI evidence exist. No real provider activation or email sending is part of this work.
