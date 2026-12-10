"use client";

import { createBrowserClient } from "@supabase/ssr";
import { constructAfterIdentityValidation } from "./identity";
import { getSupabaseBrowserConfig } from "./browser-config";

type BrowserClient = ReturnType<typeof createBrowserClient>;

let browserClient: BrowserClient | null = null;

export function createBrowserClientWithFactory(
  env?: Record<string, string | undefined>,
  factory: typeof createBrowserClient = createBrowserClient,
): BrowserClient {
  return constructAfterIdentityValidation(
    () => {
      const config = getSupabaseBrowserConfig(env);
      if (!config.isConfigured) {
        throw new Error("Missing Supabase browser anon key.");
      }
      return config;
    },
    (config) => factory(config.url, config.anonKey),
  );
}

export function createClient() {
  if (!browserClient) {
    browserClient = createBrowserClientWithFactory();
  }
  return browserClient;
}
