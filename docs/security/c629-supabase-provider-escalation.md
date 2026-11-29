# C629 — Supabase Production Provider Escalation and Dependency Tracker

- Project: DeedLight
- Priority: P0 / Production release blocker
- Owner: DeedLight Security Architect (provider coordination); named platform/database owners to be assigned
- Related work: C628 D01–D09
- Tracker status: **OPEN — provider escalation NOT SUBMITTED**
- Production posture: **NO-GO** for recovery authorization that depends on unverified provider guarantees
- Last updated: 2026-11-28

## Purpose and decision boundary

This document converts the nine C628 external-trust dependencies into individually trackable provider questions, acceptance criteria, and independent DeedLight decisions. It is an escalation package and evidence tracker, **not evidence that Supabase Support has received or answered a ticket**.

Provider response status is restricted to:

- `NOT SUBMITTED`: no verified submission.
- `PENDING`: submission independently evidenced; answer outstanding.
- `CONFIRMED`: written provider answer plus required technical acceptance evidence.
- `REJECTED`: provider explicitly says the requested guarantee/capability is unavailable or unsupported.
- `INSUFFICIENT EVIDENCE`: answer is ambiguous, conditional without an enforceable guarantee, undocumented, or not supported by acceptance evidence.

Initial status for every question: **NOT SUBMITTED**. Do not promote a status based on verbal assurances, generic PostgreSQL behavior, disposable-database tests, or an unanswered ticket.

## Provider evidence baseline (publicly documented behavior; not DeedLight Production evidence)

The following current Supabase documentation and Knowledge Base articles establish documented platform behavior for the stated workflows. These are **provider-published facts**, not proof that the same operation has been run against DeedLight Production. Product/plan/version applicability and DeedLight-specific runtime behavior must still be recorded independently.

1. **Restore to a new project / binary clone**: https://supabase.com/docs/guides/platform/clone-project (updated Nov 23, 2026).
   - The database copy includes schema, data, indexes, database roles/permissions/users, Auth user data (accounts, hashed passwords and auth-schema records), and the encryption root key. Copying the root key means Vault secrets and encrypted columns remain readable in the new project.
   - Selected configuration transfers: compute instance size, disk attributes, SSL enforcement and network restrictions.
   - Manual reconfiguration is required for Storage objects/settings (only Storage metadata copies), Edge Functions, Auth settings and API keys, Realtime settings, Database settings, integrations/settings, and project settings such as read replicas, log drains and add-ons.
   - Restore-to-new-project is a **binary restore**: enabled extensions that perform external operations (including pg_net, pg_cron and wrappers) are copied. Their jobs start as soon as restore completes. Supabase documents no way to exclude or pause them going into the restore.
   - A **logical restore with the Supabase CLI** is the documented alternative when cron jobs, webhook triggers or wrapper definitions must be inspected/removed before an external extension runs. It is manual and does not carry the encryption root key; the key must be migrated separately if Vault secrets/encrypted columns are to remain readable.
2. **How to stop pg_cron jobs from running on a restored project or branch**: https://supabase.com/kb/troubleshooting/how-to-stop-pg_cron-jobs-from-running-on-a-restored-project-or-branch (updated Nov 5, 2026).
   - A copy starts its pg_cron jobs before an operator can disable them.
   - A copy has the same system_identifier, settings and rows as its source, including a database-resident environment marker.
   - Branch without data contains jobs defined in migrations, created active; hand-created Production jobs are not included. Branch with data and restore-to-new-project contain data and active jobs from the copied snapshot.
   - The KB's suggested guards are mitigations with limits, not provider-enforced clone identity: a home-row guard applies only to branch-without-data; data branches/restores copy the row. Receiver-side secret rotation is an operational mitigation with a timing window and must not be confused with pre-execution isolation.
   - The KB explicitly excludes in-place backup restore over the same project, database webhooks/triggers/wrappers outside its examples, and third-party API key handling from the described guards.
3. **Vault and project root encryption key**: https://supabase.com/docs/guides/database/vault (updated Nov 16, 2026).
   - Vault stores secret ciphertext in database tables and exposes decrypted values through `vault.decrypted_secrets`; access to that view must be privilege-restricted.
   - Supabase manages a per-project root encryption key outside the database. The Management API can return the root key to an authorized project administrator.
   - Same-project pause/restore and in-place PITR keep the same key. Restore-to-new-project and branching copy the key to the new project. A manual pg_dump/pg_restore creates a fresh project key unless the key is deliberately migrated.
   - The root encryption key is an encryption-at-rest/decryption key for Vault/related data; it is **not** a unique incarnation attestation and is **not** an external KMS/HSM signing key. A copied Vault secret may be decrypted by a role authorized to read the decrypted view.
