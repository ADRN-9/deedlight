import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

import {
  constructAfterIdentityValidation,
  resolvePublicSupabaseProjectIdentity,
  resolveSupabaseMigrationTarget,
  resolveSupabaseProjectIdentity,
} from "../lib/supabase/identity.ts";
import {
  getSupabaseConfig,
  getSupabaseServerIdentity,
} from "../lib/supabase/config.ts";
import { getSupabaseBrowserConfig } from "../lib/supabase/browser-config.ts";
import { createBrowserClientWithFactory } from "../lib/supabase/client.ts";
import { isExplicitlyPublicRoute, updateSession } from "../lib/supabase/middleware.ts";
import { NextRequest } from "next/server";
import { getTrustedSupabaseProjectRef } from "../lib/supabase/trusted-project.ts";
import { parseDeliveryRuntimeConfig } from "../lib/delivery/config.ts";
import { createSupabaseDeliveryRuntime } from "../lib/delivery/supabase-runtime.ts";
import { runScheduledDelivery } from "../lib/delivery/scheduler.ts";
import { createResendWebhookEventRecorder } from "../lib/delivery/resend-webhook-runtime.ts";
import { runSupabaseMigrations } from "./supabase-migrate.mjs";

const TEST_REF = "aaaaaaaaaaaaaaaaaaaa";
const OTHER_REF = "bbbbbbbbbbbbbbbbbbbb";
const TEST_URL = `https://${TEST_REF}.supabase.co`;
const OTHER_URL = `https://${OTHER_REF}.supabase.co`;

function validEnv(overrides = {}) {
  return {
    DEEDLIGHT_ENVIRONMENT: "test",
    NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT: "test",
    SUPABASE_EXPECTED_PROJECT_REF: TEST_REF,
    NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF: TEST_REF,
    SUPABASE_URL: TEST_URL,
    NEXT_PUBLIC_SUPABASE_URL: TEST_URL,
    NEXT_PUBLIC_SUPABASE_ANON_KEY: "ci-non-secret-anon-key",
    SUPABASE_SERVICE_ROLE_KEY: "ci-non-secret-service-role-key",
    DELIVERY_ENABLED: "true",
    DELIVERY_PROVIDER: "resend",
    RESEND_API_KEY: "re_test_non_secret",
    DELIVERY_FROM_EMAIL: "Deedlight <hello@example.test>",
    NEXT_PUBLIC_SITE_URL: "https://deedlight.example.test",
    DELIVERY_BATCH_SIZE: "1",
    RESEND_WEBHOOK_SECRET: "test-webhook-secret",
    SUPABASE_PROJECT_REF: TEST_REF,
    SUPABASE_ACCESS_TOKEN: "test-access-token",
    SUPABASE_DB_PASSWORD: "test-db-password",
    ...overrides,
  };
}

function identityInput(overrides = {}) {
  const env = validEnv(overrides);
  return {
    environment: env.DEEDLIGHT_ENVIRONMENT,
    expectedProjectRef: env.SUPABASE_EXPECTED_PROJECT_REF,
    trustedProjectRef: Object.hasOwn(overrides, "trustedProjectRef")
      ? overrides.trustedProjectRef
      : TEST_REF,
    publicEnvironment: env.NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT,
    publicExpectedProjectRef: env.NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF,
    url: env.NEXT_PUBLIC_SUPABASE_URL,
    serverUrl: env.SUPABASE_URL,
  };
}

test("valid server and browser configuration resolves one canonical project identity", () => {
  const env = validEnv();
  const server = getSupabaseServerIdentity(env);
  const serverConfig = getSupabaseConfig(env);
  const browserConfig = getSupabaseBrowserConfig({
    environment: env.NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT,
    expectedProjectRef: env.NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF,
    url: env.NEXT_PUBLIC_SUPABASE_URL,
    anonKey: env.NEXT_PUBLIC_SUPABASE_ANON_KEY,
  });

  assert.equal(server.projectRef, TEST_REF);
  assert.equal(server.url, TEST_URL);
  assert.equal(serverConfig.isConfigured, true);
  assert.equal(browserConfig.isConfigured, true);
  assert.equal(browserConfig.projectRef, server.projectRef);
  assert.equal(browserConfig.url, server.url);
});

