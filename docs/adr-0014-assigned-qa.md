# ADR 0014 · Independent QA for externally owned changes

## Context

A reviewer may be asked to verify a ticket delivered by another engineer.
The ticket, the pull request, the deployed build, and the author's original
recording can describe different revisions. The owner QA feedback command in
[ADR 0013](adr-0013-readiness-and-qa.md) reopens implementation and is intended
for a different operation.

## Decision

Give assigned QA an explicit operator entry point. Bind the ticket, candidate
and its staging or sandbox deployment, and the original demo before planning.
Compare the requirements to the exact change, reproduce the author's cases
using the same application or API client, and add focused cases for acceptance
criteria and relevant boundaries. Reuse the existing enrolled profile router
and isolated, read-only analysis runner for the three distinct contributors.
Their outputs identify cases, review the change, and independently check
coverage. Only observations from the interactive run establish what happened.

Use the existing daemon poll and task supervisor for queued intake. Bind the
QA label by UUID in a dedicated personal Linear project and team. Match the
card's Jira link against the private request under its issue UUID before
sending context to a provider. Recheck the current card before a tracker
write. Keep one active task per queue and retry blocked prerequisites with
backoff. The generic implementation dispatcher has no authority in this mode.

Issue context and evidence are private artifacts. The original Jira ticket,
pull request, shared collections, and deployment are read-only from the
orchestration workflow. Stage or sandbox test fixtures can be exercised within
the admitted scenario. Record the environment, build, request or screen,
expected and observed behavior, and timestamp range in the cursor-visible
recording for each executed case. A failed result remains in the report.

## Interactive execution and recovery

Browser and native application control requires an authenticated interactive
desktop session or an enrolled host executor for the selected application.
Indicate when this handoff is waiting. An inaccessible application, unknown
deployed build, or unavailable fixture blocks the affected scenarios. Preserve
their status as blocked or not run. Bind evidence to the admitted candidate,
recorded build, original demo, and approved case identifiers. Do not repeat
interrupted writes automatically. Reobserve the build before accepting a
recording and flag changes during verification.

Use an operator-enrolled recorder with a pinned executable digest.
Allow a separately pinned host check to verify staging access read-only
before the reservation. Report an allowlisted blocker until the host is
ready. Keep the check outside recovery of existing reservations. Persist
the source-bound recording reservation before launching the runner. Recover
the runner's receipt by checking build identity, case coverage, video
timestamp ranges, and the local MP4 hash and format. Send the personal card
to Human Review after verifying the receipt and reobserving the current
request. A blocked or interrupted attempt remains visible under its own
card.

## Alternatives

Reusing the owner feedback path could reopen work on a candidate the reviewer
does not own. Using automated test output or the author's recording as the
reviewer's evidence would conflate existing proof with fresh execution.
Requiring a desktop session only for the interactive stage lets the other
phases retain their existing isolated execution.
