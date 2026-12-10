# DeedLight migration execution: DENY-ALL

**Status:** DENY-ALL. Approved-target allowlist: EMPTY. Production: NO-GO.
Implementation acceptance: WITHHELD. D08/D09: unresolved.

## Repository execution-path verifier

The verifier parses workflow/action YAML into structured data and follows checked-in workflows, local reusable workflow references, local composite action manifests and nested steps, local Node scripts invoked by workflow/action shell commands, static relative JavaScript imports/re-exports/literal require calls transitively, and static npm run aliases from every package script. Local shell wrappers are inspected when referenced. Referenced Python, Ruby, PowerShell, batch, and command scripts are rejected as unsupported rather than assumed safe.

JavaScript is parsed with Acorn and TypeScript with the TypeScript compiler parser. Static relative imports and the repository's configured @/* root alias are followed transitively. Node command parsing distinguishes every --import, --require/-r, --loader and --experimental-loader option (separate and equals forms) from the actual entrypoint, and inspects every preload plus the actual script. NODE_OPTIONS declarations and shell assignments are parsed for the same preload paths. A safe preload is never treated as a substitute for inspecting the main entrypoint. Imports of child_process/module loaders, computed require/import expressions, direct child-process APIs, process.execve (including computed access), dynamic Function/eval construction, global Function aliases, constructor/prototype and reflective retrieval, worker APIs, shell-template launchers, and alternate runtime process launch APIs are rejected in reachable scripts.

