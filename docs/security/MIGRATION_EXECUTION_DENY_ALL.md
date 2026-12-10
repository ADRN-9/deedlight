# DeedLight migration execution: DENY-ALL

**Status:** DENY-ALL. Approved-target allowlist: EMPTY. Production: NO-GO.
Implementation acceptance: WITHHELD. D08/D09: unresolved.

## Current enforcement

This candidate removes repository-controlled migration execution entry points:

- Deletes the manually dispatchable **.github/workflows/supabase-migrations.yml**.
- Removes **supabase:link**, **supabase:push**, and **supabase:reset** package scripts.
- Adds an unconditional **executeMigration()** denial function. It accepts no authorization configuration and does not read caller input, environment variables, credentials, files, executable paths, or database state.
- Adds negative tests for absent authority, malformed/conflicting targets, caller overrides, and zero side-effect counters.
- Adds a repository verifier that inventories every GitHub Actions workflow file and rejects known Supabase CLI migration commands, SQL-bundle execution references, and non-test SQL files invoked by psql.
- Adds both checks to ordinary hosted PR validation; this does not authorize privileged CI or any migration.

There is deliberately no positive authorization branch and no approved target.

## Manual SQL Editor risk

**supabase/run_in_sql_editor_all.sql** is a manual SQL Editor bundle. It contains executable schema and data statements and does not pass through the GitHub workflow, package-script, or JavaScript denial boundary.

The candidate adds a warning to the bundle, but a comment is not an enforcement mechanism. A person with SQL Editor access can still paste and execute it. Do not execute this bundle against Production, Preview, or any hosted project. No hosted database was contacted or changed for this candidate.

Any future manual SQL process requires a separately authorized target, independently verified project identity, explicit owner authorization, reviewed migration-history reconciliation, and evidence of the exact SQL bytes and execution outcome. Those prerequisites are not satisfied.

## Execution integrity

No migration executable is resolved or launched while DENY-ALL remains in force. Consequently there is no PATH lookup, CLI version probe, credential read, subprocess, network connection, or database connection in the denial implementation.

This is stronger than selecting a CLI version and hoping authorization is correct: no migration execution capability is exposed by the candidate code.

Executable pinning, trusted absolute path, signature/digest verification, minimal subprocess environment, symlink defenses, and filesystem race protection remain mandatory design gates before any future executor can be considered. They are not claimed as implemented by this deny-only candidate.

## Scope and limitations

The repository verifier covers package scripts and checked-in GitHub Actions workflow files. It is not an operating-system sandbox. A user with shell access can independently install or invoke a Supabase CLI outside the repository, and an authorized SQL Editor user can manually execute SQL. External automation not represented in this repository is also outside this scan.

No independent authorization authority is provisioned. No caller-controlled variable, repository file, branch name, environment value, or CLI argument may grant authority.

## Acceptance tests

Run in an isolated, non-privileged checkout:

    node scripts/verify-migration-deny-all.mjs
    node --test scripts/test-migration-deny-all.mjs

The expected negative-test counters are all zero:

- credential reads
- executable probes
- subprocess launches
- database connections
- database mutations

The tests establish behavior of the denial stub and repository inventory. They do not establish OS-level prevention of external CLI use, SQL Editor enforcement, target identity for a future executor, or Production migration safety.

## Future authorization prerequisites

Before a future proposal can replace DENY-ALL, it must supply independently governed authorization outside candidate-repository control, verified target identity, complete entry-point inventory, executable integrity and race protection, explicit minimal subprocess environment, disposable PostgreSQL/Auth preflight, and end-to-end zero-side-effect denial evidence. The approved-target allowlist must remain empty until a separate owner decision backed by independent authority evidence.

D08 and D09 remain separate unresolved architecture decisions. This document does not select an authority, KMS, signing provider, or funding path.
