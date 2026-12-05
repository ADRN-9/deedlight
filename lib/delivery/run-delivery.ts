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
  | "failed"
  | "paused";

export async function processClaimedDelivery(input: {
  job: ClaimedDeliveryJob;
  gateway: DeliveryGateway;
  transport: DeliveryTransport;
  clock?: () => Date;
  isEnabled?: () => Promise<boolean>;
}): Promise<DeliveryProcessingResult> {
  const {
    job,
    gateway,
    transport,
    clock = () => new Date(),
    isEnabled = async () => true,
  } = input;

  if (!(await isEnabled())) {
    await gateway.releaseClaim(job, false);
    return "paused";
  }

  if (!(await gateway.authorize(job))) {
    return "cancelled";
  }

  // The database atomically binds consent, suspension, lease and confirmed
  // recipient identity. No separately resolved email is trusted for delivery.
  const transportStart = await gateway.beginTransport(job);
  if (transportStart.outcome === "cancelled") return "cancelled";
  if (transportStart.outcome === "paused") return "paused";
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

  // Re-read the global switch after atomic authorization and immediately before
  // the external request. A request already started cannot be recalled.
  if (!(await isEnabled())) {
    await gateway.releaseClaim(job, !transportStart.transportStartedPreviously);
    return "paused";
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

  const requeued = await gateway.retry(job, retryAt, outcome.errorCode);
  return requeued ? "retried" : "failed";
}


export type DeliveryBatchSummary = {
  sent: number;
  retried: number;
  failed: number;
  cancelled: number;
  paused: number;
  processingErrors: number;
};

export async function processClaimedDeliveryBatch(input: {
  jobs: ClaimedDeliveryJob[];
  gateway: DeliveryGateway;
  transport: DeliveryTransport;
  isEnabled: () => Promise<boolean>;
  clock?: () => Date;
  onError?: (job: ClaimedDeliveryJob) => void;
}): Promise<DeliveryBatchSummary> {
  const summary: DeliveryBatchSummary = {
    sent: 0,
    retried: 0,
    failed: 0,
    cancelled: 0,
    paused: 0,
    processingErrors: 0,
  };

  for (const job of input.jobs) {
    try {
      const result = await processClaimedDelivery({
        job,
        gateway: input.gateway,
        transport: input.transport,
        isEnabled: input.isEnabled,
        clock: input.clock,
      });
      summary[result] += 1;
    } catch {
      summary.processingErrors += 1;
      input.onError?.(job);
    }
  }

  return summary;
}
