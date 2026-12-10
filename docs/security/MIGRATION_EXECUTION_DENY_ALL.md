# DeedLight migration execution: DENY-ALL

**Status:** DENY-ALL. Approved-target allowlist: EMPTY. Production: NO-GO.
Implementation acceptance: WITHHELD. D08/D09: unresolved.

## Repository execution-path verifier

The verifier parses workflow/action YAML into structured data and follows checked-in workflows, local reusable workflow references, local composite action manifests and nested steps, local Node scripts invoked by workflow/action shell commands, static relative JavaScript imports/re-exports/literal require calls transitively, and static npm run aliases from every package script. Local shell, Python, Ruby, and PowerShell wrappers are inspected when referenced.

JavaScript is parsed with Acorn. Imports of child_process/module loaders, computed require/import expressions, direct child-process APIs, dynamic code evaluation, and alternate runtime process launch APIs are rejected in reachable scripts.

The supported shell subset is intentionally narrow: literal executable positions, simple assignments, line continuations, common wrappers, local interpreter script paths, npm aliases, and explicit disposable psql test files. Dynamic executable positions, eval, shell command substitution, backticks, bash -c, functions, aliases, traps, unsupported shells, unknown executables, unresolved local references, unsupported YAML, and ambiguous interpreter invocations fail closed.

The exact Reviewer Cycle 747 adversarial shape is a negative fixture: workflow invokes node scripts/migrate.mjs; that script imports node:child_process and calls spawnSync('supabase', ['db','push']). The verifier rejects the reachable child-process import.

### Static-analysis limits

This is not a complete shell, JavaScript, YAML, or program-semantics proof. It does not resolve remote third-party Actions, remote reusable workflows, downloaded artifacts, generated scripts, opaque package binaries, native addons, Docker images, hosted control planes, or commands assembled outside the supported syntax. Remote actions currently used by CI are not fetched or semantically audited here. Unsupported constructs in checked local execution paths fail closed, but unreferenced or externally supplied execution surfaces require separate inventory and controls.

## Side-effect evidence

The denial helper remains unconditional and has no positive authorization branch. The prior injected-object counters were removed as purported system-wide evidence.

Evidence is distinguished as follows:

1. Source-inspection tests check for environment, filesystem, child-process, network, and alternate process-launch dependencies in the helper.
2. A separate process probe runs under Node's permission model. Its preload traps process.env and common Node network entry points (net, tls, http, https, dns, and global fetch). Node permission mode denies child-process creation and filesystem writes; read access is limited to the helper and preload files.

This is process-level evidence for the instrumented Node APIs and Node permission model, not a kernel network namespace or system-wide syscall audit. Native addons, raw sockets outside the patched APIs, other runtimes, and external process supervisors are not covered.

## SQL Editor boundary

supabase/run_in_sql_editor_all.sql remains executable by an appropriately privileged SQL Editor user. The JavaScript helper is ordinary repository code and is not invoked by Supabase's hosted SQL Editor. Repository comments, workflow deletion, package-script removal, and the helper cannot intercept SQL pasted into the provider console.

No safe repository-only SQL guard can technically prevent an authorized SQL Editor user from executing the bundle without changing hosted database privileges or adding an independent external approval/control plane. The operational boundary is outside this repository: independently verified project identity, least-privilege SQL Editor access, separate owner authorization, controlled change windows, immutable audit records, and provider-side administrative controls. No hosted SQL was run or modified.

## Existing CI failures: run 48487732289

The previous exact-head workflow failure remains separate:

- Dependency audit: 25 findings (14 moderate, 8 high, 3 critical). This candidate does not change dependencies or lower the threshold. Remediation requires a fresh advisory report with IDs, dependency paths, fix availability, and breaking-change analysis; update only affected direct/transitive dependencies; regenerate and review the lockfile. Do not use npm audit fix --force.
- Gentle-delivery disposable PostgreSQL suite: scripts/test-gentle-delivery-transport.sql:96 failed with Delivery claim is not authorized. in authorize_delivery_job(uuid, uuid) behavior. Proposed investigation: inspect the exact SQL fixture and prerequisite migrations in disposable PostgreSQL 16; verify job state, claim token, expiry, and transaction order at the failing assertion; compare helper authorization semantics with expected token; add narrow positive and negative SQL cases; rerun only the disposable suite before broader CI.

No CI was dispatched for this candidate. Both failures remain unresolved; the old run is not evidence about this candidate.

## Validation

Run:
- node scripts/verify-migration-deny-all.mjs
- node --test scripts/test-migration-deny-all.mjs scripts/test-migration-deny-all-process.mjs
- node --permission --allow-fs-read=scripts/migration-deny-all.mjs --allow-fs-read=scripts/test-migration-deny-all-preload.cjs --allow-fs-read=scripts/test-migration-deny-all-process-probe.mjs --allow-fs-read=scripts/migration-deny-all-process-baseline.mjs --import=./scripts/test-migration-deny-all-preload.cjs scripts/test-migration-deny-all-process-probe.mjs

The final command is a dedicated process-level probe, not an OS-wide syscall audit.

## Authorization and residual SQL risk

The SQL bundle warning is not enforcement. A person with sufficient SQL Editor permission can execute it regardless of repository state. Any future manual execution requires a separately approved process and provider-side access controls.

No independent authorization authority is provisioned. No caller-controlled variable, repository file, branch name, environment value, or CLI argument may grant authority. The allowlist remains empty. D08 and D09 remain unresolved and are not selected by this candidate.
