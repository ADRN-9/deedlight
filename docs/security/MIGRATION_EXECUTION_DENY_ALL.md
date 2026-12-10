# DeedLight migration execution: DENY-ALL

**Status:** DENY-ALL. Approved-target allowlist: EMPTY. Production: NO-GO.
Implementation acceptance: WITHHELD. D08/D09: unresolved.

## Repository execution-path verifier

The verifier parses workflow/action YAML into structured data and follows checked-in workflows, local reusable workflow references, local composite action manifests and nested steps, local Node scripts invoked by workflow/action shell commands, static relative JavaScript imports/re-exports/literal require calls transitively, and static npm run aliases from every package script. Local shell wrappers are inspected when referenced. Referenced Python, Ruby, PowerShell, batch, and command scripts are rejected as unsupported rather than assumed safe.

JavaScript is parsed with Acorn and TypeScript with the TypeScript compiler parser. Static relative imports and the repository's configured @/* root alias are followed transitively. Imports of child_process/module loaders, computed require/import expressions, direct child-process APIs, dynamic code evaluation, worker APIs, shell-template launchers, and alternate runtime process launch APIs are rejected in reachable scripts.

The supported shell subset is intentionally narrow: literal executable positions, simple assignments, static command substitutions, line continuations, common wrappers, local interpreter script paths, npm aliases, and psql test files restricted to loopback, port 5432, and a *_test database. Static \\ir includes are followed only inside scripts/test-*.sql and supabase/migrations/*.sql; connection-changing, shell, and other psql meta-commands (except the fixed \\set ON_ERROR_STOP on directive), remote psql targets, and SQL external process/network/file surfaces fail closed. Non-root working directories and unsupported interpreter flags fail closed. Dynamic executable positions, eval, shell command substitution, backticks, bash -c, functions, aliases, traps, unsupported shells, unknown executables, unresolved local references, unsupported YAML, and ambiguous interpreter invocations fail closed.

The exact Reviewer Cycle 747 adversarial shape is a negative fixture: workflow invokes node scripts/migrate.mjs; that script imports node:child_process and calls spawnSync('supabase', ['db','push']). The verifier rejects the reachable child-process import.

### Static-analysis limits

This is not a complete shell, JavaScript, YAML, or program-semantics proof. It does not resolve remote third-party Actions, remote reusable workflows, downloaded artifacts, generated scripts, opaque package binaries, native addons, Docker images, hosted control planes, or commands assembled outside the supported syntax. Remote actions currently used by CI are not fetched or semantically audited here. Unsupported constructs in checked local execution paths fail closed, but unreferenced or externally supplied execution surfaces require separate inventory and controls.

## Side-effect evidence

The denial helper remains unconditional and has no positive authorization branch. The prior injected-object counters were removed as purported system-wide evidence.

Evidence is distinguished as follows:

1. Source-inspection tests check for environment, filesystem, child-process, network, and alternate process-launch dependencies in the helper.
2. A separate process probe runs under Node's permission model. Its preload records process.env reads/writes and traps common Node network entry points (net, tls, http, https, dns, and global fetch). The probe instruments common filesystem APIs after module loading. Node permission mode denies child-process creation and filesystem writes; filesystem reads are allowlisted to the helper, preload, probe, and baseline fixture.
3. The process probe requires zero observed environment writes, network attempts, and filesystem API attempts, with no additional helper-attributable environment reads beyond a no-op import baseline. Child-process creation is denied by Node's permission model; it is not claimed as a system-wide counter.

This is process-level evidence for the instrumented Node APIs and Node permission model, not a kernel network namespace or system-wide syscall audit. Native addons, raw sockets outside the patched APIs, other runtimes, and external process supervisors are not covered.

## SQL Editor boundary

supabase/run_in_sql_editor_all.sql remains executable by an appropriately privileged SQL Editor user. The JavaScript helper is ordinary repository code and is not invoked by Supabase's hosted SQL Editor. Repository comments, workflow deletion, package-script removal, and the helper cannot intercept SQL pasted into the provider console.

No safe repository-only SQL guard can technically prevent an authorized SQL Editor user from executing the bundle without changing hosted database privileges or adding an independent external approval/control plane. The operational boundary is outside this repository: independently verified project identity, least-privilege SQL Editor access, separate owner authorization, controlled change windows, immutable audit records, and provider-side administrative controls. No hosted SQL was run or modified.

## Existing CI failures: run 48487732289

The previous exact-head workflow failure remains separate:

- Dependency audit: 25 findings (14 moderate, 8 high, 3 critical). The recorded high/critical package ranges include body-parser 2.0.0–2.3.0, cross-spawn 7.0.0–7.1.0, Next.js 16.0.0–16.4.4, proxy-addr 1.1.0–2.0.7, sharp below 0.35.5, source-map-js 1.0.0–1.2.1, undici 7.0.0–7.30.0, ws 8.0.0–8.22.2, and zod below 4.6.6. The lockfile contained Next.js 16.3.6, cross-spawn 7.0.6, proxy-addr 2.0.7, sharp 0.35.4, source-map-js 1.2.1, undici 7.29.0, ws 8.21.0, zod 4.4.3, and Wrangler 4.137.0. Some advisories offer non-forced fixes; others propose breaking upgrades to Next.js 16.5.1, Wrangler 4.172.1, OpenNext Cloudflare 1.20.20, or Zod 4.6.7. This candidate adds only the already-locked Acorn/YAML parser dependencies and does not alter audit thresholds. Remediation should first apply compatible non-forced fixes in a separate dependency candidate, then deliberately review direct Next.js/Zod and OpenNext/Wrangler version changes, regenerate the lockfile, and rerun audit plus build/package checks. Do not use npm audit fix --force.
- Gentle-delivery disposable PostgreSQL suite: scripts/test-gentle-delivery-transport.sql:96 failed at the first positive call to authorize_delivery_job(uuid, uuid). The source-level cause is established: the fixture hard-codes 2026-10-26 16:01 UTC for claim_delivery_jobs, while migration 020 sets claim_expires_at = p_now + 5 minutes and authorize_delivery_job rejects claim_expires_at <= now(). The recorded CI run was 2026-12-10, so the claim had already expired relative to the database clock before the test authorized it. This is a stale-time test-fixture defect, not evidence of a hosted database issue. Proposed remediation in a separate delivery-test change: derive the current UTC ISO-week start at test runtime, seed weekly_goodness_features for that date, use one transaction-stable now() value for enqueue/claim scheduling, and ensure claim p_now is current/future relative to the authorization now() check. Preserve the negative expired-claim assertion by explicitly setting claim_expires_at to now() - interval '1 second'.

An initial push of the follow-on branch automatically triggered run 48491765960 on intermediate commit 9ecfaea5e8af9c2f53dda758335cd4d96c259e79 (no workflow_dispatch was used). Its repository verifier failed because the first implementation treated a reachable TypeScript module as shell; the final candidate adds TypeScript AST analysis and the configured @/* import alias. In that intermediate run, the disposable gentle-delivery SQL suite also failed with the same expired-claim fixture defect; the other database jobs passed. The final exact HEAD commit uses [skip ci], so no CI was dispatched or run for the final exact HEAD. Both the historical dependency audit gate and the unrelated delivery fixture issue remain unresolved; intermediate runs are not exact-head evidence.

## Validation

Run:
- node scripts/verify-migration-deny-all.mjs
- node --test scripts/test-migration-deny-all.mjs scripts/test-migration-deny-all-process.mjs
- node --permission --allow-fs-read=scripts/migration-deny-all.mjs --allow-fs-read=scripts/test-migration-deny-all-preload.cjs --allow-fs-read=scripts/test-migration-deny-all-process-probe.mjs --allow-fs-read=scripts/migration-deny-all-process-baseline.mjs --import=./scripts/test-migration-deny-all-preload.cjs scripts/test-migration-deny-all-process-probe.mjs

The final command is a dedicated process-level probe, not an OS-wide syscall audit.

## Authorization and residual SQL risk

The SQL bundle warning is not enforcement. A person with sufficient SQL Editor permission can execute it regardless of repository state. Any future manual execution requires a separately approved process and provider-side access controls.

No independent authorization authority is provisioned. No caller-controlled variable, repository file, branch name, environment value, or CLI argument may grant authority. The allowlist remains empty. D08 and D09 remain unresolved and are not selected by this candidate.
