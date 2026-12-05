# D09 — External Signing and Private-Key Custody

**Status:** OPEN — key-custody requirements recorded; no KMS/HSM selected or provisioned.  
**Scope:** Signing authority for recovery and external Production authorizations.

## Security objective

Signing private keys must remain outside PostgreSQL, Supabase Vault, repository contents, browser configuration, worker logs, and restored/cloned database state. Signing must require independently authenticated workload identity and current D08 generation authorization.

## Key distinction

Supabase's per-project Vault encryption root key is an encryption/decryption key for Vault secrets and related encrypted data. The provider escalation documents that the root key and Vault rows are copied during binary restore-to-new-project/clone. Roles authorized for `vault.decrypted_secrets` can read decrypted values. Therefore a copied Vault secret may be recoverable by a restored clone.

The Vault root key is not a database-incarnation attestation and is not an independent signing key. It must not be used as the D08 generation authority, a signer identity, or a substitute for external KMS/HSM custody.

## Required KMS/HSM properties

The selected service must provide:

1. Non-exportable asymmetric signing keys, with private material unavailable to PostgreSQL roles, Vault, application runtime memory except through the signing API, and copied database state.
2. Scoped workload identity and explicit signing authorization. Possession of a database service-role credential, copied Vault secret, or valid database row must not by itself authorize signing.
3. Key versioning, rotation, revocation, and a documented propagation/fencing bound that remains effective after PostgreSQL rollback.
4. Public-key distribution and offline verification with a controlled trust-root and rotation process.
5. Tamper-evident audit records for key creation, policy changes, signing, denied signing, rotation, revocation, and administrator actions.
6. Separate administrative roles for key custodians, workload identity administrators, and application operators.
7. Fail-closed behavior during KMS outage, identity uncertainty, key disablement, ambiguous signing responses, and stale authorization.

## Target signing protocol to evaluate

- The D08 authority establishes the current incarnation/generation and authorizes a narrowly scoped signing operation.
- The workload authenticates to the external KMS/HSM using short-lived, scoped workload identity. Database credentials and copied Vault secrets are insufficient.
- The KMS/HSM signs only the exact canonical authorization payload. The payload binds generation, audience/receiver, operation, nonce, expiry, key version, and relevant subject.
- The external receiver independently verifies the signature, current D08 generation, audience, expiry, and one-time nonce consumption.
- A restored database cannot export or reproduce the private key, roll back KMS key revocation, or cause an external receiver to accept an old-generation authorization.

This is an architecture target only. No signer, key algorithm, KMS product, trust policy, or production integration has been approved.

## Required adversarial acceptance

- Clone/restore a database containing Vault rows and prove copied Vault values cannot sign.
- Attempt signing from a database superuser, service-role credential, restored clone, and workload without the required external identity; all must be denied.
- Rotate/revoke a signing key and prove prior authorizations fail at the receiver within a documented bound, including after PostgreSQL rollback.
- Simulate KMS outage, denied policy, timeout after possible signature creation, lost response, replay, duplicate signing request, and key-version transition.
- Prove private-key material is non-exportable and absent from logs, traces, artifacts, repository files, and browser bundles.
- Verify source/clone concurrency cannot produce two accepted Production identities for the same generation.

## Open decisions

- KMS/HSM provider, account ownership, region, key type/algorithm, and signing API.
- Workload identity and policy conditions that bind signing to D08 generation authority.
- Public-key pinning/distribution, verifier rotation, revocation, and cache freshness.
- Key rotation cadence, emergency compromise process, audit retention, availability target, and recovery drills.
- Cost ceiling, data residency, contractual requirements, and provider exit/migration plan.

## Evidence and restrictions

The existing `docs/security/c629-supabase-provider-escalation.md` correctly distinguishes the copied Supabase Vault encryption root key from independent external signing-key custody. D09 provider questions are conditional and the escalation remains NOT SUBMITTED. No KMS/HSM has been selected or provisioned; no key or credential has been created or changed; no spending or Production operation is authorized by this document.

**Release gate:** D09 remains BLOCKED until external non-exportable key custody, scoped workload authorization, revocation behavior, auditability, and source/clone rejection are demonstrated. Documentation and mocked signatures alone do not satisfy this gate.
