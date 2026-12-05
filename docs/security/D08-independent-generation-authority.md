# D08 — Independent Monotonic Generation Authority

**Status:** OPEN — architecture requirements recorded; no provider or authority selected.  
**Scope:** Recovery/clone incarnation fencing, independent of the Supabase PostgreSQL restore domain.

## Security objective

A database restored to an older snapshot, cloned, or branched must not regain authority to call Production receivers or consume a previously valid authorization. PostgreSQL rows, system identifiers, claim tokens, copied Vault secrets, and database-local counters are not independent trust anchors because they may be copied or rewound with the database.

## Required authority properties

The selected authority must:

1. Live outside the Supabase PostgreSQL backup, PITR, clone, and branch domain.
2. Provide a strongly consistent, monotonic generation per DeedLight Production trust domain. Concurrent generation advances must serialize; rollback of PostgreSQL must never roll back the authority's current generation.
3. Issue narrowly scoped authorizations bound to the current generation, intended receiver/audience, operation, unique nonce, expiry, and relevant workload identity.
4. Support atomic single-use consumption or equivalent replay prevention at the external receiver.
5. Expose auditable generation changes, authorization issuance/consumption, revocation, and failed attempts without placing secrets in repository artifacts.
6. Define high-availability, failover, disaster-recovery, retention, tenant isolation, data residency, and exit/migration behavior.
7. Fail closed during network partitions, authority outages, stale reads, ambiguous writes, clock uncertainty, and unknown recovery state.

## Trust protocol to evaluate

- The external authority owns the current generation; DeedLight's database stores only a non-authoritative reference/cache.
- A controlled recovery operation requests a generation advance from the external authority. It does not mark a restored database trusted by updating a row in that database.
- An external Production receiver verifies workload identity and a signed, audience-bound authorization against the current generation and consumes its nonce atomically.
- A source and a restored clone cannot both satisfy the receiver's current-generation check. A stale generation, replayed nonce, wrong audience, expired authorization, or unavailable authority is rejected.
- A database restore or uncertain lifecycle event starts in quarantine. Delivery, scheduler, and other Production side effects remain disabled until the external authority explicitly enrolls the intended incarnation.

This is a target protocol, not an implemented or approved design. The authority's identity, exact enrollment procedure, request/response schema, and break-glass governance remain open.

## Required adversarial acceptance

- Advance generation N to N+1, rewind PostgreSQL to a snapshot containing N, and prove all N authorizations are rejected by an external receiver.
- Race concurrent generation advances and prove there is one monotonic winner.
- Replay a consumed authorization and reuse a nonce across receivers/audiences.
- Simulate authority failover, outage, partition, stale response, duplicate request, and a lost response after a successful advance.
- Run source and clone concurrently; prove only the explicitly enrolled incarnation can authorize Production actions.
- Prove recovery does not rely on post-clone human intervention to rotate copied secrets before the first copied scheduled task executes.

## Open decisions

- Authority service/vendor and its independently administered account.
- Consistency and failover contract, including behavior during ambiguous generation writes.
- Tenant/project identity binding and workload identity mechanism.
- Authorization token format, expiry, nonce storage, and receiver-side consumption transaction.
- Audit retention, privacy, data residency, availability target, cost ceiling, and exit strategy.
- Break-glass approval and recovery procedure that cannot silently bypass normal fencing.

## Evidence and restrictions

The existing `docs/security/c629-supabase-provider-escalation.md` records D08 as an independent DeedLight architecture decision and asks Supabase only whether it offers a suitable managed capability. The provider escalation remains NOT SUBMITTED. No authority has been provisioned, no external request has been sent, and no spending, credential, Production, or hosted database change is authorized by this document.

**Release gate:** D08 remains BLOCKED until an authority is selected, its independent durability and consistency are evidenced, and the receiver-side clone/restore replay tests pass. A green repository CI run or successful disposable PostgreSQL test is not D08 evidence.
