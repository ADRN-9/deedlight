import { NextResponse, type NextRequest } from "next/server";
import { createServerClient } from "@supabase/ssr";
import { getSupabaseConfig } from "./config";

const PUBLIC_EXACT_PATHS = new Set([
  "/",
  "/about",
  "/guidelines",
  "/privacy",
  "/terms",
  "/login",
  "/signup",
  "/quiet",
  "/rising",
  "/weekly",
  "/videos",
  "/invite",
  "/offerings",
  "/api/health",
  "/api/share/default",
  "/api/share/today",
  "/api/share/weekly",
]);

export function isExplicitlyPublicRoute(pathname: string): boolean {
  if (PUBLIC_EXACT_PATHS.has(pathname)) return true;
  if (pathname === "/api/webhooks/resend") return true;
  if (/^\/people\/[^/]+$/.test(pathname)) return true;
  if (/^\/offerings\/[^/]+$/.test(pathname) && pathname !== "/offerings/new") return true;
  if (/^\/api\/share\/offering\/[^/]+$/.test(pathname)) return true;
  if (/^\/api\/share\/profile\/[^/]+$/.test(pathname)) return true;
  return false;
}

function identityUnavailable(request: NextRequest) {
  if (isExplicitlyPublicRoute(request.nextUrl.pathname)) {
    return NextResponse.next({ request });
  }
  return NextResponse.json(
    { error: "Application identity configuration is unavailable." },
    { status: 503 },
  );
}

export async function updateSession(request: NextRequest) {
  // The webhook route verifies its own signed request and validates its
  // server-only Supabase identity before constructing a service-role client.
  if (request.nextUrl.pathname === "/api/webhooks/resend") {
    return NextResponse.next({ request });
  }

  let config: ReturnType<typeof getSupabaseConfig>;
  try {
    config = getSupabaseConfig();
  } catch {
    return identityUnavailable(request);
  }

  if (!config.isConfigured || !config.url || !config.anonKey) {
    return identityUnavailable(request);
  }

  let supabaseResponse = NextResponse.next({ request });

  try {
    const supabase = createServerClient(config.url, config.anonKey, {
      cookies: {
        getAll() {
          return request.cookies.getAll();
        },
        setAll(cookiesToSet) {
          cookiesToSet.forEach(({ name, value }) => request.cookies.set(name, value));
          supabaseResponse = NextResponse.next({ request });
          cookiesToSet.forEach(({ name, value, options }) => supabaseResponse.cookies.set(name, value, options));
        },
      },
    });

    await supabase.auth.getUser();
    return supabaseResponse;
  } catch {
    return identityUnavailable(request);
  }
}
