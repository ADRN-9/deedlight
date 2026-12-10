import { parseDeliveryRuntimeConfig } from "./config.ts";
import { createResendTransport } from "./resend-transport.ts";
import { processClaimedDeliveryBatch } from "./run-delivery.ts";
import { createSupabaseDeliveryRuntime } from "./supabase-runtime.ts";

export const DAILY_DELIVERY_CRON = "*/5 * * * *";
export const WEEKLY_DELIVERY_CRON = "0 16 * * 1";

export type DeliverySchedulerSummary = {
  enabled: boolean;
  cron: string;
  enqueued: number;
  claimed: number;
  sent: number;
  retried: number;
  failed: number;
  cancelled: number;
  paused: number;
  processingErrors: number;
  ignored: boolean;
};

type SchedulerRuntime = ReturnType<typeof createSupabaseDeliveryRuntime>;
type SchedulerTransport = ReturnType<typeof createResendTransport>;

export type DeliverySchedulerDependencies = {
  createRuntime?: (config: Extract<ReturnType<typeof parseDeliveryRuntimeConfig>, { enabled: true }>) => SchedulerRuntime;
  createTransport?: (config: { apiKey: string; fromEmail: string; siteOrigin: string }) => SchedulerTransport;
};

export async function runScheduledDelivery(
  env: Record<string, string | undefined>,
  input: { cron: string; scheduledTime: number },
  dependencies: DeliverySchedulerDependencies = {},
): Promise<DeliverySchedulerSummary> {
  const summary: DeliverySchedulerSummary = {
    enabled: false,
    cron: input.cron,
    enqueued: 0,
    claimed: 0,
    sent: 0,
    retried: 0,
    failed: 0,
    cancelled: 0,
    paused: 0,
    processingErrors: 0,
    ignored: false,
  };

  const config = parseDeliveryRuntimeConfig(env);
  if (!config.enabled) {
    return summary;
  }
  summary.enabled = true;

  if (input.cron !== DAILY_DELIVERY_CRON && input.cron !== WEEKLY_DELIVERY_CRON) {
    summary.ignored = true;
    return summary;
  }

  const scheduledAt = new Date(input.scheduledTime);
  if (Number.isNaN(scheduledAt.getTime())) {
    throw new Error("Scheduled delivery timestamp is invalid.");
  }

  const runtime = (dependencies.createRuntime ?? createSupabaseDeliveryRuntime)(config);
  const transport = (dependencies.createTransport ?? createResendTransport)({
    apiKey: config.resendApiKey,
    fromEmail: config.fromEmail,
    siteOrigin: config.siteOrigin,
  });

  if (!(await runtime.isDeliveryEnabled())) {
    summary.enabled = false;
    return summary;
  }

  if (input.cron === DAILY_DELIVERY_CRON) {
    summary.enqueued = await runtime.enqueueDaily(
      scheduledAt,
      Math.min(config.batchSize * 20, 2000),
    );
  } else {
    summary.enqueued = await runtime.enqueueWeekly(scheduledAt, 5000);
  }

  const jobs = await runtime.claim(scheduledAt, config.batchSize);
  summary.claimed = jobs.length;

  const batch = await processClaimedDeliveryBatch({
    jobs,
    gateway: runtime,
    transport,
    isEnabled: async () => {
      try {
        return parseDeliveryRuntimeConfig(env).enabled && await runtime.isDeliveryEnabled();
      } catch {
        return false;
      }
    },
    onError: (job) => {
      // Do not leak recipient or provider details.
      console.error("Delivery job processing failed", {
        jobId: job.jobId,
        kind: job.kind,
      });
    },
  });
  Object.assign(summary, batch);

  console.log("Delivery scheduler summary", summary);
  return summary;
}
