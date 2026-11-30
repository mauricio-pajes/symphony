# ADR 0014: Live repository effects and scoped provider enrollment

Date: 2026-11-30

Status: Implementing; the real repository pilot is not yet verified.

## Context

The internal workflow already persists phase transitions, drains container leases,
verifies repository-native checks and gates Human Review on private demo evidence.
The earlier live examples intentionally use fixture applications. They do not
establish that an arbitrary company repository can use the same path.

A real repository needs approved provider identities, fresh Jira requirements,
repository-specific native checks and an actual API-client recording. Adding a
second scheduler would duplicate admission, recovery and tracker ownership.

## Decision

Keep the original OTP orchestrator and the existing opt-in internal dispatcher.
Add a project effects adapter selected by `agent.internal_pilot.implementation:
project`. It supplies source observations, provider proposals and verified evidence.
The existing journal/reducer remains the only owner of phases, leases, retries and
tracker transitions. The normal upstream Codex App Server path remains the default.

An operator-owned private profile enrolls one repository, immutable base commit,
source URL, criterion IDs, instruction files, command registry and native demo
executor. Its byte revision and the hashes of referenced files bind requirements
and engineering policy. Enrollment is not discovered from ticket text. Company
configuration, source, prompts and evidence remain outside the public fork.

Provider identity probes carry no ticket data. A private registry maps hashed
account identities to explicitly authorized scopes and model capabilities. Fresh
observations are required before each phase; a changed login fails closed. Unknown
quota remains unknown. Serial account capacity describes this selected pilot lane;
it is not a global quota measurement or permission to rotate accounts automatically.

Deterministic rules assign research/planning and demo direction to Gemini,
implementation to Codex and independent review to Claude Code. Only unclear intake
consults Codex for scope classification. That consultation is claimed once per
requirements revision and retained across restarts. An incomplete claim or unresolved
product decision requires operator recovery rather than repeated model calls.

Provider processes receive bounded source snapshots in temporary directories with
no tracker credentials or source tools. Their output is data. A networkless container
applies only a bounded text patch to enrolled paths with Git metadata mounted read-only.
After that lease drains, the host independently reapplies and compares the exact patch
before committing. Native validation runs on the clean candidate in the existing
scratch validation lease. Independent review receives the full diff and actual check
output; a model's assertion cannot stand in for a check receipt.

The demo phase accepts only a bounded order of operator-approved scenarios. A trusted
native-client executor owns local environment startup, cursor recording, media checks
and idempotent private Linear upload/readback. The reviewed candidate, request links,
video digest and issue binding must still match before the reducer can enter Human
Review. Publication, reviewer notifications, Jira changes and deployment remain
outside this pilot.

Inline video review intent wraps the durable workflow checkpoint instead of replacing
it. Restart can therefore reconcile a pending description update and recover the exact
phase/evidence without launching the implementation again.

## Consequences

The change adds an opt-in adapter and external protocol rather than replacing core
components. Existing fixture modes, default scheduling and journal semantics stay in
use. It deliberately supports one explicitly selected repository pilot; broad fleet
scheduling and arbitrary account switching are separate work.

An operator must supply a reproducible native-check environment and an authenticated
native API client. Missing prerequisites block handoff. This is more setup than a
synthetic demonstration, but preserves the distinction between generated output and
verified delivery. Local evidence must state which cloud boundaries were emulated and
which behavior was exercised by the application itself.
