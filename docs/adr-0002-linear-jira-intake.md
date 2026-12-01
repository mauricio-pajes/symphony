# ADR 0002 · Personal Linear queue and Jira requirements

- Current pilot increment · Centralized milestone projection remains proposed.
- November 26, 2026

## Context

An operator may use a personal queue alongside tickets that already have an owner and acceptance criteria in Jira. A Jira link should be sufficient to start work while preserving the original ticket and its ownership.

## Decision

Linear retains the work item identifier and execution state. The host reads Jira from the configured origin and, when set, the permitted project. Symphony builds the read endpoint from the issue key and adds the summary, criteria, visible comments, and related issue links to the description sent to the agent. The workflow continues to own phase configuration and permissions. Corporate ticket updates and evidence publication follow the configured project approval policy.

The first increment recognizes links from one configured origin. If it finds more than one ticket from that origin, it reports the ambiguity. Tickets without a matching link retain their Linear description. Repository selection in the current sample is prompt guidance. An enforced project catalog and worker boundary are proposed for internal workflow mode.

## Alternatives

- **Use Jira as the only tracker.** This combines the queue with the corporate board and requires another tracker for personal projects.
- **Copy the full description into Linear.** This reduces initial reads but duplicates requirements and requires reconciliation when Jira changes.
- **Resolve any URL in the work item.** This supports more sources. A fixed origin and constructed path give tighter control over reads and credential use.

## Consequences and verification

Each attempt can read the current ticket version. The analysis records which requirements it used. Comments and links are treated as data, and the configured credentials stay with the host. Tests verify origin, project scope, redirect handling, and preservation of the Linear identity. A pilot with an agreed scope will verify corporate approval and live accounts.

## Operator intake and decisions

Expose a separate loopback-only command endpoint behind a host-owned key
file. The CLI passes an identifier and an explicit command. Status and
approval evidence come from fresh host observations. A browser origin or
foreign network peer cannot invoke the endpoint. Maintain one scheduler
for each private profile directory.

Resolve the Jira key against the configured origin and verify the stable
issue ID and project. Before creating in Linear, verify the configured
viewer, workspace, project, team and allowed intake state. Derive the
Linear creation UUID from the destination tuple and the immutable Jira
identity. That UUID reconciles repeat commands and uncertain responses.
Read back the scoped issue before reporting success. An existing exact
Jira link can be adopted within that scope. Ambiguous or moved issues
require operator reconciliation. Store additional context locally with
the observed Jira revision and refuse silent replacement.

The intake endpoint runs with dispatch disabled for real tracker profiles.
The local recoverable fixture tests actual dispatch and binds decisions to
the current package, owner and generation. Operational project admission,
publication and consumption of QA reports require their separate adapters.

[Design](personal-symphony-design.md) · [Roadmap](personal-symphony-roadmap.md) · [Internal workflow](adr-0003-internal-workflow.md)
