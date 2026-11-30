# ADR 0013 · Recover readiness and owner QA feedback in the existing daemon

## Context

Published reviews need a distinct readiness gate. A requested reviewer is
not an approval, a successful check can belong to another head or app,
and a test environment can contain an older candidate. QA can report a
failure after readiness or while the owner is reviewing. A daemon restart
must not lose that report or launch work before the tracker state is known.

## Decision

Extend the opt-in host runner and current admission checkpoint. Keep the
upstream scheduler and isolated phase execution unchanged. Store readiness
under the existing publication intent rather than introducing another
scheduler, service, credential store or durable journal.

Require current configured human approvals, branch-specific trusted checks,
resolved threads across all heads, the current Jira QA List receipt and
exact-candidate environment evidence. Record observations privately with
their approved head vector. The reference adapter reads both classic branch
protection and active rulesets. It pins check app/status identities and
deployment actors. Agent-modified CI workflows cannot certify themselves.

Persist the readiness intent before projecting Linear. Reobserve gates
before and after the write, verify state and correction-label cleanup,
then confirm readiness through the existing CAS. Continue observing parked
Ready for Test work. On confirmed drift, stage withdrawal
and reconcile Human Review before clearing the readiness intent. Withdrawal
does not grant implementation authority. Transient access failures leave
the last confirmed tracker state and report an unconfirmed observation
with backoff, rather than causing tracker churn.

Capture QA only through the authenticated owner boundary and current package.
Use a report ID bound to owner, run generation, requirements, candidate and
text. Persist its immutable handoff before changing tracker state. After
In Progress readback and fresh source/candidate checks, atomically reopen the
same run at Implementation. Retain QA provenance and any staged PR findings,
invalidate validation, demo and publication evidence, and require another
owner approval. A replay against an older package cannot reopen the run.
An owner QA report observed during publication cancels that host task at
the next poll. Publication completion also rechecks for QA before accepting
its receipt. Cancellation cannot reverse an already applied remote effect.

## Recovery and limits

Use the existing private content-addressed evidence and journal. Restore
verifies staged readiness and QA references. A write with a lost response
is reconciled from the observed tracker state without repeating its effect.
Only the final resume event can make a staged QA report runnable.

The host adapter runs in an owner-private scratch directory with the existing
environment allowlist. No coding agent receives tracker or publication
credentials. Keep adapter code and private configuration outside worker
write scopes.

Remote systems do not provide a joint transaction. Gates can change after
the last read; the next bounded observation withdraws readiness. Unknown
rules, incomplete pages, missing checks, inaccessible services and mismatched
deployment provenance hold the run. Readiness does not merge, deploy or mark
Done. Projects without GitHub deployment provenance must supply an equivalent
trusted environment observer instead of treating unknown state as success.

## Alternatives

A second readiness daemon would duplicate ownership and recovery. Letting
models approve readiness would replace observed service state with an
unverifiable assertion. Treating Ready for Test as permanent would leave
the tracker misleading after an approval, check or environment regresses.

## References

- [Review monitoring and correction recovery](adr-0012-review-monitoring.md)
- [GitHub pull request review schema](https://docs.github.com/en/graphql/reference/pulls)
- [GitHub active branch rules](https://docs.github.com/en/rest/repos/rules#get-rules-for-a-branch)
- [GitHub deployment observations](https://docs.github.com/en/rest/deployments/deployments)
