# DeedLight Delivery Provider Operations

**Status:** Engineering runbook only. No Production provider activation or operator action is authorized by this document.

## Kill-switch model

Delivery has two independent gates:

1. The server-side `DELIVERY_ENABLED` environment setting. `false` prevents a scheduler invocation from enqueueing or claiming work.
2. The private `public.delivery_runtime_control` singleton row. The worker reads it before scheduling and re-reads it before every provider send. The final SQL transport-authorization RPC also checks it atomically before recording a transport start.

Both gates must be enabled for a send. Any missing row, malformed RPC result, database error, or false value fails closed.

The control table has RLS enabled and no direct grants to `anon`, `authenticated`, or `service_role`. Only the narrow `delivery_is_enabled()` RPC is executable by `service_role`. A database owner must change the control row through a privileged SQL administration channel.

### Emergency disable

For an authorized Production incident commander only, use the Supabase SQL editor or another approved database-owner session:

```sql
update public.delivery_runtime_control
set enabled = false,
    updated_at = clock_timestamp()
where singleton_id = true;

select enabled, updated_at
from public.delivery_runtime_control
where singleton_id = true;
```

Confirm exactly one row was updated and the read-back is `false`. If the database is unavailable, the server-side environment switch remains the independent stop mechanism, but changing that setting may require a Worker configuration rollout.

The worker checks the durable flag before each job and again immediately before the external request. A request that has already passed the final check and entered the provider network cannot be recalled. The flag prevents subsequent sends; it is not a distributed transaction with the email provider.

A job paused before provider invocation is returned to `queued`, its claim token and lease are cleared, and its claim attempt is removed from the retry budget. A newly written transport-start marker is cleared if no earlier provider attempt existed. A marker from a previous possibly-ambiguous provider attempt is preserved to retain the idempotency safety horizon.

### Re-enable

Re-enabling is an explicit operational decision, not an automatic recovery action:

```sql
update public.delivery_runtime_control
set enabled = true,
    updated_at = clock_timestamp()
where singleton_id = true;

select enabled, updated_at
from public.delivery_runtime_control
where singleton_id = true;
```

Before re-enabling, confirm provider health, webhook delivery, suppression records, current consent, and queue state. The environment gate must independently be `true`. Do not re-enable merely because an outage appears resolved.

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

Hard bounces, complaints, and provider suppressions stop all DeedLight outbound email for the mapped member. Soft bounces are recorded but do not create a permanent suppression. Delivered and delayed events never clear a suppression. Suppression is member-level, not address-level; a member's new address remains suppressed until an explicitly reviewed remediation process exists. There is currently no automated suppression-clear RPC.

## Failure handling and evidence

- Provider timeout, network failure, and ambiguous response are retryable only within the existing bounded retry and provider-idempotency windows.
- SQL `retry_delivery_job` returning `false` means the fifth attempt was atomically made terminal as `retry_exhausted`; the worker counts this as `failed`, not as a processing error.
- Webhook persistence must complete before returning success. A 503 may cause a provider retry; durable event-ID deduplication prevents duplicate suppression effects.
- If the kill-switch read fails, do not send. If a claim-release RPC fails, the claim remains protected by its lease and may be reclaimed after expiry.
- Do not delete provider-event or suppression rows as a routine recovery action. Preserve their audit history.

## Rollback procedure

This migration adds the durable control table, read RPC, safe claim-release RPC, and an updated `begin_delivery_transport` result shape. It is forward-compatible with the new worker; an older worker will reject the additional result field only if it independently validates the exact JSON shape (current legacy worker ignores unknown fields). The legacy worker does not consult the durable global switch before each send.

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