test("missing trusted project anchor fails closed", () => {
  assert.throws(
    () => resolveSupabaseProjectIdentity(identityInput({ trustedProjectRef: undefined })),
    (error) => error.code === "missing_or_malformed_value",
  );
});

test("an environment without an approved trusted anchor fails closed", () => {
  assert.throws(
    () => getTrustedSupabaseProjectRef("preview"),
    (error) => error.code === "missing_trusted_project_anchor",
  );
});

test("mismatched trusted project anchor fails closed", () => {
  assert.throws(
    () => resolveSupabaseProjectIdentity(identityInput({ trustedProjectRef: OTHER_REF })),
    (error) => error.code === "trusted_project_mismatch",
  );
});

test("missing expected project identity fails closed", () => {
  assert.throws(
    () => resolveSupabaseProjectIdentity(identityInput({ SUPABASE_EXPECTED_PROJECT_REF: undefined })),
    (error) => error.code === "missing_or_malformed_value",
  );
});

test("malformed project references and unsupported environment classifications fail closed", () => {
  for (const projectRef of ["example", "YOUR_PROJECT_REF", TEST_REF.toUpperCase(), `${TEST_REF}x`]) {
    assert.throws(() => resolveSupabaseProjectIdentity(identityInput({
      SUPABASE_EXPECTED_PROJECT_REF: projectRef,
      NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF: projectRef,
      SUPABASE_URL: `https://${projectRef}.supabase.co`,
      NEXT_PUBLIC_SUPABASE_URL: `https://${projectRef}.supabase.co`,
      trustedProjectRef: projectRef,
    })));
  }

  assert.throws(() => resolvePublicSupabaseProjectIdentity({
    environment: "production-like",
    expectedProjectRef: TEST_REF,
    url: TEST_URL,
  }));
});

test("canonical URL validation rejects HTTP, wrong hosts, suffix attacks and credentials", () => {
  const invalidUrls = [
    `http://${TEST_REF}.supabase.co`,
    OTHER_URL,
    `https://${TEST_REF}.supabase.co.attacker.example`,
    `https://user:password@${TEST_REF}.supabase.co`,
  ];

  for (const url of invalidUrls) {
    assert.throws(() => resolveSupabaseProjectIdentity(identityInput({
      SUPABASE_URL: url,
      NEXT_PUBLIC_SUPABASE_URL: url,
    })));
  }
});

test("canonical URL validation rejects unexpected ports, paths, queries and fragments", () => {
  const invalidUrls = [
    `https://${TEST_REF}.supabase.co:8443`,
    `https://${TEST_REF}.supabase.co:443`,
    `https://${TEST_REF}.supabase.co/rest/v1`,
    `https://${TEST_REF}.supabase.co?apikey=example`,
    `https://${TEST_REF}.supabase.co#fragment`,
    `https://https://${TEST_REF}.supabase.co`,
    ` https://${TEST_REF}.supabase.co`,
    `https://${TEST_REF}.supabase.co/`,
  ];

  for (const url of invalidUrls) {
    assert.throws(() => resolveSupabaseProjectIdentity(identityInput({
      SUPABASE_URL: url,
      NEXT_PUBLIC_SUPABASE_URL: url,
    })));
  }
});

test("browser/server environment, expected-reference and URL disagreements fail closed", () => {
  assert.throws(() => resolveSupabaseProjectIdentity(identityInput({
    NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT: "development",
  })));
  assert.throws(() => resolveSupabaseProjectIdentity(identityInput({
    NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF: OTHER_REF,
  })));
  assert.throws(() => resolveSupabaseProjectIdentity(identityInput({
    SUPABASE_URL: OTHER_URL,
  })));
});

test("browser client factory performs no construction for an invalid identity", () => {
  let constructions = 0;
  const invalidBrowserEnv = {
    environment: "test",
    expectedProjectRef: TEST_REF,
    url: `${TEST_URL}.attacker.example`,
    anonKey: "ci-non-secret-anon-key",
  };

  assert.throws(() => createBrowserClientWithFactory(
    invalidBrowserEnv,
    (() => {
      constructions += 1;
      return {};
    }),
  ));
  assert.equal(constructions, 0);
});

