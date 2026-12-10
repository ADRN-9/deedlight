import type { NextConfig } from "next";
import { initOpenNextCloudflareForDev } from "@opennextjs/cloudflare";
import { assertSupabaseServerIdentity } from "./lib/supabase/build-identity";

// Validate server-only trust anchors before Next creates any browser/server bundles.
assertSupabaseServerIdentity();

// Allows `next dev` to understand Cloudflare bindings when you add them later.
initOpenNextCloudflareForDev();

const nextConfig: NextConfig = {
  images: {
    remotePatterns: [
      {
        protocol: "https",
        hostname: "*.supabase.co"
      }
    ]
  }
};

export default nextConfig;