4. **Connection pooling**: https://supabase.com/docs/guides/database/connecting-to-postgres and https://supabase.com/docs/guides/database/connecting-to-postgres/pooling-and-limits.
   - Supabase hosted shared pooler is Supavisor; shared transaction mode multiplexes clients onto backend connections, while shared session mode keeps an assigned backend for a client session.
   - Supabase's dedicated pooler is PgBouncer (Pro plan and above) and runs in transaction mode only. It is a separate product/path and must not be described as Supavisor. Prepared-statement support and session-feature limits differ by pooler/mode/version.
   - These general descriptions do not establish the exact isolation/reset behavior of DeedLight's configured endpoint.
5. **pgsodium**: https://supabase.com/docs/guides/database/extensions/pgsodium.
   - Supabase labels pgsodium **pending deprecation**, does not recommend new use, and recommends Vault for secret storage. Vault is a separate extension and does not depend on pgsodium, though both use the same per-project root key.
6. **Backups/PITR**: https://supabase.com/docs/guides/platform/backups.
   - Use for provider's general backup/PITR behavior; mode-specific role/credential/session semantics still require explicit evidence where not stated by the relevant workflow documentation.

**Evidence boundary:** The clone facts above are provider-documented for restore-to-new-project/branch workflows. They are not independent DeedLight Production observations. C628's reported Production observations remain unverified unless supported by a DeedLight runtime artifact. Do not generalize clone semantics to every in-place restore, failover or provider recovery path without evidence. In particular, do not treat a copied PostgreSQL system_identifier, project marker row, endpoint URL, copied role, copied Auth record, Vault secret, root key or cron state as a unique Production incarnation credential.

---

## Individual provider dependency register

### D01 — Provider-authenticated physical database identity

- **Response status:** NOT SUBMITTED
- **Provider written confirmation required:** YES
- **DeedLight architecture decision required:** YES
- **Exact technical question:** Does Supabase expose an authenticated, machine-verifiable identity for the *currently running physical database incarnation*, distinct from the project identifier and endpoint identity? Does that identity change on in-place PITR, physical restore, restore-to-new-project/clone, project branch, failover, or replacement of the underlying database?
- **Expected guarantee:** A provider-authenticated attestation binds project, database instance/incarnation, restore event or epoch, and observation time. A restored copy cannot claim the source's current incarnation. Specify signature format, issuer, trust-chain distribution, freshness, revocation, and outage behavior.
- **Scenarios to answer:** (1) normal restart/failover without restore; (2) in-place PITR to an earlier timestamp; (3) physical backup restore; (4) restore-to-new-project clone; (5) project branch; (6) restore followed by another failover.
- **Acceptance criteria:** Capture pre-operation attestation; perform each supported scenario in a provider-approved non-production project; verify intended identity continuity/change; verify an old attestation is rejected after incarnation change; verify database superuser cannot forge or alter the attestation; verify expired/unavailable attestation fails closed.
- **Owner:** Supabase Platform/Database Engineering (provider); DeedLight Security Architect (internal).
- **Required provider response/configuration:** Written feature statement, API/interface and schema, signing-key trust model, lifecycle matrix, retention/freshness guarantees, supported plan/version requirements, and sample redacted attestation.
- **Security consequence if unavailable:** Database-local state cannot establish physical identity after rollback or clone; stale recovery authority could be replayed.
- **Fail-closed behavior:** Treat identity as unknown after any restore or uncertain lifecycle event; disable privileged recovery until independently re-established.

### D02 — PITR restoration and physical-clone state semantics

- **Response status:** NOT SUBMITTED
- **Provider written confirmation required:** YES, for semantics not already stated in the published clone documentation and for plan/version-specific applicability.
- **DeedLight architecture decision required:** YES
- **Documented restore-to-new-project facts:** The current Supabase clone guide says a binary clone copies schema, all data/indexes, database roles/permissions/users, Auth user accounts and hashed passwords/auth-schema records, the per-project encryption root key, and selected configuration (compute size, disk attributes, SSL enforcement and network restrictions). It does not copy Storage objects (only metadata), Edge Functions, Auth settings/API keys, Realtime settings, Database settings, integrations/settings or project settings such as read replicas, log drains and add-ons. Enabled external-operation extensions are copied and their jobs start as soon as restore completes.
- **Exact unresolved provider question:** For in-place PITR, same-project physical restore, project branching (with and without data), failover and other restore modes, which of the above database/catalog/credential/secret/configuration items are rewound, retained, regenerated, invalidated or excluded? What event/API proves each restore phase and completion? Identify plan, PostgreSQL version and workflow.
- **Expected guarantee:** A versioned restore-mode matrix covering schema/data/WAL, role catalog and password verifiers, Auth user records, JWT signing configuration and API keys, Vault root key, encrypted Vault rows/decrypted-secret access, enabled extensions and cron metadata, endpoint/project identity, TLS, network restrictions, selected project settings and provider-managed integrations.
- **Scenarios to answer:** Restore to before (a) authorization issuance, (b) consumption, (c) revocation, (d) database password rotation, (e) Auth/JWT key or API-key rotation, (f) cron disablement and (g) extension/configuration changes. Include binary clone and logical restore comparisons.
- **Acceptance criteria:** For every supported mode, inventory source and destination before/after and prove which state is copied/rewound/regenerated/manual. Verify copied Auth records and role credentials behave as documented; verify which Auth settings/API keys require reconfiguration. Verify Vault root-key and decrypted-secret behavior without exposing secret values. Verify restore completion and endpoint readiness are separately observable. Do not infer one mode's behavior from another.
- **Owner:** Supabase Database/Backup Engineering; DeedLight Database Lead.
- **Required provider response/configuration:** Written, version/plan-specific matrix for modes not fully covered by docs, exact completion event/audit interface, and credential/session invalidation semantics.
- **Security consequence if unavailable:** DeedLight may incorrectly assume that credentials, revoked authorizations or security controls survive rollback/clone.
- **Fail-closed behavior:** Treat any undocumented mode as unknown; quarantine restored databases and reject privileged/outbound trust until independent re-enrollment.

