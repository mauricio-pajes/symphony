# ADR 0003 · Internal workflow under the existing issue claim

- Accepted for incremental implementation · November 26, 2026

## Context

The initial opt-in extension changes provider when a tracker state changes.
Routine steps such as a validation retry, independent review or read-only
investigation should be possible while the ticket remains in one external state.
Provider workers currently have different access to tracker tooling and their
terminal results do not form a reliable transition contract.

## Decision

Add a small internal phase reducer behind the current dispatch path. The existing
orchestrator retains tracker reconciliation, supervision, claim, retry and cleanup.
The reducer consumes versioned outcomes and emits a next phase, a wait reason or
an effect request. The same Elixir process owns live scheduling. It uses existing
worker supervision to run one phase at a time under the claim. In internal mode,
only an explicit retry outcome with remaining phase budget schedules a failure
retry. The orchestrator applies the backoff. A parked run has no worker slot.
Add parallel readers later and keep the same workspace writer rule.

| Contract | Minimum fields and validation |
| --- | --- |
| Phase request | Run, phase, attempt generation, policy and requirement revision, project, workspace lease, selected execution tuple, deadline, allowed capabilities and artifact refs. |
| Provider outcome | Schema version, typed status, observed session and usage (optional), summary, criterion and artifact claims, findings and blocker code. Results are proposals until validated. |
| Event | Version, run, phase, generation, sequence, timestamp, type and bounded, scoped fields. Engine events record verified progress and decisions. Provider events record observations with provenance. Ignore duplicates and late generations. |
| Checkpoint | Run/phase generation, approved requirements and policy revisions, tracker state, input/output refs and hashes, bound session if resumable, completed criteria, pending effects. Store outside agent-writable directories. |
| Handoff | Scoped working branch or immutable diff, open criteria, relevant decisions and scoped evidence, tests and findings. Preserve the source revisions. Pass only the next phase's required context. |
| Effect request | Scoped issue, action, destination, expected external revision, payload digest, matching actor approval when required and stable idempotency key. Send through the engine's authorized effect path. |

A successful tool exit is not a phase outcome. The engine verifies evidence
against the requested revision and applies the decision. The worker's result
cannot create its own permissions or approvals. Projection to Linear happens at
configured milestones. The originating Jira integration is read-only.

Keep the first slice local and serial, with ephemeral detailed history and
read-only tracker access in internal mode. Legacy writes apply only to legacy
workflow runs. Before dispatching an internal run, persist a minimal admission
and lease record outside the workspace. Bind it to an issue and run ID, daemon
boot ID, attempt generation, workspace identity and an OS process-tree identity
that can be revalidated after a restart. Persist the launch reservation before
starting a worker and confirm its handle before permitting it to write. A crash
between spawn and acknowledgement leaves a pending lease that requires
reconciliation. Persist parked status, retry budgets and the classification
attempt keyed to the requirements revision. Polls cannot redispatch an admitted run that is parked, completed or awaiting
intervention. A Linear comment or incidental revision change cannot rearm it.
On restart, reconcile the tracker and recorded leases before assigning a writer.
If ownership or exit cannot be verified, quarantine that workspace and surface
an intervention. Issue an explicit new run authorization before replacing a
closed run. Reject late events from previous run or boot IDs.

The admission journal uses a bounded, versioned JSON file in a private, separate
state directory. One scheduler owns updates. Each update flushes a temporary file
in that directory, atomically replaces the ledger, and flushes the directory.
Deployment must enforce a single owner across BEAM instances. Reserving an attempt
and attaching its process identity remain separate so a crash between the operations
leaves a record to reconcile. The store consumes proof supplied by a trusted launcher.

Introduce full durable checkpoints and an effect journal before enabling
automated external writes. Evaluate single-host SQLite with WAL when those
records need transactions across checkpoints and effects. Include migrations
and startup reconciliation. Keep phase progress outside the workspace and use
the tracker for eligibility. Recovery checks observed tracker state, approved
requirement hash and workspace revision, current permission and policy.
A changed requirement returns to intake, an inactive ticket remains parked,
and an uncertain worker lease requires proof of exit before any new writer.
Persist the outcome, checkpoint and effect intent atomically. If the engine
crashes after an external action and before acknowledgement, reconcile by
external identifier or stable marker. A destination without safe deduplication
or reliable reconciliation requires human resolution. Correlate the logical
effect across retries using its original key. For transitions without a
conditional API, record observed state before and after execution and surface
any conflict through reconciliation.

