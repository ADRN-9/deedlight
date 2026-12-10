# DeedLight Delivery Provider Operations

**Status:** Engineering runbook only. No Production provider activation or operator action is authorized by this document.

## Kill-switch model

Delivery has two independent gates:

1. The server-side `DELIVERY_ENABLED` environment setting. `false` prevents a scheduler invocation from enqueueing or claiming work.
2. The private `public.delivery_runtime_control` singleton row. The worker reads it before scheduling and re-reads it before every provider send. The final SQL transport-authorization RPC also checks it atomically before recording a transport start.

Both gates must be enabled for a send. Any missing row, malformed RPC result, database error, or false value fails closed.

The control and audit tables have RLS enabled and no direct grants to `anon`, `authenticated`, or `service_role`. The worker can only read `delivery_is_enabled()` as `service_role`. The durable row initializes disabled. An authenticated DeedLight administrator changes it only through `set_delivery_enabled(enabled, reason)`; the function verifies `public.is_admin()` and writes an immutable actor/state/reason audit event. A non-admin, anonymous caller, service role, missing reason, or failed database check cannot enable delivery.

### Emergency disable

For an authenticated DeedLight administrator, call the narrow RPC through the existing authenticated Supabase client:

```ts
const { data, error } = await supabase.rpc("set_delivery_enabled", {
  p_enabled: false,
  p_reason: "Emergency stop: describe the incident and decision",
});
if (error || data !== false) {
  throw new Error("Delivery disablement was not confirmed");
}
```

Read back the state through the worker's restricted `delivery_is_enabled()` path. An authenticated administrator can inspect the actor, state and reason through `get_delivery_switch_audit(limit)`; direct table access remains revoked. Do not update the control table directly. If the database is unavailable, the server-side environment switch remains the independent stop mechanism, but changing that setting may require a Worker configuration rollout.

The worker checks the durable flag before each job and again immediately before the external request. A request that has already passed the final check and entered the provider network cannot be recalled. The flag prevents subsequent sends; it is not a distributed transaction with the email provider.

A job paused before provider invocation is returned to `queued`, its claim token and lease are cleared, and its claim attempt is removed from the retry budget. A newly written transport-start marker is cleared if no earlier provider attempt existed. A marker from a previous possibly-ambiguous provider attempt is preserved to retain the idempotency safety horizon.

### Re-enable

Re-enabling is an explicit operational decision, not an automatic recovery action. An authenticated DeedLight administrator must call the same RPC with a documented reason:

```ts
const { data, error } = await supabase.rpc("set_delivery_enabled", {
  p_enabled: true,
  p_reason: "Re-enable after reviewed provider recovery evidence",
});
if (error || data !== true) {
  throw new Error("Delivery re-enablement was not confirmed");
}
```

Before re-enabling, confirm provider health, webhook delivery, suppression records, current consent, and queue state. The environment gate must independently be `true`. Do not re-enable merely because an outage appears resolved. Every switch transition is audited; do not delete the audit history.

## Resend webhook operations

Endpoint: `POST https://deedlight.com/api/webhooks/resend`

Configure the provider webhook for the supported events:

- `email.bounced`
- `email.complained`
- `email.delivered`
- `email.delivery_delayed`
- `email.suppressed`

The provider's signing secret must be stored only as server-side `RESEND_WEBHOOK_SECRET`. `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`, and `DELIVERY_FROM_EMAIL` are also server-only. The configured sender must match the signed event's `from` address. No secret belongs in a `NEXT_PUBLIC_*` variable, repository, browser bundle, or log.

Ingress reads a bounded raw request body and verifies Svix HMAC over the exact request bytes before parsing JSON or making a database call. Missing, invalid, or stale signatures receive HTTP 401. Oversized requests receive 413. Malformed signed events receive 400. Sender mismatches and unsupported event types are acknowledged without mutation. Database persistence errors return 503 so the provider can retry.

The provider event ID is unique and exact replays are idempotent. Reuse of an ID with different event content fails closed. Do not manually replay a modified payload under an existing event ID.