### D03 — Scheduled extension execution during restore/clone

- **Response status:** NOT SUBMITTED
- **Provider written confirmation required:** YES, narrowly for any supported exception, pre-execution suppression control, or plan/version-specific difference from the published binary-clone behavior.
- **DeedLight architecture decision required:** YES
- **Documented provider facts:** For restore-to-new-project binary clones, Supabase documents that enabled external-operation extensions (including pg_cron, pg_net and wrappers) are copied and their jobs start as soon as restore completes; there is no way to exclude or pause them going into the restore. The Nov 5, 2026 KB says copied jobs start before an operator can disable them. Branch-without-data copies active jobs defined by migrations; branch-with-data and physical/PITR restore copies active jobs and data. The same KB documents that copied system_identifier, settings and rows can match the source. A branch-without-data home-row guard does not protect a data branch or restore because those copy the marker row. Receiver-side secret rotation is a mitigation after copy creation, not proof of rejection before operator intervention.
- **Exact unresolved provider question:** Is there any supported provider-side, pre-execution quarantine/suppression mechanism or exception for the applicable restore/branch workflow, plan and version? If none, explicitly confirm that copied jobs can execute before operator action and identify the exact documented boundary. Clarify in-place restore behavior separately; the KB's example guards expressly do not cover in-place restore over the same project.
- **Expected guarantee:** DeedLight's external Production receivers—not copied database rows, cron state or operator timing—must independently reject any request from a clone/branch/restored incarnation before an operator can intervene. No copied database secret, environment marker, shared system_identifier or copied job credential alone can authorize a Production action.
- **Scenarios to answer/test:** (1) branch without data; (2) branch with data; (3) restore-to-new-project from physical backup; (4) restore-to-new-project using PITR; (5) in-place PITR/restore; (6) extension/job re-enable; (7) pg_cron→pg_net, Database Webhook/trigger and wrapper paths; (8) third-party API call. Capture first execution relative to restore completion and operator access.
- **Acceptance criteria:** In an isolated non-production source, install harmless scheduled sentinels that call controlled receiver endpoints. Create each copy type with active jobs. At the first possible copied-job execution—and **before any operator intervention, manual job disablement or post-copy secret rotation**—the external Production-equivalent receiver must reject every copy-originated request (e.g. 401/403), while accepting the authorized source request. Prove no protected state mutation, email/send, webhook action or third-party side effect occurs. Capture receiver audit logs and copied cron/job-run evidence. Test each endpoint class independently, including copied credentials, Auth/JWT bearer tokens and Vault-derived secrets. If rejection requires a human to rotate a secret after creation, the pre-intervention acceptance criterion fails. Also test the documented receiver-side rotation mitigation as defense-in-depth, not as the primary identity proof.
- **Owner:** Supabase Platform/Database Engineering; DeedLight Delivery Owner and External Endpoint Owner.
- **Required provider response/configuration:** Written statement of any supported pre-start control/exception and its timing guarantee; otherwise record the published no-pre-pause behavior as known and do not block on asking the provider to reconfirm it.
- **Security consequence if unavailable:** Copied cron/extension jobs can call live Production endpoints before the operator can disable them.
- **Fail-closed behavior:** All Production endpoints require independent, externally verifiable environment/incarnation authorization. Reject missing, copied, stale, replayed or ambiguous identity. Do not trust cron row, claim token, database flag, Vault secret or copied JWT alone.

### D04 — Connection-pool database-principal isolation

