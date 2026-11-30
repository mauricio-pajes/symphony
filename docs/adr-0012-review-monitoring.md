# ADR 0012 · Recover review corrections through the existing workflow

## Context

Code Complete already records an owner-approved candidate and the
published PR references. Review feedback can arrive later, change
between polls, or be delivered again after a restart. A tracker update
and an implementation launch cannot be committed in one remote
transaction.

## Decision

Add an opt-in trusted observer to the existing daemon. Bind every
snapshot to the published PR references and approved base/head vector.
Use GitHub actor identities and configured reviewer and bot lists.
Process current-head formal changes requested and unresolved original
review comments bound to `originalCommit`, so a surviving thread does not
become a new request after every push. Empty formal summaries require
actionable inline findings from that review. Hold partial, stale or
inaccessible observations.

Store the selected event versions and a content-addressed findings
handoff in the admission checkpoint before projecting Linear labels
and In Progress. The tracker adapter reads current state and labels,
preserves unrelated labels, applies missing effects and reads them
back. After confirming the projection and local candidate, the daemon
atomically changes the admission to ready with an Implementation
checkpoint.

The same run and PR targets continue. The correction retains the
rejected candidate and findings, clears previous validation, demo and
publication evidence, and requires a fresh owner approval after
Human Review. The existing isolated worker executes the correction.
An event version already consumed cannot reopen the same candidate.
Edited content is a new version. Hash a sorted sequence of UTF-8 keys and
values, each prefixed by its byte length and a colon. A shared Unicode
and control-character fixture verifies the Elixir/Python wire contract
without relying on JSON escape spelling.

Use the existing bounded checkpoint to retain event history. Restore
older checkpoint records with an empty review feedback field. The
observer is optional and does not alter the upstream dispatch path.

## Failure and recovery

A restart before the tracker write reloads the pending feedback.
A restart after an applied write re-observes the projection before
reopening. A replay after reopening sees an Implementation checkpoint
and cannot reopen it again. Findings edited during projection replace
the pending batch after re-observation. Withdrawn findings hold the
correction for reconciliation.

GitHub and Linear have independent read and write operations. The
adapter checks GitHub again before writing Linear, excluding previously
consumed event versions. The daemon rechecks the findings after reading
the projection and checks the local candidate at settlement. A changed
observation holds the run. This cannot retract a
tracker update already applied during a concurrent remote change.
No implementation starts from an unconfirmed projection. A remote change
after the last read is necessarily outside that observation.

## Alternatives

An independent watcher would need its own lock, run state and recovery
protocol. Keeping the observer in the daemon reuses the existing owner
and checkpoint semantics. Letting a coding agent interpret tracker
events and mutate review state would mix untrusted review text with
publication authority.

[GitHub pull request review and thread schema](https://docs.github.com/en/graphql/reference/pulls)

[Internal workflow and checkpoint decision](adr-0003-internal-workflow.md)