test("server client construction helper does not run after identity resolution fails", () => {
  let constructions = 0;
  assert.throws(() => constructAfterIdentityValidation(
    () => getSupabaseConfig(validEnv({ SUPABASE_EXPECTED_PROJECT_REF: OTHER_REF })),
    () => {
      constructions += 1;
    },
  ));
  assert.equal(constructions, 0);
});

test("valid delivery configuration preserves the anchored service-client target", () => {
  const config = parseDeliveryRuntimeConfig(validEnv());
  assert.equal(config.enabled, true);
  assert.equal(config.supabaseProjectRef, TEST_REF);
  assert.equal(config.supabaseUrl, TEST_URL);

  let constructedWith;
  createSupabaseDeliveryRuntime(config, (url, key) => {
    constructedWith = { url, key };
    return {};
  });
  assert.deepEqual(constructedWith, {
    url: TEST_URL,
    key: "ci-non-secret-service-role-key",
  });
});

test("delivery configuration rejects a mismatched privileged Supabase URL", () => {
  assert.throws(() => parseDeliveryRuntimeConfig(validEnv({
    SUPABASE_URL: OTHER_URL,
  })));
});

test("delivery service-role client is not constructed for a forged project identity", () => {
  const config = parseDeliveryRuntimeConfig(validEnv());
  assert.equal(config.enabled, true);
  let constructions = 0;

  assert.throws(() => createSupabaseDeliveryRuntime(
    { ...config, supabaseProjectRef: OTHER_REF, supabaseUrl: OTHER_URL },
    (() => {
      constructions += 1;
      return {};
    }),
  ));
  assert.equal(constructions, 0);
});

test("invalid delivery identity causes no runtime, transport or provider request", async () => {
  let runtimeConstructions = 0;
  let transportConstructions = 0;
  let providerRequests = 0;
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => {
    providerRequests += 1;
    return new Response("unexpected", { status: 500 });
  };

  try {
    await assert.rejects(runScheduledDelivery(
      validEnv({ SUPABASE_URL: OTHER_URL }),
      { cron: "*/5 * * * *", scheduledTime: Date.UTC(2026, 11, 9) },
      {
        createRuntime: (() => {
          runtimeConstructions += 1;
          return {};
        }),
        createTransport: (() => {
          transportConstructions += 1;
          return {};
        }),
      },
    ));
  } finally {
    globalThis.fetch = originalFetch;
  }

  assert.equal(runtimeConstructions, 0);
  assert.equal(transportConstructions, 0);
  assert.equal(providerRequests, 0);
});

test("webhook identity mismatch causes no service client construction or privileged RPC", () => {
  let constructions = 0;
  let rpcCalls = 0;

  assert.throws(() => createResendWebhookEventRecorder(
    validEnv({ SUPABASE_URL: OTHER_URL }),
    (() => {
      constructions += 1;
      return {
        rpc: async () => {
          rpcCalls += 1;
          return { data: null, error: null };
        },
      };
    }),
  ));

  assert.equal(constructions, 0);
  assert.equal(rpcCalls, 0);
});

test("inbound webhook suppression remains available while outbound delivery is disabled", async () => {
  let constructions = 0;
  let rpcCalls = 0;
  const recorder = createResendWebhookEventRecorder(
    validEnv({ DELIVERY_ENABLED: "false" }),
    (() => {
      constructions += 1;
      return {
        rpc: async (name, args) => {
          rpcCalls += 1;
          assert.equal(name, "record_resend_provider_event_correlated");
          assert.equal(args.p_event_type, "email.complained");
          return { data: { status: "recorded", bound: true }, error: null };
        },
      };
    }),
  );

  assert.equal(constructions, 0);
  const result = await recorder({
    eventId: "evt_test_complaint",
    eventType: "email.complained",
    providerEmailId: "re_test_message",
    recipientEmail: "member@example.test",
    bounceClass: null,
    occurredAt: "2026-12-09T00:00:00.000Z",
    deliveryLedgerId: "11111111-1111-4111-8111-111111111111",
  });

  assert.equal(result.error, null);
  assert.equal(constructions, 1);
  assert.equal(rpcCalls, 1);
});