- **Response status:** NOT SUBMITTED
- **Provider written confirmation required:** YES, for exact hosted implementation/version semantics and guarantees not fully specified in public docs.
- **DeedLight architecture decision required:** YES
- **Product distinction:** On Supabase-hosted projects, the shared pooler is **Supavisor**. Its transaction mode multiplexes clients onto shared backend connections; its session mode assigns a backend connection to one client for that session. The dedicated pooler available on Pro and above is **PgBouncer**, a separate pooler that runs in transaction mode only. Do not conflate Supavisor and PgBouncer or transfer guarantees between them. Record the actual DeedLight hostname, port, pooler, mode and version.
- **Exact technical question:** For the exact DeedLight endpoint, what are the pool partition keys, client authentication and backend role semantics, transaction reset guarantees, prepared-statement behavior, cancellation/error cleanup and connection-recycle behavior? Can state or authorization context cross between client principals?
- **Expected guarantee:** Documented, version-specific isolation for each product/mode actually used. Transaction mode must not leak role/session state between clients; session mode must not reuse a checked-out backend across client sessions before a documented reset. Clarify unsupported session-level features and PgBouncer prepared-statement support/version requirements.
- **Scenarios to answer/test:** Distinct login roles interleaving successful and failed transactions; SET ROLE/RESET ROLE; SET/SET LOCAL; commit/rollback/aborted transaction; prepared statements; temp objects; advisory locks; cancellation; timeout; pool recycle; password rotation; role revocation; already-checked-out session; direct vs Supavisor session vs Supavisor transaction vs dedicated PgBouncer transaction.
- **Acceptance criteria:** Run a provider-approved concurrent two-principal test against each exact DeedLight pooler endpoint/mode. Record hostname/port/product/version. Assert session_user/current_user/effective privileges and absence of cross-client state after success, rollback, cancellation and reconnect. Prove credential revocation affects fresh connections and establish the behavior of already-authenticated pooled sessions. Do not use generic PgBouncer or PostgreSQL behavior as proof of Supavisor behavior.
- **Owner:** Supabase Supavisor/Pooler Engineering; DeedLight Database Architect.
- **Required provider response/configuration:** Pool key definition, backend assignment/reset semantics, version/feature matrix and supported isolation test guidance for hosted Supavisor and (if used) dedicated PgBouncer.
- **Security consequence if unavailable:** A request may execute under a prior principal's effective authorization context.
- **Fail-closed behavior:** Do not rely on mutable session state for recovery authorization. Use separately authenticated narrow connections and transaction-bound checks; prohibit any unproven pooler path for privileged recovery.

### D05 — Supported PostgreSQL Ed25519 and COSE verification

- **Response status:** NOT SUBMITTED
- **Provider written confirmation required:** YES
- **DeedLight architecture decision required:** YES
- **Exact technical question:** Which exact managed Supabase PostgreSQL versions and provider-supported extensions/libraries expose Ed25519 verification and standards-conformant COSE Sign1 verification? Are those functions permitted under managed roles and supported through major-version upgrades?
- **Expected guarantee:** Named, maintained and supported implementation; exact version/function signatures; algorithm restrictions; canonical encoding/parser behavior; security patch policy; upgrade compatibility. Distinguish Ed25519 primitive verification from complete COSE protected-header, payload and algorithm validation.
- **Scenarios to answer:** Valid signature; modified payload; wrong key; unknown key ID; malformed CBOR; duplicate/non-canonical headers; unsupported algorithm; algorithm confusion; detached payload; expired/revoked authorization; extension upgrade/removal.
- **Acceptance criteria:** Independent test vectors, including malformed/adversarial cases, against exact managed PostgreSQL version and extension. Verify no downgrade or alternate algorithm path. Document extension ownership and support lifecycle. Do not rely on a disposable PostgreSQL result alone.
- **Owner:** Supabase Database/Extensions Engineering; DeedLight Cryptography Reviewer.
- **Required provider response/configuration:** Supported extension/function matrix, versions, provider restrictions, maintenance/deprecation policy and upgrade guarantees.
- **Security consequence if unavailable:** Database verification may rely on unsupported, incomplete or deprecated cryptographic code.
- **Fail-closed behavior:** Supabase documents pgsodium as **pending deprecation** and does not recommend new use; Vault is a separate extension and does not depend on pgsodium. Do not describe pgsodium as already deprecated. Do not select pgsodium, pgjwt or hand-rolled COSE parsing as an unreviewed fallback. Any proposed cryptographic implementation requires a separate DeedLight design review and supported maintenance path. Unsupported verification means no privileged recovery.

### D06 — Independent database-principal authentication