The supported shell subset is intentionally narrow: literal executable positions, simple assignments, static command substitutions, line continuations, common wrappers, local interpreter script paths, npm aliases, and psql test files restricted to one explicit loopback host, port 5432, a plain *_test database identifier, and one SQL file. Duplicate or conflicting connection arguments, positional connection strings, PostgreSQL URI and keyword/value connection strings, unknown psql options, and connection overrides through PGHOST/PGPORT/PGDATABASE/PGSERVICE-family variables fail closed. PGPASSWORD is accepted only as the fixed disposable-test value. Workflow, job, step and local-action environment declarations are inspected; NODE_OPTIONS preloads are followed; credential-derived environment values, database URL overrides, PATH/code-injection variables, and runner PATH/ENV mutation are rejected. Static \\ir includes are followed only inside scripts/test-*.sql and supabase/migrations/*.sql; connection-changing, shell, and other psql meta-commands (except the fixed \\set ON_ERROR_STOP on directive), remote psql targets, and SQL external process/network/file surfaces fail closed. Non-root working directories and unsupported interpreter flags fail closed. Dynamic executable positions, eval, shell command substitution, backticks, bash -c, functions, aliases, traps, unsupported shells, unknown executables, unresolved local references, unsupported YAML, and ambiguous interpreter invocations fail closed.

The exact Reviewer Cycle 747 adversarial shape is a negative fixture: workflow invokes node scripts/migrate.mjs; that script imports node:child_process and calls spawnSync('supabase', ['db','push']). The verifier rejects the reachable child-process import.

### Static-analysis limits

This is not a complete shell, JavaScript, YAML, or program-semantics proof. It does not resolve remote third-party Actions, remote reusable workflows, downloaded artifacts, generated scripts, opaque package binaries, native addons, Docker images, hosted control planes, or commands assembled outside the supported syntax. Remote actions currently used by CI are not fetched or semantically audited here. The verifier reports remote action/workflow references, container images, deployment environments and secret inputs as opaque execution surfaces. Workflow and job permissions are constrained to read/none. These reports are inventory, not proof that external action code is safe. Unsupported constructs in checked local execution paths fail closed, but unreferenced or externally supplied execution surfaces require separate inventory and controls.

## Side-effect evidence

The denial helper remains unconditional and has no positive authorization branch. The prior injected-object counters were removed as purported system-wide evidence.

Evidence is distinguished as follows:

1. Source-inspection tests check for environment, filesystem, child-process, network, and alternate process-launch dependencies in the helper.
2. A separate process probe runs under Node's permission model. The preload installs process.env instrumentation before importing the baseline or denial helper. It records property reads/accesses, writes, deletions, property definitions, enumeration and whole-object replacement attempts. It instruments common filesystem read, metadata and directory APIs (including fs/promises) as counted pass-through calls so Node's module loader can load the allowlisted probe/helper modules. It blocks filesystem write/mutation APIs and read/write opens. It also blocks common TCP, TLS, HTTP/HTTPS, HTTP/2, UDP, DNS, fetch and WebSocket entry points.
3. The process probe compares the helper import and denial call against a no-op import baseline, allowing only environment and filesystem-read observations no greater than the baseline. It then intentionally invokes canaries for environment deletion/definition/enumeration, filesystem stat/lstat/statfs/directory operations against unallowlisted paths, TCP, HTTP, HTTP/2, UDP, DNS and fetch. Read-only filesystem APIs are delegated to Node's permission model, which denies paths outside the explicit four-file allowlist; write APIs are blocked by the preload and by Node's permission model. The child-process restriction is a Node permission-model boundary, not a system-wide process counter.

This is process-level evidence for the instrumented Node APIs and Node permission model, not a kernel network namespace or system-wide syscall audit. Read-only filesystem calls are counted and permission-checked rather than universally blocked by the preload; the no-op import baseline accounts for module-loader reads. Node's internal module loader, native addons, raw syscalls, raw sockets outside patched APIs, process.execve itself, other runtimes and external process supervisors are not universally instrumented. Static source analysis rejects process.execve in reachable JavaScript/TypeScript. No universal zero-side-effect proof is claimed.

## SQL Editor boundary

supabase/run_in_sql_editor_all.sql remains executable by an appropriately privileged SQL Editor user. The JavaScript helper is ordinary repository code and is not invoked by Supabase's hosted SQL Editor. Repository comments, workflow deletion, package-script removal, and the helper cannot intercept SQL pasted into the provider console.

No safe repository-only SQL guard can technically prevent an authorized SQL Editor user from executing the bundle without changing hosted database privileges or adding an independent external approval/control plane. The operational boundary is outside this repository: independently verified project identity, least-privilege SQL Editor access, separate owner authorization, controlled change windows, immutable audit records, and provider-side administrative controls. No hosted SQL was run or modified.

## Existing CI failures: run 48487732289

The previous exact-head workflow failure remains separate:

- Dependency audit: 25 findings (14 moderate, 8 high, 3 critical). The recorded high/critical package ranges include body-parser 2.0.0–2.3.0, cross-spawn 7.0.0–7.1.0, Next.js 16.0.0–16.4.4, proxy-addr 1.1.0–2.0.7, sharp below 0.35.5, source-map-js 1.0.0–1.2.1, undici 7.0.0–7.30.0, ws 8.0.0–8.22.2, and zod below 4.6.6. The lockfile contained Next.js 16.3.6, cross-spawn 7.0.6, proxy-addr 2.0.7, sharp 0.35.4, source-map-js 1.2.1, undici 7.29.0, ws 8.21.0, zod 4.4.3, and Wrangler 4.137.0. Some advisories offer non-forced fixes; others propose breaking upgrades to Next.js 16.5.1, Wrangler 4.172.1, OpenNext Cloudflare 1.20.20, or Zod 4.6.7. This candidate adds only the already-locked Acorn/YAML parser dependencies and does not alter audit thresholds. Remediation should first apply compatible non-forced fixes in a separate dependency candidate, then deliberately review direct Next.js/Zod and OpenNext/Wrangler version changes, regenerate the lockfile, and rerun audit plus build/package checks. Do not use npm audit fix --force.
- Gentle-delivery disposable PostgreSQL suite: scripts/test-gentle-delivery-transport.sql:96 failed at the first positive call to authorize_delivery_job(uuid, uuid). The source-level cause is established: the fixture hard-codes 2026-10-26 16:01 UTC for claim_delivery_jobs, while migration 020 sets claim_expires_at = p_now + 5 minutes and authorize_delivery_job rejects claim_expires_at <= now(). The recorded CI run was 2026-12-10, so the claim had already expired relative to the database clock before the test authorized it. This is a stale-time test-fixture defect, not evidence of a hosted database issue. Proposed remediation in a separate delivery-test change: derive the current UTC ISO-week start at test runtime, seed weekly_goodness_features for that date, use one transaction-stable now() value for enqueue/claim scheduling, and ensure claim p_now is current/future relative to the authorization now() check. Preserve the negative expired-claim assertion by explicitly setting claim_expires_at to now() - interval '1 second'.

Cycle 748 initially triggered run 48491765960 on an intermediate commit (no workflow_dispatch was used). Its verifier failed because the first implementation treated a reachable TypeScript module as shell; the Cycle 748 final candidate added TypeScript AST analysis and the configured @/* import alias. The disposable gentle-delivery SQL suite also failed on the historical expired-claim fixture. Cycle 748's final exact HEAD used [skip ci], so that candidate had no exact-head hosted result. Cycle 749 addresses the expired-claim fixture and adds further verifier coverage; its exact-head CI status is recorded in the Cycle 749 handoff.

## Validation

Run:
- node scripts/verify-migration-deny-all.mjs
- node --check scripts/test-migration-deny-all.mjs
- node --check scripts/test-migration-deny-all-process.mjs
- node --check scripts/test-migration-deny-all-process-probe.mjs
- node --check scripts/test-migration-deny-all-preload.cjs
- node --test scripts/test-migration-deny-all.mjs scripts/test-migration-deny-all-process.mjs
- node --permission --allow-fs-read=scripts/migration-deny-all.mjs --allow-fs-read=scripts/test-migration-deny-all-preload.cjs --allow-fs-read=scripts/test-migration-deny-all-process-probe.mjs --allow-fs-read=scripts/migration-deny-all-process-baseline.mjs --import=./scripts/test-migration-deny-all-preload.cjs scripts/test-migration-deny-all-process-probe.mjs

The final command is a dedicated process-level probe, not an OS-wide syscall audit.

## Authorization and residual SQL risk

The SQL bundle warning is not enforcement. A person with sufficient SQL Editor permission can execute it regardless of repository state. Any future manual execution requires a separately approved process and provider-side access controls.

No independent authorization authority is provisioned. No caller-controlled variable, repository file, branch name, environment value, or CLI argument may grant authority. The allowlist remains empty. D08 and D09 remain unresolved and are not selected by this candidate.

## Cycle 749 follow-on remediation

**Starting branch verification:** security/migration-deny-all-cycle-748 was not at the Manager-supplied expected SHA 3c142beb88d3f51ff5ce9e714fafae151b669bc4. The actual branch head was 5992be0c00554af35c3958395fef4b7a4c102252, tree 6aad294a82fb8d18a1cbf0129ceb9e019899caa0. It is a descendant of the supplied 3c142... commit (three commits ahead, zero behind) and nine commits ahead of base d83813ba29831498846d9fa915ae210769c94e48. The existing Cycle 748 branch was preserved; Cycle 749 continues from its verified actual HEAD.

The Cycle 749 verifier additionally:
- Parses Node options before selecting the first actual script entrypoint; follows repeated --import, --require/-r, --loader and --experimental-loader preloads in separate-argument and equals forms.
- Parses NODE_OPTIONS in workflow/job/step environments and shell assignments.
- Rejects unapproved Node flags, filesystem write grants, non-allowlisted filesystem read grants and dynamic entrypoints.
- Rejects direct/aliased/computed Function, eval, Reflect, process.execve, constructor/prototype access and reflective function retrieval in reachable JS/TS.
- Requires unambiguous psql arguments and rejects duplicate/conflicting options, URI/keyword connection strings, positional targets, remote hosts, PG connection overrides and non-test database names.
- Inspects workflow, job, step and local-action environments; rejects secret interpolation into shell commands, sensitive environment values, database URL overrides, PATH/code-injection overrides and dynamic writes to GITHUB_ENV/GITHUB_PATH.
- Reports remote Actions, reusable workflows, container images, deployment environments and secret inputs as opaque execution surfaces. They are inventoried, not semantically verified.

The adversarial suite now includes Node preload-vs-entrypoint fixtures, NODE_OPTIONS preloads, process.execve direct/computed/aliased cases, Function aliases and reflective constructors, TypeScript dynamic execution, psql URI/keyword/duplicate/remote connection fixtures, workflow/job/step environment injection, permission escalation and opaque external execution inventory. The two malformed regex literals identified in Cycle 748 were corrected. The workflow now runs node --check on all migration verifier test/probe modules under its supported Node 24 runtime before the test suite.

The disposable scripts/test-gentle-delivery-transport.sql fixture no longer hard-codes the October 2026 week. It derives the UTC ISO-week Monday from one clock_timestamp() value, curates that week, enqueues with that same timestamp, claims with a current timestamp plus one minute, and retains the explicit expired-claim negative assertion. No production migration was changed.

### Dependency audit remains unresolved

The exact run 48487732289 audit log identified:
- Non-force npm audit fix candidates: body-parser (GHSA-27r3-jxmh-p828), cross-spawn (GHSA-ghv9-86vm-4v8m, GHSA-m6qr-m48x-3xhh, GHSA-w3gc-668g-rf8f), proxy-addr (GHSA-jqcg-44mw-7w3h), qs (GHSA-6pq8-jhm2-2vcw), and source-map-js (GHSA-68fv-2mgg-jv7q).
- Force-only advisory remediation reported by npm: glob/minimatch, Next.js (GHSA-3w37-wq28-93x7 and other Next advisories), sharp (GHSA-wq5f-xc86-pv6w), terser (GHSA-6jpm-p5cq-9q44), undici (multiple advisories), ws and zod. npm proposed out-of-range upgrades including Next.js 16.5.1, OpenNext Cloudflare 1.20.20, Wrangler 4.172.1 and Zod 4.6.7.

No dependency versions or audit thresholds were changed in Cycle 749. A fresh npm audit, compatible updates and lockfile regeneration were not run because no local repository checkout/package-registry execution environment was available. The inherited high/critical advisory gate remains unresolved. Do not use npm audit fix --force.

### Cycle 749 execution evidence

Local repository tests and Node 24 syntax checks were not run in this environment: the container has Node 22.16.0 but no DeedLight checkout, and outbound GitHub access from the container is unavailable. Exact-head hosted validation was obtained on the code candidate commit 63c5969545a6f97c835479a432485d2d0189dccf (tree 3d9dcab1b9f2c1552d5a0e66534eaed78217a701) in GitHub Actions run 48506055638, using Node 24.22.3.

Results from that exact-head run:
- Migration repository verifier: PASS; 2 workflows, 0 local composite actions, 19 reachable scripts, with external actions/containers reported as opaque surfaces.
- Node 24 syntax checks for the migration test/probe modules: PASS.
- Migration verifier and process/source-inspection Node tests: 42 passed, 0 failed.
- Isolated process probe: PASS, including environment mutation/enumeration, filesystem metadata/directory and network API canaries. Output explicitly states this is not kernel-wide evidence.
- Sprint 12.1 security assertions: PASS.
- Sprint 12.2 delivery security assertions: PASS.
- Delivery reliability security assertions: PASS.
- Gentle-delivery transport security assertions: PASS.
- Auth pgcrypto schema-qualification assertions: PASS.
- All four disposable PostgreSQL behavior jobs (Sprint 12.2, delivery reliability, gentle-delivery transport, and auth pgcrypto): PASS. No hosted database was accessed.
- The high/critical dependency audit gate: FAIL, with 25 findings (14 moderate, 8 high, 3 critical). This was the only failing job/step in the exact-head run.
- TypeScript, Next build and Cloudflare package steps did not run because the audit gate stopped the validate job. They are NOT RUN, not PASS.

No test is considered passing merely because it was added or committed; the above results are from the actual hosted exact-head run.

The SQL Editor limitation remains unchanged: repository code and documentation cannot prevent an appropriately privileged SQL Editor user from executing the bundle. No hosted SQL was executed. Migration authorization remains DENY-ALL, allowlist EMPTY, Production NO-GO, implementation acceptance WITHHELD and D08/D09 unresolved.

### Exact-head dependency audit detail

Run 48506055638 reproduced the inherited audit failure on the Cycle 749 code candidate. The report identified these direct/transitive package groups:
- body-parser 2.0.0–2.3.0 (high): GHSA-27r3-jxmh-p828; non-force npm audit fix available.
- cross-spawn 7.0.0–7.1.0 (critical): GHSA-ghv9-86vm-4v8m, GHSA-m6qr-m48x-3xhh, GHSA-w3gc-668g-rf8f; non-force npm audit fix available.
- glob <=14.0.5 and minimatch 7.0.0–11.0.7 (moderate): fix requires an out-of-range OpenNext Cloudflare 1.20.20 upgrade.
- Next.js 16.0.0–16.4.4 (critical): multiple advisories including GHSA-3w37-wq28-93x7; npm proposes Next.js 16.5.1 outside the stated range.
- proxy-addr 1.1.0–2.0.7 (critical): GHSA-jqcg-44mw-7w3h; non-force npm audit fix available.
- qs 6.7.0–6.16.0 (moderate): GHSA-6pq8-jhm2-2vcw; non-force npm audit fix available.
- sharp below 0.35.5 (high): GHSA-wq5f-xc86-pv6w; npm proposes Wrangler 4.172.1 outside the stated range.
- source-map-js 1.0.0–1.2.1 (high): GHSA-68fv-2mgg-jv7q; non-force npm audit fix available.
- terser 5.0.0–5.51.2 (moderate): GHSA-6jpm-p5cq-9q44; npm proposes OpenNext Cloudflare 1.20.20 outside the stated range.
- undici 7.0.0–7.30.0 (high): multiple advisories; npm proposes Wrangler 4.172.1 outside the stated range.
- ws 8.0.0–8.22.2 (high): GHSA-37g9-w4hg-h9qr; npm proposes Wrangler 4.172.1 outside the stated range.
- zod below 4.6.6 (high): GHSA-mrhx-c7xc-m3w5; npm proposes Zod 4.6.7 outside the stated range.

A compatible non-force remediation pass for body-parser, cross-spawn, proxy-addr, qs and source-map-js is a separate dependency candidate. The force-only transitive groups require a compatibility review of Next.js, OpenNext Cloudflare, Wrangler and Zod before any lockfile change. No audit fix was applied, no threshold was weakened, and no package versions were changed in this migration-security candidate.