## Repository engineering checks

Attach an optional repository policy to the internal run at admission.
Pin the selected rules by content digest and require dispatch to use the
same repository scope. The existing host verifier supplies a receipt after
lease drain. Its binding includes the active attempt and candidate, so
results from another issue, policy revision or workspace revision cannot
complete validation. Required checks and criterion evidence must both pass.
Passed and blocked reports keep the underlying results and any scoped
operator waivers. Corrections clear the previous report and evidence.

The policy chooses check IDs and review guidance. It does not execute
commands. Command selection belongs to the trusted project runner, which
already owns isolated execution and the native test environment. This
keeps executable settings out of policy documents and avoids a parallel
workflow runner. The initial receipt covers one repository and uses the
existing artifact revision. Multi-repository approval and durable report
recovery belong to the checkpoint extension.

## Recoverable internal lifecycle

An admitted run with an owner and a verified source revision starts with
Understanding and Investigation. Their evidence references, the plan, and
the candidate move through the existing handoff. Independent Review leads
to a revision-bound demo. Human Review is projected only once the demo
evidence is verified.

The admission ledger writes the checkpoint and releases the matching lease
in one atomic replacement. Legacy records still decode. Checkpoint data
has its own version and size limit and stays in the scheduler's private
directory. One daemon owns that directory. A restart resumes an eligible
committed phase only after matching the workspace identity, tracker
source, authority, policy, requirements and candidate. An interrupted
attempt must first have its lease reconciled and stays parked if the
generation has no committed checkpoint.

The owner approval event pins the exact candidate base/head map, evidence
and generation. The host authenticates the owner and independently observes
the package. The approval creates a stable publication intent on the same
ledger. A publisher must reconcile remote state before any retry and
submit readback for each repository and the QA list. The readiness
observation separately verifies approvals, required checks, review
threads and the test environment. Stale heads require revalidation and
fresh approval. The workflow has no merge or deployment action.

Native check IDs resolve to operator-owned command bindings. The existing
validation lease checks the admitted candidate and runs them without
networking or credentials. Build tools can use a bounded private scratch
copy. The original workspace stays read-only. A missing command or a
nonzero exit prevents a validation receipt. This adds no second scheduler
or state store.

### Registered API and frontend pilots

Extend the existing pilot with loopback-only modes instead of adding
another scheduler. Bind enrollment to the operator's registered Jira
identity, confirmed Linear issue and fixed fixture repository. Keep
additional operator text and unverified source links on the host. Only
the known synthetic criteria, bounded planning handoff and exact
candidate reach the configured provider CLIs. Local lease work remains
separate from the provider session shown in observability.
An unclear synthetic issue uses a durable hold to bound its advisory
classification to one call per registration. An unavailable phase
provider holds the workflow before work can be dispatched.

Persist accepted payloads by content digest in the private journal
directory before committing their references. Recovery checks the digest,
run, requirements and evidence kind before using each payload. A review
correction keeps the rejected candidate and findings reference until
the next implementation produces a different candidate. The installed
fixture commands verify the candidate file digest, while host settlement
also verifies the diff and seeded base. The owner gate observes the
projected review package before accepting an approval.

## Alternatives and consequences

- **External states as phases** are enough for the first increment. Multiple
  internal steps would otherwise require extra tracker states or hidden loops.
- **A general workflow DSL or external scheduler** supports richer workflows and
  distributed recovery, with extra state owners and a broad compatibility cost.
- **Agents directly own effects** allows faster initial integration. Divergent
  identities and unvalidated retries make approval and deduplication unreliable.

The opt-in seam adds only phase metadata, validated completion and reservation
hooks where they affect dispatch. Upstream mode keeps its settings and behavior.
Maintain disabled-mode and migration compatibility fixtures. Gate activation
on tests for late events, cancellation including descendants, deadline and
stall, reload, terminal transitions, lost acknowledgement and effect replay.
A reload can change future policy decisions. Revocation also applies to active
work and pending effects.

[Local container lease](adr-0006-local-container-leases.md) ·
[Design](personal-symphony-design.md) ·
[Roadmap](personal-symphony-roadmap.md) ·
[SQLite WAL](https://sqlite.org/wal.html)