- **Response status:** NOT SUBMITTED
- **Provider written confirmation required:** YES
- **DeedLight architecture decision required:** YES
- **Exact technical question:** For each restore mode, can a dedicated recovery login be authenticated and revoked independently of rollback-prone database contents? Precisely what happens to role/password verifiers, memberships, grants, existing direct sessions, checked-out pooler sessions, idle pooled backends and newly established connections?
- **Expected guarantee:** A credential rotated/revoked outside the restore snapshot cannot be silently resurrected by rollback. The provider must specify whether existing authenticated sessions survive password rotation, role alteration/drop or restore, and how they are forcibly invalidated across direct connections, Supavisor session/transaction modes and dedicated PgBouncer transaction mode.
- **Scenarios to answer/test:** Role created before snapshot; password rotated/revoked/dropped after snapshot; restore to before rotation/revocation; physical clone; existing direct connection; in-flight transaction; idle and checked-out Supavisor session connection; next transaction on Supavisor transaction mode; dedicated PgBouncer backend; pool recycle; fresh authentication; concurrent credential rotation/reconnect.
- **Acceptance criteria:** Use separate least-privilege recovery and application principals. Rotate/revoke a test credential after a snapshot, then restore/clone to a state containing the prior verifier. Prove fresh authentication with the old credential is rejected; prove old direct sessions and already-checked-out/pooled sessions cannot continue privileged work after the agreed revocation fence; prove a new pooled transaction cannot inherit old role/session authority. Record the provider-supported mechanism and exact timing. Do not expose credential values.
- **Owner:** Supabase Database Engineering; DeedLight Infrastructure Owner.
- **Required provider response/configuration:** Restore-specific role/password semantics, existing-session behavior, pooler invalidation mechanism and supported credential revocation procedure.
- **Security consequence if unavailable:** A snapshot may restore an old credential or leave an already-authenticated session usable after revocation.
- **Fail-closed behavior:** Recovery principal remains disabled until identity, grants, credential state and all old sessions/pooler paths are independently re-established or fenced after restore.

### D07 — Restore-incarnation fencing feasibility

- **Response status:** NOT SUBMITTED
- **Provider written confirmation required:** YES
- **DeedLight architecture decision required:** YES
- **Exact technical question:** Does Supabase provide a provider-enforced fence that prevents pre-restore credentials, database sessions, signed authorizations, Supabase Auth JWTs/API keys or external API requests from being accepted by a restored/cloned incarnation? If not, can the provider expose a trustworthy restore event/epoch to an external verifier?
- **Expected guarantee:** A restore/clone cannot replay an authorization, credential or token that was valid in a prior database snapshot. Provider must distinguish database role authentication from Auth JWT/API-key validation and state which settings/keys transfer, are regenerated or require manual reconfiguration.
- **Scenarios to answer/test:** (1) Restore before token/signature issuance; (2) restore after signed authorization issuance but before consumption; (3) restore before consumption/revocation; (4) restore after database password rotation; (5) copy Auth user records while Auth settings/API keys are not transferred; (6) replay previously issued access JWT, refresh token, anon/publishable key and service-role credential against Data API/Auth; (7) replay signed COSE authorization at the external receiver; (8) reuse existing direct/pooler sessions; (9) call Edge Function, DeedLight API and third-party endpoint with copied credentials; (10) source and clone active concurrently.
- **Acceptance criteria:** Issue a one-time signed authorization at generation N, consume/revoke it, then restore/clone a snapshot containing its unconsumed form; prove an external verifier whose state is outside PostgreSQL rejects it. Test JWT/API-key validation separately from database login: capture only synthetic test tokens, rotate/revoke the relevant test signing/configuration material, then prove old access/refresh JWTs and API credentials are either rejected immediately by a documented fence or expire within an explicitly bounded, accepted window. Test existing authenticated DB sessions and pooled connections from D06. At the first possible copied-job execution, prove all external Production-equivalent endpoints reject the clone before operator intervention. Demonstrate source remains authorized and source/clone cannot both satisfy Production identity. Record all endpoint responses and audit evidence; no credential values in artifacts.
- **Owner:** Supabase Platform/Auth/Database Engineering; DeedLight Security Architect and External Endpoint Owner.
- **Required provider response/configuration:** Written Auth JWT/API-key behavior across clone/restore, signing-key rotation and revocation semantics, restore event/epoch capability, and database session invalidation semantics. Distinguish documented settings that do not transfer on clone from unresolved in-place restore behavior.
- **Security consequence if unavailable:** Old signed authorizations, JWTs, credentials or pooled sessions may be replayed against live external services after rollback/clone.
- **Fail-closed behavior:** A restore/clone or uncertain lifecycle event invalidates trust. External endpoints must check an independently controlled generation/incarnation authorization and reject old or copied bearer tokens; no database-resident marker, JWT alone, copied secret or claim token can re-enroll the clone.

### D08 — Independent monotonic generation authority