Hard bounces, complaints, and provider suppressions stop all DeedLight outbound email for the mapped member. Soft-bounce policy: three distinct soft-bounce events within a rolling seven-day window create a 24-hour cooldown; each additional qualifying event extends the cooldown by 24 hours. The cooldown expires automatically and is not a permanent suppression. Delivered and delayed events never clear a permanent suppression or an active cooldown.

Every outbound message carries a server-generated `deedlight_ledger_id` Resend tag. After Svix signature verification, the correlated persistence RPC validates that tag against the exact ledger row and any already-persisted provider message ID. A valid complaint or hard bounce can therefore bind and suppress the correct member even when the worker's sent-state write failed after lease expiry. Legacy events without the tag still bind only through an exact `delivery_ledger.provider_result_id` match. Unbound complaints, hard bounces and provider-suppression events return a retryable persistence failure instead of an HTTP acknowledgement. Conflicting tags and provider IDs fail closed. Recipient email is validated as event data but is never used to identify a member.

## Suppression review and remediation

1. Treat event, cooldown and suppression records as restricted operational data. Use an approved read-only support path; never expose provider IDs, ledger IDs or member IDs in browser responses or ordinary logs.
2. Correlate a suppression to the exact delivery ledger row using `delivery_ledger_id` and `provider_result_id`. Do not infer identity from current email or an unmatched event.
3. Verify the provider event in the provider dashboard, including event type, timestamp, sender and message ID. A webhook 2xx is not proof of inbox delivery.
4. Keep hard-bounce, complaint and provider-suppression blocks active while evidence is reviewed. A support request or email-address change alone is insufficient.
5. Remediation requires documented owner authorization, independent confirmation of corrected address/consent and provider state, and a future audited least-privilege operation. No suppression-clear RPC exists; do not manually edit or delete suppression/event rows.
6. Preserve original provider events. Corrections must be additive audit records.

## Failure handling and evidence

- Provider timeout, network failure, and ambiguous response are retryable only within the existing bounded retry and provider-idempotency windows.
- SQL `retry_delivery_job` returning `false` means the fifth attempt was atomically made terminal as `retry_exhausted`; the worker counts this as `failed`, not as a processing error.
- Webhook persistence must complete before returning success. A 503 may cause a provider retry; durable event-ID deduplication prevents duplicate suppression effects.
- If the kill-switch read fails, do not send. If a claim-release RPC fails, the claim remains protected by its lease and may be reclaimed after expiry.
- Do not delete provider-event or suppression rows as a routine recovery action. Preserve their audit history.

## Rollback procedure

The delivery control migrations add a disabled-by-default durable switch, a read RPC, an authenticated-admin enablement RPC with an audit trail, a safe claim-release RPC, and an updated `begin_delivery_transport` result shape. The lease-clock migration rechecks expiry after ledger row locks for authorization, retry, sent, failed, release and claim transitions. It is forward-compatible with the new worker; an older worker will reject the additional result field only if it independently validates the exact JSON shape (current legacy worker ignores unknown fields). The legacy worker does not consult the durable global switch before each send.

If rolling back application code:

1. Disable delivery with both gates before reverting the worker.
2. Keep the database migration, control row, event records, and suppression records. Do not drop or truncate them.
3. If the old worker lacks suppression-aware transport authorization, keep delivery disabled until a compatible worker is restored.
4. Disable the Resend webhook in the provider dashboard before removing the webhook route; otherwise provider retries will accumulate 404 responses.
5. Restore a compatible webhook/worker version, verify exact-head CI and disposable PostgreSQL behavior, then follow the normal owner-controlled re-enable procedure.

Do not roll back by restoring an older database snapshot or deleting suppression records. Migration rollback and Production database mutation are outside the scope of this engineering change.

## Known limits

- The final switch check and the external HTTP request cannot be made atomic across PostgreSQL and Resend. A send already started may complete after the switch is disabled.
- Real provider-signed samples, webhook dashboard configuration, Production suppression operations, Production Cron behavior, and Production kill-switch drills remain unverified.
- Owner review and an independent technical review remain release gates. Production remains **NO-GO**.