test("invalid migration identity invokes neither link nor db push", () => {
  let invocations = 0;
  assert.throws(() => runSupabaseMigrations(
    validEnv({ SUPABASE_PROJECT_REF: OTHER_REF }),
    () => {
      invocations += 1;
    },
  ));
  assert.equal(invocations, 0);
});

test("valid migration identity invokes link and push only through the injected runner", () => {
  const calls = [];
  runSupabaseMigrations(validEnv(), (command, args) => {
    calls.push({ command, args });
  });

  assert.deepEqual(calls, [
    { command: "supabase", args: ["link", "--project-ref", TEST_REF] },
    { command: "supabase", args: ["db", "push"] },
  ]);
});

test("migration credentials are checked before either CLI invocation", () => {
  let invocations = 0;
  assert.throws(() => runSupabaseMigrations(
    validEnv({ SUPABASE_ACCESS_TOKEN: "" }),
    () => {
      invocations += 1;
    },
  ));
  assert.equal(invocations, 0);
});

test("middleware returns 503 for protected routes but preserves explicit public pass-through", async () => {
  const keys = [
    "DEEDLIGHT_ENVIRONMENT",
    "NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT",
    "SUPABASE_EXPECTED_PROJECT_REF",
    "NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF",
    "SUPABASE_URL",
    "NEXT_PUBLIC_SUPABASE_URL",
    "NEXT_PUBLIC_SUPABASE_ANON_KEY",
  ];
  const previous = new Map(keys.map((key) => [key, process.env[key]]));
  Object.assign(process.env, {
    DEEDLIGHT_ENVIRONMENT: "test",
    NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT: "test",
    SUPABASE_EXPECTED_PROJECT_REF: OTHER_REF,
    NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF: OTHER_REF,
    SUPABASE_URL: OTHER_URL,
    NEXT_PUBLIC_SUPABASE_URL: OTHER_URL,
    NEXT_PUBLIC_SUPABASE_ANON_KEY: "ci-non-secret-anon-key",
  });

  try {
    const protectedResponse = await updateSession(new NextRequest("https://deedlight.example.test/today"));
    assert.equal(protectedResponse.status, 503);

    const publicResponse = await updateSession(new NextRequest("https://deedlight.example.test/about"));
    assert.equal(publicResponse.headers.get("x-middleware-next"), "1");
  } finally {
    for (const [key, value] of previous) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test("middleware allows only explicitly enumerated public routes without identity", () => {
  for (const path of [
    "/",
    "/about",
    "/login",
    "/signup",
    "/people/member",
    "/offerings",
    "/offerings/123",
    "/api/health",
    "/api/webhooks/resend",
    "/api/share/offering/123",
    "/api/share/profile/member",
  ]) {
    assert.equal(isExplicitlyPublicRoute(path), true, path);
  }

  for (const path of [
    "/today",
    "/journey",
    "/settings/profile",
    "/admin",
    "/offerings/new",
    "/offerings/123/edit",
    "/api/private",
  ]) {
    assert.equal(isExplicitlyPublicRoute(path), false, path);
  }
});

test("trusted anchor is reachable only through server/build modules and absent from browser clients", () => {
  const trusted = readFileSync(new URL("../lib/supabase/trusted-project.ts", import.meta.url), "utf8");
  const config = readFileSync(new URL("../lib/supabase/config.ts", import.meta.url), "utf8");
  const buildIdentity = readFileSync(new URL("../lib/supabase/build-identity.ts", import.meta.url), "utf8");
  const browserConfig = readFileSync(new URL("../lib/supabase/browser-config.ts", import.meta.url), "utf8");
  const browserClient = readFileSync(new URL("../lib/supabase/client.ts", import.meta.url), "utf8");

  assert.match(config, /import ["']server-only["']/);
  assert.match(buildIdentity, /getTrustedSupabaseProjectRef/);
  assert.match(trusted, /production: "xaipiovflxomcbfwtwmu"/);
  assert.doesNotMatch(browserConfig, /trusted-project|build-identity|xaipiovflxomcbfwtwmu|aaaaaaaaaaaaaaaaaaaa/);
  assert.doesNotMatch(browserClient, /trusted-project|build-identity|xaipiovflxomcbfwtwmu|aaaaaaaaaaaaaaaaaaaa/);
});