- **Response status:** NOT SUBMITTED (provider question only if Supabase offers a candidate capability)
- **Provider written confirmation required:** CONDITIONAL — ask whether a Supabase-managed service exists; absence of one does not block DeedLight from selecting an external authority.
- **DeedLight architecture decision required:** YES — mandatory internal architecture decision.
- **Exact technical question:** Does Supabase offer a provider-managed monotonic counter/epoch service that is transactionally durable outside the restored database and cannot be rolled back with PITR or clone? If so, what are its consistency, durability, failover and tenant-isolation guarantees?
- **Expected guarantee:** Atomic compare-and-advance; linearizable/strongly consistent reads and writes; state independent of PostgreSQL backups/restores; durable revocation; replay resistance; auditable writes; explicit unavailability semantics.
- **Scenarios to answer:** PostgreSQL PITR to old generation; concurrent generation advancement; authority failover; network partition; duplicate request; retry after ambiguous response; authority restore; account/project migration.
- **Acceptance criteria:** Advance from N to N+1; rewind PostgreSQL to N; verify N remains rejected. Race concurrent advances and replay old requests. Simulate authority outage and ambiguous write response; prove no stale authorization is accepted.
- **Owner:** DeedLight Security Architect and External Trust Service Owner. Supabase Platform Engineering only for candidate provider service confirmation.
- **Required provider response/configuration:** Written yes/no and specification for any candidate Supabase service. DeedLight must independently select and approve an external authority if no suitable provider capability exists.
- **Security consequence if unavailable:** Database rollback can rewind authorization generation and revive stale grants.
- **Fail-closed behavior:** No successful, authoritative generation read/advance means no privileged recovery. Do not substitute database sequence/table, timestamp, cron job or cache.

### D09 — External signing and private-key custody

- **Response status:** NOT SUBMITTED (provider question only for supported external KMS/HSM integration guarantees)
- **Provider written confirmation required:** CONDITIONAL — only for a claimed Supabase-supported external KMS/HSM integration or provider-specific trust-boundary behavior.
- **DeedLight architecture decision required:** YES — mandatory internal architecture decision.
- **Important key distinction:** Supabase's per-project **Vault encryption root key** is managed in Supabase's secured backend systems, is used to decrypt Vault ciphertext and encrypted columns, and is copied during restore-to-new-project and branching. Vault secrets are encrypted in database storage but are exposed in decrypted form through `vault.decrypted_secrets` to roles granted access. Therefore a binary clone that receives the root key and Vault rows can decrypt copied Vault secrets; a Vault secret is not an external, non-exportable signing key. The root encryption key is not a database-incarnation identifier and must not be used as a signer identity. An independently selected external KMS/HSM signing key is a distinct key with its own custody, identity, authorization and audit boundary.
- **Exact unresolved technical question:** Does Supabase provide a supported integration to an external KMS/HSM that keeps DeedLight's signing private key non-exportable and inaccessible to PostgreSQL/database roles, copied Vault secrets and restored/cloned projects? What are the provider's documented root-key behavior for each in-place PITR/restore mode not already covered by public docs?
- **Expected guarantee:** Signing private key remains outside PostgreSQL and Vault; signing requires independently authenticated workload identity and current external authorization; key rotation/revocation survives database rollback; every signing event is auditable. Supabase Vault root-key portability is treated only as documented encryption behavior, not as KMS signing custody.
- **Scenarios to answer/test:** Binary clone and branch; same-project in-place PITR; logical pg_dump/restore with and without root-key migration; copied Vault secret read via decrypted view; compromised database superuser; external KMS outage; key rotation/revocation; ambiguous signing response; source/clone concurrent operation.
- **Acceptance criteria:** In a controlled test, clone/restore the database and prove the copied Vault secret is readable wherever the copied root key makes it so; prove it cannot sign because the signing key is held by an independent KMS/HSM. Attempt signing without external authorization; verify rejection. Rotate/revoke signer key and prove prior authorizations fail. Verify non-exportability, scoped workload identity, key version, audit event and outage fail-closed behavior.
- **Owner:** DeedLight Security Owner and KMS Administrator; Supabase Platform/Security Engineering for provider integration statements.
- **Required provider response/configuration:** Written external KMS/HSM integration support statement, integration method, network/auth model, and any restore-mode-specific root-key behavior not already published.
- **Security consequence if unavailable:** A copied Vault secret or database compromise could be mistaken for independent signing authority.
- **Fail-closed behavior:** Never use Supabase Vault or its copied root key as a substitute for an independent signing key. No signing from database-held private keys or copied secrets. If external KMS authorization cannot be established, refuse signing.

---

## Provider escalation package (single coordinated P0 ticket)

**Suggested subject:** P0 Security Architecture Escalation — PITR/Clone Incarnation Identity, Scheduled Workload Isolation, and External Recovery Trust Guarantees (DeedLight)

**Suggested routing:** Supabase Support → Database/Platform Engineering; request escalation to Backup/Restore, Supavisor, Extensions and Security/KMS owners as applicable.

**Submission state:** NOT SUBMITTED. The following is prepared text only.

### Ticket body

We are designing a fail-closed recovery authorization boundary for a production application using Supabase-managed PostgreSQL. The security design must remain safe across in-place PITR, physical backup restoration, restore-to-new-project/clone, project branching, failover and recovery from ambiguous provider outcomes.

