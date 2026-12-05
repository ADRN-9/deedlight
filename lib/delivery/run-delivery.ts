import type {
  ClaimedDeliveryJob,
  DeliveryGateway,
  DeliveryTransport,
} from "./types.ts";

const RETRY_DELAY_MS = 5 * 60 * 1000;
const PROVIDER_IDEMPOTENCY_SAFETY_MS = 23 * 60 * 60 * 1000;

export type DeliveryProcessingResult =
  | "cancelled"
  | "sent"
  | "retried"
  | "failed";

export async function processClaimedDelivery(input: {
  job: ClaimedDeliveryJob;
  gateway: DeliveryGateway;
  transport: DeliveryTransport;
  clock?: () => Date;
}): Promise<DeliveryProcessingResult> {
  const {
    job,
    gateway,
    transport,
    clock = () => new Date(),
  } = input;

  if (!(await gateway.authorize(job))) {
    return "cancelled";
  }

  // The database atomically binds consent, suspension, lease and confirmed
  // recipient identity. No separately resolved email is trusted for delivery.
  const transportStart = await gateway.beginTransport(job);
  if (transportStart.outcome === "cancelled") return "cancelled";
  if (transportStart.outcome === "failed") return "failed";

  const recipient = { email: transportStart.recipientEmail };
  const firstTransportAt = transportStart.startedAt;
  const decisionNow = clock();
  const elapsed = Math.max(
    0,
    decisionNow.getTime() - firstTransportAt.getTime(),
  );

  if (elapsed >= PROVIDER_IDEMPOTENCY_SAFETY_MS) {
    await gateway.markFailed(job, "provider_idempotency_window_expired");
    return "failed";
  }

  const outcome = await transport.send(job, recipient);

  if (outcome.status === "sent") {
    await gateway.markSent(job, outcome.providerResultId);
    return "sent";
  }

  if (outcome.status === "permanent_failure") {
    await gateway.markFailed(job, outcome.errorCode);
    return "failed";
  }

  const retryAt = new Date(decisionNow.getTime() + RETRY_DELAY_MS);
  if (
    retryAt.getTime() >=
    firstTransportAt.getTime() + PROVIDER_IDEMPOTENCY_SAFETY_MS
  ) {
    await gateway.markFailed(job, "provider_idempotency_window_expired");
    return "failed";
  }

  await gateway.retry(job, retryAt, outcome.errorCode);
  return "retried";
}
