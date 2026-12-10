# Supabase project identity boundary

DeedLight does not infer its Supabase target from a URL suffix, normalize malformed URLs, or fall back to a default project.

## Required runtime configuration

Server environments must set:

- `DEEDLIGHT_ENVIRONMENT`: exactly `development`, `test`, `preview`, or `production`.
- `SUPABASE_EXPECTED_PROJECT_REF`: the deployment's expected 20-character project reference.
- `SUPABASE_URL`: the canonical server-side project URL.
- `NEXT_PUBLIC_DEEDLIGHT_ENVIRONMENT`: the same environment classification.
- `NEXT_PUBLIC_SUPABASE_EXPECTED_PROJECT_REF`: the same expected project reference.
- `NEXT_PUBLIC_SUPABASE_URL`: the same canonical project URL.
- `NEXT_PUBLIC_SUPABASE_ANON_KEY`: the public anon key.

The expected project reference is independently configured. It must match the code-controlled trusted anchor for the selected environment. Server and browser environment classifications, expected references, and URLs must also agree.

## Trusted anchors

Trusted anchors are source-controlled configuration in `lib/supabase/trusted-project.ts`. That module is imported only by server-side identity, build and migration code; browser entry points do not import it:

| Environment | Trusted reference | Meaning |
|---|---|---|
| development | `aaaaaaaaaaaaaaaaaaaa` | Synthetic, non-provisioned isolation reference |
| test | `aaaaaaaaaaaaaaaaaaaa` | Synthetic CI reference |
| preview | None | Fails closed until an independently approved preview project exists |
| production | `xaipiovflxomcbfwtwmu` | Existing DeedLight project reference in repository configuration |

The synthetic development/test reference is not a provisioned Supabase project. It prevents local or CI configuration from silently targeting Production. A real non-production project must receive its own reviewed source-controlled anchor before it can be used.

The trusted anchor is never imported by browser code. Browser code receives only the public expected reference and public URL; Next.js configuration validates those values against the server-only anchor before producing the application build.

## URL rules

The accepted URL is exactly:

`https://<trusted-project-ref>.supabase.co`

HTTP, suffix hosts, credentials, ports (including explicit default ports), paths, queries, fragments, whitespace, placeholders, and normalization are rejected.

## Construction and migration ordering

Browser, SSR, middleware, delivery service-role, and webhook service-role clients validate identity before client construction. Middleware returns HTTP 503 for protected routes when identity validation or session refresh fails. Only explicitly listed public routes may continue without middleware identity; the webhook route independently validates its identity before its deferred service-role client can be constructed.

The Resend webhook recorder does not consult `DELIVERY_ENABLED`; inbound complaint and bounce suppression continues while outbound delivery is disabled.

The manual Supabase migration workflow invokes `scripts/supabase-migrate.mjs`. That script verifies the explicit environment, expected reference, source-controlled trusted anchor, target reference, and canonical URL before invoking either `supabase link` or `supabase db push`. Missing credentials also stop the sequence before either command.

Adding or changing a trusted environment anchor requires an intentional code review. Do not replace the anchor with another mutable environment variable or infer it from `SUPABASE_URL`.