We need written, version-specific answers from the teams responsible for managed PostgreSQL, backup/restore, Supavisor, extensions and platform security. Please answer each numbered question explicitly; where a capability is not supported, please say so rather than suggesting an unverified PostgreSQL workaround.

1. **Physical database identity (D01):** Is there a provider-authenticated attestation for the currently running physical database incarnation? Does it change for PITR, physical restore, clone, branch and failover? Provide interface, issuer/signature, freshness, lifecycle and anti-forgery guarantees.
2. **Restore semantics (D02):** The current clone docs already document that binary restore-to-new-project copies roles, Auth user records (including hashed passwords), Vault encryption root key, selected compute/disk/SSL/network settings, and active external-operation extensions/jobs; Auth settings/API keys, Edge Functions, Realtime, DB settings, integrations, Storage objects and several project settings require manual reconfiguration. Please provide the remaining mode/version-specific matrix for in-place PITR, physical restore, branch with/without data, and failover, including credential/session semantics.
3. **Scheduled work (D03):** The clone docs and Nov 5, 2026 KB state that binary-copy jobs start before operator intervention and cannot be paused going into restore. Is any supported pre-execution exception/control available for our exact plan/workflow? Confirm the distinction between branch without data, branch with data, physical/PITR restore-to-new-project, and in-place restore. We will independently test that external Production endpoints reject copied jobs before any operator intervention.
4. **Pooler isolation (D04):** Distinguish hosted shared Supavisor (transaction and session modes) from dedicated PgBouncer (transaction mode only). For the exact endpoint/version used, document pool partitioning, role authentication, backend reset, session-state isolation, prepared statement and session-feature support, and credential revocation behavior.
5. **Ed25519/COSE (D05):** Which managed PostgreSQL versions and supported extensions provide Ed25519 verification and complete COSE Sign1 verification? Provide function names, versions, algorithm and parser guarantees, role restrictions, upgrade/deprecation policy.
6. **Recovery principal (D06):** For each restore mode, how are custom login roles, password verifiers, memberships, grants, direct sessions, checked-out pooler sessions and idle pooled backends handled? How are revoked credentials prevented from being resurrected or used through an already-authenticated session?
7. **Restore fencing (D07):** Is there a provider-enforced mechanism that invalidates pre-restore database credentials/sessions, signed authorizations, Auth JWTs, API keys and external API requests, or exposes a trustworthy restore epoch/event to an external verifier? Distinguish Auth settings/API keys from copied Auth user records. If unsupported, explicitly confirm.
8. **Monotonic generation (D08):** Does Supabase provide a strongly consistent, rollback-independent monotonic generation/epoch authority outside the PostgreSQL restore domain? If yes, provide durability, consistency, failover and audit guarantees. If no, explicitly confirm no suitable managed capability is offered.
9. **External signing/KMS (D09):** What supported integrations allow an external KMS/HSM to hold non-exportable signing private keys inaccessible to database roles and restored clones? Distinguish the Supabase Vault encryption root key, decrypted Vault secrets, and independent external signing keys. Clarify any unpublished in-place PITR/root-key behavior.

For each response, please identify the applicable product/plan, PostgreSQL and pooler versions, documented support status, operational prerequisites, failure behavior, and whether the guarantee is contractual/documented or best-effort. Please distinguish confirmed platform behavior from recommendations or generic PostgreSQL behavior.

### Requested provider evidence

- Written response linked to each D01–D09.
- Applicable product and version identifiers.
- API/interface specifications and relevant documentation.
- Restore/clone lifecycle guarantees.
- Provider-supported test environment and acceptance procedure.
- Explicit statement for every unsupported or unavailable guarantee.

### Security posture while awaiting response

No Production configuration, credentials, migrations or recovery contracts are to be changed as part of this escalation. DeedLight will not treat queue claims, copied database state, PostgreSQL system identifiers, database-resident secrets, or successful disposable PostgreSQL tests as independent recovery authority.

---

## DeedLight decisions that must not be delegated to Supabase

These are internal architecture decisions even if provider answers inform them.

