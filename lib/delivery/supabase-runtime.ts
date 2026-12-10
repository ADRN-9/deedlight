import "server-only";

import { createClient, type SupabaseClient } from "@supabase/supabase-js";

import { resolveSupabaseProjectIdentity } from "../supabase/identity.ts";
import { getTrustedSupabaseProjectRef } from "../supabase/trusted-project.ts";

import type { EnabledDeliveryRuntimeConfig } from "./config.ts";
import type {
  ClaimedDeliveryJob,
  DeliveryGateway,
} from "./types.ts";

function fail(operation: string): never {
  throw new Error(`Delivery database operation failed: ${operation}`);
}

function parseClaimedJob(row: Record<string, unknown>): ClaimedDeliveryJob {
  const jobId = typeof row.job_id === "string" ? row.job_id : "";
  const userId = typeof row.user_id === "string" ? row.user_id : "";
  const kind = row.kind;
  const deliveryKey = typeof row.delivery_key === "string" ? row.delivery_key : "";
  const scheduledFor = typeof row.scheduled_for === "string" ? row.scheduled_for : "";
  const claimToken = typeof row.claim_token === "string" ? row.claim_token : "";

  if (
    !jobId ||
    !userId ||
    (kind !== "daily_reminder" && kind !== "weekly_newsletter") ||
    !deliveryKey ||
    !scheduledFor ||
    !claimToken
  ) {
    throw new Error("Delivery claim returned an invalid shape.");
  }

  return {
    jobId,
    userId,
    kind,
    deliveryKey,
    scheduledFor,
    claimToken,
  };
}

export class SupabaseDeliveryRuntime implements DeliveryGateway {
  private readonly client: SupabaseClient;

  constructor(client: SupabaseClient) {
    this.client = client;
  }

  async isDeliveryEnabled(): Promise<boolean> {
    const { data, error } = await this.client.rpc("delivery_is_enabled");
    if (error || typeof data !== "boolean") fail("read delivery kill switch");
    return data;
  }

  async enqueueDaily(now: Date, limit: number) {
    const { data, error } = await this.client.rpc("enqueue_due_daily_reminders", {
      p_now: now.toISOString(),
      p_limit: limit,
    });
    if (error || typeof data !== "number") fail("enqueue daily reminders");
    return data;
  }

  async enqueueWeekly(now: Date, limit: number) {
    const { data, error } = await this.client.rpc("enqueue_current_weekly_goodness_if_curated", {
      p_now: now.toISOString(),
      p_limit: limit,
    });
    if (error || typeof data !== "number") fail("enqueue weekly goodness");
    return data;
  }

  async claim(now: Date, limit: number): Promise<ClaimedDeliveryJob[]> {
    const { data, error } = await this.client.rpc("claim_delivery_jobs", {
      p_now: now.toISOString(),
      p_limit: limit,
    });
    if (error || !Array.isArray(data)) fail("claim jobs");
    return data.map((row) => parseClaimedJob(row as Record<string, unknown>));
  }

  async authorize(job: ClaimedDeliveryJob): Promise<boolean> {
    const { data, error } = await this.client.rpc("authorize_delivery_job", {
      p_job_id: job.jobId,
      p_claim_token: job.claimToken,
    });
    if (error || typeof data !== "boolean") fail("authorize job");
    return data;
  }

  async beginTransport(job: ClaimedDeliveryJob) {
    for (let attempt = 0; attempt < 2; attempt += 1) {
      const { data, error } = await this.client.rpc("begin_delivery_transport", {
        p_job_id: job.jobId,
        p_claim_token: job.claimToken,
      });
      if (error) {
        if (error.code === "40P01" && attempt === 0) continue;
        return { outcome: "failed" as const, errorCode: error.code === "40P01" ? "database_deadlock" : "transport_start_database_error" };
      }
      if (!data || typeof data !== "object" || Array.isArray(data)) {
        return { outcome: "failed" as const, errorCode: "transport_start_invalid_response" };
      }
      const result = data as Record<string, unknown>;
      if (result.outcome === "cancelled") return { outcome: "cancelled" as const };
      if (result.outcome === "paused") return { outcome: "paused" as const };
      if (result.outcome !== "started" || typeof result.transport_started_at !== "string" ||
          typeof result.recipient_email !== "string" || !result.recipient_email.trim() ||
          typeof result.transport_started_previously !== "boolean") {
        return { outcome: "failed" as const, errorCode: "transport_start_invalid_response" };
      }
      const startedAt = new Date(result.transport_started_at);
      if (Number.isNaN(startedAt.getTime())) {
        return { outcome: "failed" as const, errorCode: "transport_start_invalid_timestamp" };
      }
      return {
        outcome: "started" as const,
        startedAt,
        recipientEmail: result.recipient_email,
        transportStartedPreviously: result.transport_started_previously,
      };
    }
    return { outcome: "failed" as const, errorCode: "database_deadlock" };
  }

  async markSent(job: ClaimedDeliveryJob, providerResultId: string): Promise<void> {
    const { data, error } = await this.client.rpc("mark_delivery_sent", {
      p_job_id: job.jobId,
      p_claim_token: job.claimToken,
      p_provider_result_id: providerResultId,
    });
    if (error || data !== true) fail("mark sent");
  }

  async markFailed(job: ClaimedDeliveryJob, errorCode: string): Promise<void> {
    const { data, error } = await this.client.rpc("mark_delivery_failed", {
      p_job_id: job.jobId,
      p_claim_token: job.claimToken,
      p_error_code: errorCode,
    });
    if (error || data !== true) fail("mark failed");
  }

  async retry(job: ClaimedDeliveryJob, retryAt: Date, errorCode: string): Promise<boolean> {
    const { data, error } = await this.client.rpc("retry_delivery_job", {
      p_job_id: job.jobId,
      p_claim_token: job.claimToken,
      p_retry_at: retryAt.toISOString(),
      p_error_code: errorCode,
    });
    if (error || typeof data !== "boolean") fail("retry job");
    return data;
  }

  async releaseClaim(job: ClaimedDeliveryJob, clearTransportStartedAt: boolean): Promise<void> {
    const { data, error } = await this.client.rpc("release_delivery_claim", {
      p_job_id: job.jobId,
      p_claim_token: job.claimToken,
      p_clear_transport_started_at: clearTransportStartedAt,
    });
    if (error || data !== true) fail("release delivery claim");
  }

}

export function createSupabaseDeliveryRuntime(
  config: EnabledDeliveryRuntimeConfig,
  createServiceClient: typeof createClient = createClient,
) {
  const identity = resolveSupabaseProjectIdentity({
    environment: config.environment,
    expectedProjectRef: config.supabaseProjectRef,
    trustedProjectRef: getTrustedSupabaseProjectRef(config.environment),
    publicEnvironment: config.environment,
    publicExpectedProjectRef: config.supabaseProjectRef,
    url: config.supabaseUrl,
    serverUrl: config.supabaseUrl,
  });
  const client = createServiceClient(identity.url, config.supabaseServiceRoleKey, {
    auth: {
      autoRefreshToken: false,
      detectSessionInUrl: false,
      persistSession: false,
    },
    global: {
      headers: {
        "X-Client-Info": "deedlight-delivery-worker",
      },
    },
  });

  return new SupabaseDeliveryRuntime(client);
}