1. **Choose an independent trust authority.** Select an externally durable service that owns monotonic generation, restore-incarnation fencing, authorization expiry/revocation and replay prevention. It must be outside the Supabase PostgreSQL backup/restore domain. Define availability, consistency, tenant isolation, audit, disaster recovery, retention, cost and exit strategy.
2. **Choose KMS/HSM and key custody.** Select an external KMS/HSM with non-exportable signing keys, separate administrators, scoped workload identity, rotation, revocation, audit logging and tested recovery. Define signer authorization policy and emergency key compromise procedure.
3. **Define trust protocol.** Specify signed authorization claims, target project/database/incarnation binding, generation, nonce, audience, expiry, key ID, algorithm allowlist, canonical encoding and one-time consumption. Reject ambiguous outcomes.
4. **Define restore quarantine.** All restored/cloned databases begin untrusted. Prevent outbound Production delivery and privileged recovery until an independent authority has approved the exact incarnation. Include cron, extension, edge-function and external endpoint paths.
5. **Choose principal topology.** Separate app, delivery, migration, operator and recovery principals. Minimize grants; avoid service-role or database-superuser dependence for ordinary recovery operations.
6. **Define degraded-mode behavior.** Trust authority/KMS/network outages, delayed provider events, clock uncertainty, lost response after write/sign, and partial restore all fail closed. Define human break-glass governance without silent bypass.
7. **Approve verification implementation.** Choose a maintained cryptographic library/verification boundary based on supported provider capability and independent review; do not assume PostgreSQL is the correct place to parse/verify COSE.
8. **Own lifecycle operations.** Define how source and clone are distinguished, how old keys and authorizations are revoked, and how a restored Production service is re-enrolled.

## Tracking and acceptance workflow

For each D01–D09, maintain:
- provider response status and date;
- ticket URL/ID and exact written answer;
- provider contact/team and applicable versions;
- evidence links and limitations;
- named DeedLight owner;
- acceptance-test run, environment and result;
- security reviewer disposition;
- remaining blockers and next action.

Status transition rules:
- `NOT SUBMITTED → PENDING`: only after ticket submission is independently evidenced by ticket ID/URL or sent correspondence record.
- `PENDING → CONFIRMED`: written answer plus acceptance criteria passed and reviewed.
- `PENDING → REJECTED`: explicit provider denial or unsupported capability.
- Any state → `INSUFFICIENT EVIDENCE`: evidence is ambiguous, incomplete, stale, or cannot be reproduced.
- A rejected provider capability can be closed only after an independently reviewed DeedLight replacement architecture passes the same security objective. Rejection itself is not acceptance.

## Production gate

Production remains **NO-GO** for trust/recovery paths that rely on any unresolved D01–D09 guarantee. No provider answer alone grants Production approval. Level 2 security review must verify the integrated design and adversarial acceptance tests, including:

- PITR and clone with old authorization replay;
- concurrent source/clone isolation;
- copied scheduled job attempting outbound action;
- revoked credential after rollback;
- pooler cross-principal concurrency;
- malformed and substituted cryptographic signatures;
- monotonic generation during restore and authority failover;
- KMS outage, key revocation and ambiguous signing outcome;
- external endpoint rejection for untrusted incarnations.

No Production configuration, credentials, existing migrations, or recovery authorization contracts are changed by this document.

## C632 independent-review findings and disposition

The following changes address the six findings raised against reviewed HEAD `1117f87d34c8137c383f2fece6fc35e5dc39a36a`. Line numbers refer to this revised file version and are included for fresh review.

| Finding | Revised lines | Change |
|---|---:|---|
| F1 | 25–40, 75–89 | Clone copy facts (roles, Auth records, root key and settings) plus D02 restore matrix. |
| F2 | 25–40, 90–104 | Published copy/cron behavior plus pre-operator external endpoint rejection criteria in D03. |
| F3 | 40–44, 176–190 | Vault root key/decrypted-secret semantics plus distinct external KMS/HSM signing custody in D09. |
| F4 | 47–48, 105–119 | Hosted Supavisor vs dedicated PgBouncer distinction and exact endpoint acceptance in D04. |
| F5 | 134–161 | D06 credentials, sessions and poolers; D07 signed authorizations, JWT/API keys and external API replay. |
| F6 | 51, 120–133 | Correct pgsodium status to pending deprecation and clarify Vault independence. |

Additional evidence baseline and cross-cutting distinctions: lines 25–56. Escalation questions were aligned with the revised D02–D09 scopes.

## Current status snapshot

| ID | Provider response | Written confirmation required | Internal decision required | Gate |
|---|---|---|---|---|
| D01 | NOT SUBMITTED | Yes | Yes | BLOCKED |
| D02 | NOT SUBMITTED | Yes | Yes | BLOCKED |
| D03 | NOT SUBMITTED | Yes | Yes | BLOCKED |
| D04 | NOT SUBMITTED | Yes | Yes | BLOCKED |
| D05 | NOT SUBMITTED | Yes | Yes | BLOCKED |
| D06 | NOT SUBMITTED | Yes | Yes | BLOCKED |
| D07 | NOT SUBMITTED | Yes | Yes | BLOCKED |
| D08 | NOT SUBMITTED | Conditional | Yes | BLOCKED |
| D09 | NOT SUBMITTED | Conditional | Yes | BLOCKED |

**Next action:** A DeedLight-authorized owner must submit the prepared ticket through the authenticated Supabase Support channel, capture the ticket ID/URL and submitted body, then update the individual status records to PENDING. No submission has been performed by this change.
