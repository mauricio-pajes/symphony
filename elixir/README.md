# Symphony Elixir

This directory contains the current Elixir/OTP implementation of Symphony, based on
[`SPEC.md`](../SPEC.md) at the repository root.

> [!WARNING]
> Symphony Elixir is prototype software intended for evaluation only and is presented as-is.
> We recommend implementing your own hardened version based on `SPEC.md`.

## Screenshot

![Symphony Elixir screenshot](../.github/media/elixir-screenshot.png)

## How it works

1. Polls the configured tracker for candidate work (included adapters: Linear, GitHub Issues, Jira
   Cloud, Asana, and GitLab)
2. Creates a workspace per issue
3. Launches Codex in [App Server mode](https://developers.openai.com/codex/app-server/) inside the
   workspace
4. Sends a workflow prompt to Codex
5. Keeps Codex working on the issue until the work is done

During app-server sessions, the selected tracker adapter may advertise provider-native tools. The
Linear serves `linear_graphql`, GitHub Issues serves `github_api`, Jira Cloud serves
`jira_rest`, Asana serves `asana_api`, and GitLab serves `gitlab_api`. Symphony executes those
tools with configured host-side auth and removes declared tracker-token environment variables from
the Codex child, so the agent does not need a second tracker login.

If a claimed issue moves to a terminal state (`Done`, `Closed`, `Cancelled`, or `Duplicate`),
Symphony stops the active agent for that issue and cleans up matching workspaces.

If Codex reports that operator input, approval, or MCP elicitation is required, Symphony keeps the
issue claimed and exposes it as blocked in the runtime state, JSON API, and dashboard. Blocked
entries are in memory only; restarting the orchestrator clears that blocked map, so any still-active
tracker issue can become a dispatch candidate again after restart.

## How to use it

1. Make sure your codebase is set up to work well with agents: see
   [Harness engineering](https://openai.com/index/harness-engineering/).
2. Get a new personal token in Linear via Settings → Security & access → Personal API keys, and
   set it as the `LINEAR_API_KEY` environment variable.
3. Copy this directory's `WORKFLOW.md` to your repo.
4. Optionally copy the `commit`, `push`, `pull`, `land`, and `linear` skills to your repo.
   - The `linear` skill expects Symphony's `linear_graphql` app-server tool for raw Linear GraphQL
     operations such as comment editing or upload flows.
5. Customize the copied `WORKFLOW.md` file for your project.
   - To get your project's slug, right-click the project and copy its URL. The slug is part of the
     URL.
   - When creating a workflow based on this repo, note that it depends on non-standard Linear
     issue statuses: "Rework", "Human Review", and "Merging". You can customize them in
     Team Settings → Workflow in Linear.
6. Follow the instructions below to install the required runtime dependencies and start the service.

## Prerequisites

We recommend using [mise](https://mise.jdx.dev/) to manage Elixir/Erlang versions.

```bash
mise install
mise exec -- elixir --version
```

## Run

```bash
git clone https://github.com/openai/symphony
cd symphony/elixir
mise trust
mise install
mise exec -- mix setup
mise exec -- mix build
mise exec -- ./bin/symphony ./WORKFLOW.md
```

## Burrito releases

Symphony ships self-contained executables built with
[Burrito](https://github.com/burrito-elixir/burrito). They embed Erlang/OTP, Elixir, and Symphony,
but still expect `codex`, `git`, and the selected tracker credentials on the target machine.

Supported release targets:

- `macos_arm64`
- `macos_x86_64`
- `linux_arm64`
- `linux_x86_64`

`v*` tags publish all four targets with checksums. A manual workflow run builds the same
artifacts without creating a release.

The `burrito-nightly` workflow builds each push to `main`, with no scheduled rebuilds.
After all four platform smoke tests pass, it updates the rolling
[`nightly` prerelease](https://github.com/openai/symphony/releases/tag/nightly),
including binaries and checksums. Nightly binaries use a `-nightly` version suffix;
the release notes identify the source commit. Stable releases remain unchanged.

After downloading the executable for your platform from a release:

```bash
chmod +x ./symphony-v0.0.1-macos_arm64
./symphony-v0.0.1-macos_arm64 ./WORKFLOW.md
```

## Configuration

Pass a custom workflow file path to `./bin/symphony` when starting the service:

```bash
./bin/symphony /path/to/custom/WORKFLOW.md
```

If no path is passed, Symphony defaults to `./WORKFLOW.md`.

Optional flags:

- `--logs-root` tells Symphony to write logs under a different directory (default: `./log`)
- `--port` also starts the Phoenix observability service (default: disabled)

The [terminal console](../tui/README.md) connects to the enabled observability service on loopback.
The snapshot and issue endpoints include a `provider` field when adapter activity identifies
the worker. The terminal client can also read earlier servers where this field is absent.

The `WORKFLOW.md` file uses YAML front matter for configuration, plus a Markdown body used as the
Codex session prompt.

The bundled workflow's [demo evidence rules](WORKFLOW.md#demo-evidence) cover recorded product and
API changes. Configure the project to use its real UI or its authorized native API client. Review
handoff includes the verified video and a permitted request link or sanitized cURL. A live demo
requires access to the real client, target environment, and recording tools from the execution host.

The [personal queue intake rules](WORKFLOW.md#intake-from-a-personal-linear-queue) let a Linear ticket
reference a Jira issue as its source of requirements. Configure the Linear scope, Jira access, and
authorized repositories before running this workflow. The bundled front matter still targets Symphony's
example project. For a queue scoped to one repository, set `hooks.after_create` to clone that repository.
For Jira links that can point to several repositories, start with an empty issue workspace and provide a
repository catalog in the prompt so the agent can select and clone the target after reading Jira. If
the project requires approval before publication, configure its approval hold outside the active
dispatch states.

### Personal Linear queue with Jira intake and multiple agents

Enable these settings in your own workflow. Use the actual state names from the Linear project.
Keep the human approval states out of `active_states` so they pause execution.

```yaml
tracker:
  kind: linear
  provider:
    project_slug: your-personal-project-slug
  active_states: [Todo, Planning, In Progress, Agent Review]
  terminal_states: [Done, Canceled]
agent:
  jira_intake:
    base_url: $JIRA_BASE_URL
    email: $JIRA_EMAIL
    api_token: $JIRA_API_TOKEN
  providers_by_state:
    Todo: codex
    Planning: gemini
    In Progress: codex
    Agent Review: claude
  classify_scope_states: [Todo]
codex:
  approval_policy: on-request
```

- Paste a Jira `/browse/KEY` URL in the Linear description. Symphony fetches the issue, its visible
  comments and linked issue keys from the configured Jira site with a read-only request. It adds this
  context to the agent prompt while keeping Linear as the tracker. You can set `jira_intake.project_key`
  to limit intake to one Jira project. Tickets without a matching link use their Linear description.
- A state uses its configured provider and defaults to Codex when unmapped. In `classify_scope_states`,
  Symphony runs the read-only Codex classifier when the description lacks explicit acceptance criteria
  or the ticket has `scope-unclear`. It may choose another configured provider for that attempt. After
  an agent advances Linear to a different routed phase, Symphony starts a new session in the same workspace.
- Write the completion criteria and next Linear state for each active phase in the workflow prompt.
  Codex gets Symphony's tracker tools. Claude Code and Gemini run as local CLIs and need their own
  authorized Linear connection if their phase updates the workpad or transitions the ticket. Have each
  phase record its findings or changes before advancing so the next agent can resume from the workspace
  and workpad. Set their tool permissions for the project before enabling a route.
- Install and authenticate `claude` and `agy` on the worker. `agy` uses Gemini 4 Neon High by default.
  Override `agent.claude_command`, `agent.gemini_command`, or `agent.classifier_command` with an argv
  list to pin a different model or CLI installation. Use the same streaming output format when
  overriding a command. The classifier and the extra providers currently require a local worker.
- Prefer the current standalone `agy` from the [official CLI installer](https://antigravity.google/docs/cli/tutorial/).
  If the binary is outside the worker's `PATH`, set the first entry in `agent.gemini_command` to
  its absolute path and retain the streaming arguments. Use that binary's `models` command and
  verify its effective account before enabling the route.

The [Personal Symphony design](../docs/personal-symphony-design.md) describes the proposed internal
workflow, centralized effects and terminal client. This example documents the current tracker-driven
routing mode.

Set `agent.tracker_tools_enabled: false` when trusted host hooks own tracker
effects. Codex receives no tracker tool, and Symphony rejects its tracker
tool calls. Scheduler reads and credential stripping still work.

Use `hooks.after_success` to validate a completed agent's handoff before
publishing it. This hook runs in the workspace after the provider returns
success. A nonzero exit or timeout fails the attempt and follows normal retry
handling. The existing `hooks.after_run` still runs for cleanup regardless of
the outcome. The hook is responsible for validating the requested handoff and
making its effects safe to retry. A retry includes the provider attempt while
the issue is still eligible. See [the review gate ADR](../docs/adr-0011-private-demo-review-gate.md)
for the private upload and inline video protocol.

### Synthetic Linear-to-Human-Review pilot

Use a separate workflow and workspace root for a single synthetic test issue.
Start the daemon with the exact issue and review-state UUIDs, a trusted local
Docker socket, a pinned image and a private state directory outside the
workspace root. Both directories must exist, and the state directory must be
private. Run one daemon per state directory. Changes to the pilot scope require
a restart and settlement of any unresolved lease under the original scope.

```yaml
tracker:
  kind: linear
  api_key: $LINEAR_API_KEY
  project_slug: your-personal-test-project-slug
  active_states: [Todo]
  terminal_states: [Done, Canceled]
workspace:
  root: /absolute/path/to/pilot/workspaces
agent:
  internal_pilot:
    issue_id: "<Linear test issue UUID>"
    human_review_state_id: "<Human Review state UUID on the same team>"
    state_directory: /absolute/path/to/pilot/state
    docker_socket: /absolute/path/to/docker.sock
    image: "sha256:<local BusyBox image ID>"
```

Set the test issue description to the single line
`https://jira.fixture.test/browse/PILOT-1` and put it in Todo or To Do.
The pilot also accepts the Markdown form that Linear returns for that URL.
Start the daemon with this separate `WORKFLOW.md` as described in [Run](#run).
The host will confirm project and team scope and resolve the Jira link with
the local fixture. It verifies a synthetic response file after isolated
planning, implementation, validation and review. The workers exercise selected
profile names using fixture commands. The Linear credential stays on the host.
The host records the review intent before sending one transition, then confirms
the result with a fresh read. If the transition result is unknown, later polls
recover only by observation.

Use an authenticated Linear test project for a real ticket. To reproduce the
fully local run with a simulated Linear GraphQL server, run from `elixir/`:

```bash
docker pull docker.io/library/busybox:1.37
mix build
python3 test/support/internal_linear_pilot.py \
  --socket /absolute/path/to/docker.sock \
  --image "$(docker image inspect busybox:1.37 --format '{{.Id}}')"
```

The fixture checks the daemon's HTTP API, observes the simulated Linear
transition, and verifies no duplicate transition after restart. It also
exercises a lost response before and after the update, a changed ticket,
and daemon recovery with an attached worker. Its Codex case substitutes
a local CLI stub, checks that the tracker credential stays off the provider
process, and compares the inline Linear diff with the Git working tree.
See the [pilot integration ADR](../docs/adr-0007-synthetic-linear-pilot.md).

#### Authenticated Codex pilot

For the version-label test, add `implementation: codex` under
`agent.internal_pilot` and use `https://jira.fixture.test/browse/PILOT-2`
as the Linear test issue description. Start with a fresh issue UUID and
private pilot directories. The host needs Git and a `codex` CLI on `PATH`
with an existing login. Symphony initializes a local Git repository for
the test and keeps the resulting diff in its pilot workspace.

Codex receives the synthetic requirements, baseline and fixed checks in a
tool-disabled session. The offline worker applies the bounded proposal and
runs the four checks against the resulting working tree. The daemon checks
the diff across the implementation and validation phases. On success it
adds the inline diff, its SHA-256 and test results to the ticket in the same
Linear update that moves it to Human Review. Use the [Codex pilot ADR](../docs/adr-0008-personal-codex-pilot.md)
for the execution boundary and restart behavior.

#### Authenticated multi-agent pilot

Set `implementation: multi_agent` under `agent.internal_pilot` and put
`https://jira.fixture.test/browse/PILOT-3` on a fresh scoped Linear test
issue. Use the same private Docker and workspace configuration. This mode
needs authenticated `agy`, `codex` and `claude` CLIs on the daemon's `PATH`.

Gemini 4 Neon Low produces a structured plan for the simulated requirements.
Codex receives the plan with the requirements and test fixture and proposes
the change. After offline validation, Claude Code reviews a snapshot of the
exact diff. The daemon only projects Human Review after approval and a
post-review check of that revision. The one Linear update includes the
plan, review, diff and four test results. Changes requested by Claude park
the pilot in Todo for inspection.

The local integration fixture verifies the handoffs and both review verdicts
using CLI stubs. See the [multi-agent pilot ADR](../docs/adr-0009-personal-multi-agent-pilot.md)
for the provider boundary and the verified live run.

#### Stockroom API and Bruno pilot

Use `https://jira.fixture.test/browse/PILOT-4` as the description of a fresh,
scoped Linear test issue. The daemon seeds a standalone [Stockroom inventory
project](priv/pilot/inventory/README.md) and adds a GET availability contract
while preserving the catalog. Use the same three authenticated provider CLIs.
Configure `agent.internal_pilot` as in the previous example, with these changes:

```yaml
agent:
  internal_pilot:
    implementation: api_demo
    image: "sha256:<local Python 3.12 Alpine image ID>"
    demo_runner: /absolute/path/to/elixir/test/support/bruno_demo/run.py
```

The optional desktop executor requires macOS 15 or later on Apple Silicon,
Bruno open in an English-language window, existing Accessibility and Screen
Recording access, Xcode command-line tools, Git, Python 3.9 or later and
FFmpeg. The sample uploader reads the previously configured
`symphony-linear-personal-pilot` Keychain entry. Keep the Bruno window free
while the daemon runs the demo. The local API binds only to port 8767 on
loopback. The executor stores verified MP4s in `~/Downloads/Symphony-Stockroom-qa-evidence/`.

After Claude approves the diff, Gemini chooses the order and focus of two
short Bruno recordings. The executor verifies the real HTTP results and the
captured status and body, uploads the clips privately, and returns links
bound to the reviewed diff. Linear receives both videos, cURL commands,
the checked test results and the review in the Human Review update. Failed
recording or upload leaves the scoped ticket in Todo for inspection.

For a local regression run, add `--api-image <local Python image ID>` to
the fixture command above. The regression suite uses desktop stubs and
checks the demonstration gate without touching Bruno or uploading anything.
See the [Stockroom demo ADR](../docs/adr-0010-stockroom-api-demo.md).

#### Continuous Stockroom queue

Use `implementation: queue` in this pilot's `agent.internal_pilot` settings,
omit `issue_id`, and pin the same project and Human Review state. Configure
`demo_runner` with the Bruno executor and set `frontend_runner` to a trusted
absolute launcher for `test/support/frontend_demo/run.py`. That executor
uses Node.js, Playwright with its video dependency, Chrome, Python and
FFmpeg. It records headless Chrome and draws one white, dark-outlined
arrow at the browser's pointer events. It reuses the private Linear asset uploader. The launcher can set
`NODE_PATH` to the directory containing its installed `playwright` package.
Set `queue_since` to an ISO 8601 timestamp when enabling an existing sandbox
if older tickets should be kept out of the initial run.
Set `in_progress_state_id` to the team's In Progress state UUID to show
claimed tickets on the board. Linear must report that state as started
and on the same team as Human Review.

The daemon selects one eligible ticket at a time from the project's Todo
state. Use exactly one simulated Jira link in the issue description:

| Fixture | Work item | Demo client |
| --- | --- | --- |
| `https://jira.fixture.test/browse/PILOT-4` | Inventory availability endpoint | Native Bruno, with cURL in Linear |
| `https://jira.fixture.test/browse/PILOT-5` | In-stock catalog filter | Browser walkthrough |
| `https://jira.fixture.test/browse/PILOT-6` | Catalog sort by lowest availability | Browser walkthrough |

Launch the daemon with a loopback observability port and point the [TUI](../tui/README.md)
at that same address with `-url`. The daemon keeps polling when the TUI is
closed. When `in_progress_state_id` is configured, the daemon reserves the
issue and confirms the In Progress transition before planning starts.
An uncertain transition is observed for up to twenty seconds without a
second write. Without the setting, the queue stays in Todo during work.
In both cases, Human Review receives the approved diff and demo evidence.
The TUI shows the active provider, scheduled retries and recent outcomes.
Retryable provider errors get two attempts on the same phase after short
delays. The daemon
checks the current issue source and the lease-free workspace before
restarting the provider. Bruno retries request preparation once before
capture. After an uncertain Human Review write, the daemon polls for
matching evidence without repeating the write. Unresolved Docker leases
must drain before new work starts after a restart. Recorded tickets
stay out of new admission.

See the [continuous queue ADR](../docs/adr-0011-continuous-stockroom-queue.md).

### Isolated internal phase fixture

The opt-in test routes a synthetic item through planning, implementation,
validation and independent review while the same issue claim remains active.
It binds each selected phase to a durable reservation, runs a shell command
in an isolated local Docker container, and parks the item at Human Review.
It also demonstrates a surviving container descendant after the worker
BEAM exits and verifies recovery before the workspace can be reused.
A separate case recovers a stopped container after a lost create
acknowledgement. The worker's final stdout line must be a versioned JSON
proposal such as `{"version":1,"status":"succeeded"}`. The host checks the
lease and outcome before applying its independent verification.

Run from `elixir/` with a trusted local Linux Docker Engine. Set its Unix
socket path and the ID of an installed BusyBox image.

```bash
docker pull docker.io/library/busybox:1.37
export SYMPHONY_TEST_DOCKER_SOCKET=/path/to/docker.sock
export SYMPHONY_TEST_DOCKER_IMAGE="$(docker image inspect busybox:1.37 --format '{{.Id}}')"
SYMPHONY_RUN_CONTAINER_TESTS=1 mix test test/symphony_elixir/internal_container_worker_test.exs
```

The fixture uses temporary workspace and journal directories. The container
worker uses an existing image with no implicit volumes. The daemon's
regular tracker dispatch remains in use for normal workflows. See the
[local container lease ADR](../docs/adr-0006-local-container-leases.md).

### Repository engineering checks

An internal run can pin a versioned engineering policy for one admitted
repository. The synthetic pilot uses this gate with its existing offline
checks. A successful worker outcome still needs a host validation receipt.
Missing or failed required checks park the run before independent review
or Human Review. The handoff carries applicable advisory items and the
observed results.

An operator-owned JSON catalog uses exact repository keys and normalized
repository-relative path prefixes. An empty path list applies everywhere.
An empty check list makes a rule advisory.

```json
{
  "version": "v1",
  "repositories": {
    "example/store": [
      {
        "id": "quote-contract",
        "paths": ["src/quotes"],
        "checks": ["quote-regression"],
        "guidance": "Exercise the standard and discounted quote paths."
      }
    ]
  }
}
```

The host uses `EngineeringPolicy.load/2` and `required_checks/2` to
select the policy and list the named verifiers for observed changed paths.
The host maps check IDs to vetted producers and collects their results
on the admitted candidate. Carry both paths of a rename when determining
scope. The receipt binds check references and operator waivers to the
active attempt, repository, requirements, policy and artifact. Keep the
catalog, log references, and waiver authority outside agent-controlled
workspaces. Settlement verifies the receipt after the container drains.

For additional repositories, admission and native verifier bindings
belong to the project integration. See the
[internal workflow ADR](../docs/adr-0003-internal-workflow.md#repository-engineering-checks).

### Recoverable engineering lifecycle

The optional lifecycle adds Understanding, Investigation, and a verified
demo to the existing phases. It stores accepted handoffs in the admission
ledger and requires a distinct, authenticated owner decision for Code
Complete. The host observes publication and readiness separately.

To exercise checkpoint recovery with simulated Linear, run the local
pilot script from the [fixture setup](#isolated-internal-phase-fixture).
Its recoverable mode stops the daemon between Investigation and Planning,
starts a new daemon on the same ledger, and reaches Human Review without
repeating the recorded phases. The direct WORKFLOW option is
`agent.internal_pilot.implementation: recoverable_fixture` and requires a
loopback tracker endpoint.

Project adapters pass a trusted `native_validation` registry with an
immutable image ID, exact repository, command lists by check ID, and
verified changed paths. The validation lease takes base and head from the
admitted artifact, verifies the checkout, and runs the required commands.
Set `scratch` when the test tools need a writable copy. Base and head
are exposed as `SYMPHONY_NATIVE_BASE` and `SYMPHONY_NATIVE_HEAD` in Git
mode. The image supplies dependencies and local test services.
Read the [lifecycle and recovery decision](../docs/adr-0003-internal-workflow.md#recoverable-internal-lifecycle)
for the checkpoint and host adapter contract.

### Codex operator CLI

The opt-in operator endpoint lets a trusted Codex session register a Jira
reference, read its Linear status, and submit a decision for a displayed
review package. It accepts a private file-backed key on the loopback
listener. The daemon resolves authority and reads the current package
before applying a decision.

```bash
bin/symphony operator --port 4181 --token-file /private/operator.key register WORK-123
bin/symphony operator --port 4181 --token-file /private/operator.key status LINEAR_UUID
bin/symphony operator --port 4181 --token-file /private/operator.key approve LINEAR_UUID PACKAGE
bin/symphony operator --port 4181 --token-file /private/operator.key qa LINEAR_UUID PACKAGE --body-file /private/qa.md
```

Use the UUID from registration and the package shown by status. Only run
approve after the user expressly approves that package. Use a Jira key or
an exact URL from the configured Jira origin. Optional `--body-file`
content on register stays in the host's private directory alongside the
key. It can include further instructions and source links. Source content
retrieval and QA execution belong to the project adapter.

Configure `agent.operator` in a dedicated workflow with `token_file`,
`jira_project_id`, `viewer_id`, `workspace_id`, `team_id`, `project_id`
and `state_id`. Use UUIDs for the Linear identities and the immutable
Jira project ID for `jira_project_id`. The existing `agent.jira_intake`
resolves the authorized Jira origin and project key. Use environment
references for service credentials, and keep the operator key in a
private directory with mode 0700 and a regular key file with mode 0600.
The key contains 32 random bytes encoded as 64 lowercase hex characters.
Set `server.host: 127.0.0.1` and a local port. Restart after enabling the
operator profile.

A real Linear profile runs in intake-only mode with a non-active Backlog
or Triage state. A recoverable synthetic pilot on loopback also exercises
the decision path. After the user's approval, that path records the intent
for Code Complete. QA feedback is saved for the same package and pauses
progress through later approval or readiness gates until reconciled.
Real project admission, publication and QA execution require their own
trusted adapters.

Run `test/support/operator_pilot.py` with the same binary, socket and image
arguments as the [synthetic fixture](#isolated-internal-phase-fixture) to
exercise registration, readback, approvals and QA on a loopback tracker.

### Registered multi-agent engineering pilot

Run from the Elixir directory with Docker and a local Python Alpine image.
The harness registers a synthetic Jira issue and drives the built daemon
against a loopback Linear GraphQL service.

```bash
mix build
python3 test/support/engineering_pilot.py \
  --socket /path/to/docker.sock \
  --image "$(docker image inspect python:3.12-alpine --format '{{.Id}}')"
```

The harness covers the API path, a frontend correction after Claude Code
requests changes, a tampered plan, an unavailable provider, and unclear
Jira scope. It uses deterministic provider and demo executables.
Add `--real-providers --scenario api` to run
the authenticated Gemini, Codex and Claude Code CLIs with synthetic
inputs. This option still simulates demo recording and delivery.

To configure the same modes in a dedicated loopback workflow, set
`agent.internal_pilot.implementation` to `engineering_api` for `PILOT-4`
or `engineering_ui` for `PILOT-5`. Set the scoped issue UUID,
`in_progress_state_id`, and the applicable absolute `demo_runner` or
`frontend_runner` path. Use the matching operator profile. Each run is
bound to one registered issue and one seeded repository.

The additional `engineering_scope` mode binds `PILOT-7` and needs no demo
runner. When the fixture lacks the acceptance criteria needed to proceed,
Symphony records a hold and asks Codex for one advisory assessment. A
restart retains the hold while the requirements still need clarification.

Symphony rechecks the registration and records understanding and
investigation privately before planning. Extra operator context stays on
the host. External links in that context are tracked as unverified. The
fixture criteria are explicit, so the workflow calls Gemini for planning,
Codex once per implementation attempt and Claude Code for independent
review. Native checks run against the candidate file in a read-only
container. A review correction returns the findings to the next Codex
attempt and revalidates the changed candidate before review.

The checkpoint references the accepted plan, research, review and demo
records. At a committed phase boundary, a restart checks those records
and the source and candidate before resuming. Human Review includes the
exact diff, completed checks and the verified demo references. The
operator approval checks the same evidence again before recording Code
Complete. Real project admission, cross-repository execution, and
publication remain features of their respective project adapters.

### Native video in the continuous queue

Set `agent.internal_pilot.inline_demos: true` in a Stockroom queue that has
`in_progress_state_id` configured. The existing demo runner supplies verified
private MP4 references for the exact candidate. Symphony embeds those
references in the issue description and observes the normalized editor text
while the issue remains In Progress. It then moves the issue to Human Review
with a state-only update. The admission ledger retains the projection and
can reconcile it after a restart without rerunning the recorder.

Run the restart scenario with Docker and the loopback tracker:

```bash
python3 test/support/internal_linear_pilot.py --case queue-inline-restart \
  --socket /path/to/docker.sock --image "$BUSYBOX_IMAGE_ID" --api-image "$PYTHON_IMAGE_ID"
```

### Approved review publication

After operator approval, the recoverable pilot can invoke a trusted host
executable at the optional absolute `agent.internal_pilot.publication_runner`
path. The daemon reads the current review package again and passes the
approved issue, source revision and repository base/head pairs to the runner
over stdin. The runner resolves the PRs, reviewers and Jira QA cases from
host-owned configuration. Agents and issue content have no access to this
configuration.

The runner supports `observe_pull`, `mark_ready`, `request_reviews`,
`observe_qa` and `write_qa`. Each response uses
`{"type":"publication","result":{...}}`. The daemon requests only
missing reviewers and confirms remote states after each mutation. Before
attempting the Jira comment, it durably claims that write once. On restart,
a verified comment completes the pending intent. If Jira still cannot
confirm an attempted write, the operator must reconcile it before another
comment can be considered.

`support/code_complete.py` is the reference GitHub and Jira Cloud adapter
for a trusted project with actual Git commits. Invoke it with an owner-private
JSON manifest path from the configured executable. The manifest declares
`linear_issue_id`, `source_revision`, `github.viewer` and
`github.repositories` keyed by owner/repo with the PR node `id`, `number`
and `reviewers`.
The `jira` entry declares `origin`, `issue_id`, `project_id`, `account_id`,
`email`, `token_file` and `cases`. Each case should describe the test step,
expected result and relevant URL or reproduction command. The adapter
requires real Git commit IDs and separate permission for both services.
The loopback operator pilot uses synthetic heads and a fixture runner.

Run `test/support/publication_pilot.py` with the local Docker socket and
BusyBox image ID to exercise the approval, remote readback and restart in
the built daemon. A stale remote head stops publication. Merge and deployment
stay under manual control.

### Review monitoring and corrections

The engineering API and UI operator pilots accept an optional absolute
`agent.internal_pilot.review_runner` path. After verified publication,
the daemon polls the trusted runner at five-second intervals, backing off
to at most sixty seconds after unconfirmed observations. A response
must contain the complete review snapshot for every published PR and the
approved base/head vector.

The runner supports `observe_reviews`, `project_review_changes` and
`observe_review_projection` over the existing host runner protocol.
`support/review_monitor.py` is the reference adapter. It uses the same
private manifest as `support/code_complete.py`, adding a `review_monitor`
object with configured `bots` and a `linear` object. The Linear settings
declare `token_file`, `viewer_id`, `workspace_id`, `project_id`,
`team_id`, `human_review_state_id`, `in_progress_state_id`,
`ai_label_id` and `human_label_id`. The two label IDs must resolve to
AI Changes Requested and Human Changes Requested in the configured team
or workspace. These identifiers and credentials stay in private host
configuration.

The GitHub adapter reads the latest formal reviewer decisions and
unresolved, current-head review comments from the configured reviewers
and bots. Resolved, outdated, minimized, draft and reply comments are
excluded. Partial results, unavailable services and changed PR heads
prevent a correction from starting. An edited finding has a different
content version. Empty formal summaries use their own actionable inline
comments; missing findings hold the run. Inline comments are bound to
their original commit. An unresolved thread from an earlier head requires
reconciliation and does not automatically trigger another write.
Duplicate deliveries of the same version cannot reopen the run twice.

The daemon stores the findings and their source binding before asking
the runner to apply the labels and In Progress state. Once the host
confirms that projection and rechecks the current findings, it atomically
reopens the existing run at Implementation. The implementation handoff includes the rejected diff
and the findings. Validation, independent review and demo run again.
The previous approval and publication intent are cleared, and the new
Human Review package requires another explicit owner approval.

Recovery re-observes both GitHub and Linear. Consumed versions in the
`seen_events` context cannot block a later batch on an unchanged repository.
A lost acknowledgement can reuse the confirmed projection. If findings change before the projection
completes, the pending batch is refreshed. If they are withdrawn, the
correction stays held for reconciliation. At most 64 processed event
versions fit in the bounded checkpoint history. A batch is limited to
32 new findings of at most 4096 bytes each. Larger or incomplete review
data holds the run for reconciliation rather than dropping findings.
Correction labels remain until an authorized readiness step verifies
resolution or supersession; this observer does not resolve GitHub threads.

```bash
python3 test/support/engineering_pilot.py --monitor \
  --socket /path/to/docker.sock --image "$PYTHON_IMAGE_ID"
python3 test/support/review_monitor_test.py
```

The daemon fixture uses simulated provider, tracker and GitHub responses.
It covers a review correction, a restart after an applied tracker write
and a fresh revision-bound Human Review. Enable the monitor on a real
project after binding its execution adapter and authorized service
profiles.

### Ready for Test and QA recovery

Engineering pilots can opt into `agent.internal_pilot.readiness_runner`
and `ready_for_test_state_id` alongside the publication and review runners.
The daemon stages the readiness evidence in its existing checkpoint before
projecting Ready for Test. The trusted adapter rechecks the gates, removes
only the configured AI/Human Changes Requested labels, updates Linear and
reads back the state and labels. A final gate observation and local candidate
check precede checkpoint confirmation. Unrelated labels are preserved.

`support/readiness.py` is the reference GitHub/Jira/Linear adapter. It adds
the following private settings to the publication/review profile:

- `github.repositories[repo].base_branch`: the exact approved PR base branch.
- `readiness.repositories[repo].branches[branch].minimum_approvals`:
  the minimum number of approvals from the configured human reviewer pool.
  Optional `required_reviewers` in that branch policy names mandatory
  reviewers from the pool. The PR author, bots and earlier-head approvals
  cannot satisfy this gate. Requesting a review does not count as approval.
- `readiness.repositories[repo].branches[branch].checks`: required checks,
  each with a `name` and trusted `app_id`, or a legacy status `creator`.
- `readiness.repositories[repo].branches[branch].environment`: the expected
  deployment `name`, exact `url` and allowed deployment/status `actors`.
- `readiness.linear.ready_for_test_state_id`: a Ready for Test state in the
  same team, with Linear's `started` type.

Classic branch protection and active repository/organization rules can
strengthen the configured approval and check requirements. An unconfigured
required check, ambiguous result or unreadable rule holds the run. All
review threads must be resolved, including threads on older commits.
Checks must pass for the approved head and trusted source. Changes to
`.github/workflows` prevent this adapter from certifying its own checks.
Such changes require a separate trusted CI validation policy.

The GitHub deployment adapter inspects the latest deployment in the target
environment without filtering out other SHAs. Its latest status must be
successful, match the exact candidate and URL, and come from a configured
actor. An older successful deployment cannot mask a newer deployment of
another candidate. Projects with different deployment provenance need a
trusted project adapter with equivalent revision evidence. The observer
does not create deployments. The Jira QA List must match the current
publication intent and its previously observed receipt.

The host protocol adds `observe_readiness`, `project_ready`,
`observe_ready_projection`, `withdraw_ready` and `observe_withdrawal`.
Readiness observations use a thirty-second idle cadence. Projection and QA
steps use the existing five-second cadence; failed observations back off
to at most sixty seconds. These checks do not use model tokens.

Ready for Test continues to be observed. A confirmed regressed gate
stages withdrawal, returns the issue to Human Review, and clears the local
readiness intent after readback. This does not authorize a code change.
A later valid observation can stage readiness again. A transient access
failure records an unconfirmed observation and backs off, retaining the
last confirmed tracker state rather than repeatedly moving the issue.
Remote systems cannot
be read and written atomically; drift is detected at the next observation.

Submit a reproducible QA report through the authenticated operator endpoint:

```bash
symphony operator --port PORT --token-file /private/operator-key \
  qa LINEAR_UUID CURRENT_PACKAGE --body-file /private/qa-report.md
```

The report is bound to the authenticated owner, run generation, requirements
and candidate. Repeating the same report against that package is idempotent.
The daemon persists a findings handoff before requesting In Progress through
`project_qa_changes` and verifying `observe_qa_projection`. It then atomically
resumes Implementation in the same run and retains the rejected diff and
QA provenance. Pending PR findings join the QA handoff. Native validation,
independent review and demo run again, and the new package requires another
owner approval. An older package cannot reopen the corrected run.
A QA report arriving during Code Complete interrupts the host publication
task at the next poll and takes priority over publication completion.
Already applied remote effects cannot be undone by cancellation; the report
still prevents readiness confirmation and requires a corrected package.

The runner executes outside the issue workspace in the existing private
scratch directory with the host environment allowlist. Keep the wrapper,
adapter and policy outside agent-writable paths. Restore verifies the
content-addressed readiness and QA evidence before performing effects.
Merge, deployment and Done remain manual.

```bash
python3 test/support/readiness_test.py
python3 test/support/engineering_pilot.py --readiness \
  --socket /path/to/docker.sock --image "$PYTHON_IMAGE_ID"
python3 test/support/engineering_pilot.py --qa-publication \
  --socket /path/to/docker.sock --image "$PYTHON_IMAGE_ID"
```

The integration harness uses real daemon processes and isolated workers,
with synthetic tracker, provider, PR, check and environment responses. It
tests missing gates, lost acknowledgements at Ready for Test and QA,
restart recovery, readiness withdrawal and renewed Human Review.

### Assigned QA

Use a dedicated Linear project when you are reviewing another engineer's
delivery. Register a card in Todo with the `qa` label and put the Jira URL on
the first line. Save the private request in the card UUID's workspace as
`request.json`. Symphony claims one tagged card on its existing poll,
confirms In Progress in Linear, and assigns diff analysis, scenario
planning, and the independent coverage audit to the three enrolled agents.
See [ADR 0014](../docs/adr-0014-assigned-qa.md).

```yaml
tracker:
  kind: linear
  project_slug: your-qa-project-slug
  active_states: [Todo, In Progress]
  terminal_states: [Human Review, Done, Canceled, Duplicate]
agent:
  assigned_qa:
    team_id: team-uuid
    label_id: qa-label-uuid
    in_progress_state_id: in-progress-state-uuid
    human_review_state_id: human-review-state-uuid
    recorder:
      path: /absolute/private/interactive-qa-runner
      sha256: sha256-of-the-runner
      preflight:
        path: /absolute/private/qa-recorder-preflight
        sha256: sha256-of-the-preflight
server:
  host: 127.0.0.1
```

Run one daemon per QA project, with its own private workspace root and
local port. Start it again to apply a change to the queue scope or
recorder. A blocked card retains its explanation in Linear. An absent
recorder leaves the prepared card waiting for an interactive session.

The enrolled recorder runs in a private scratch directory. It receives the
workspace path as its only argument and the bound plan as JSON on stdin.
It should reproduce the cases in the original application or collection
and save `assigned-qa.mp4` and an atomically written, mode `0600`
`assigned-qa-receipt.json` at the workspace root. The receipt includes
`source_revision`, `build_before`, `build_after`, `cursor_visible`,
`video_sha256`, `video_url`, `attachment_id` and `cases`. Each case records the exact `criterion`,
`outcome` (passed or failed), `observed`, `start_ms` and `end_ms`.
The recorder writes the receipt after uploading the private video to Linear,
verifying that the stored asset matches the local video, and attaching that
asset to the QA card. The daemon checks the local MP4 with `ffprobe`, requires
evidence for each criterion, and reads back the attachment on the same card
before moving it to Human Review. It preserves failures in the result for
human review.

The recorder needs an authenticated client session and the intended test
fixtures. The daemon reserves the recording before invoking it. A restart
can recover an existing valid receipt. An interrupted recording without
a valid receipt waits for inspection of the fixture and any partial
effects before another attempt.

The optional, separately pinned `recorder.preflight` runs before the
recording reservation. It receives the workspace path and a JSON object
with the source revision, ticket, candidate, deployment and environment
through the recorder's input interface, with a 30-second deadline.
The trusted host program checks access read-only and emits a single line
such as `{"type":"project","result":{"status":"ready"}}`. Supported blocker
statuses are `vpn_unavailable`, `session_missing`, `credential_missing`,
`credential_rejected`, `environment_mismatch`, and `executor_unavailable`.
Report a blocker with exit status zero to distinguish it from an invalid
probe. Symphony reports fixed text for each status and discards arbitrary
diagnostics. An existing reservation takes precedence over preflight
so an earlier attempt is reconciled without repeating its actions.

Use the host's approved credential store. Resolve the expected account,
workspace and staging environment, then make a read-only request that
requires the intended credential. Keep tokens, browser state and raw
responses out of the plan, probe output and recorded window. For a
browser recorder, preflight should run from the same host and against
the same browser profile or isolated context the recorder will use.
Use an isolated browser for page capture. If the video requires a native
OS cursor, use a dedicated desktop session on the recording host.

For Hoppscotch page recordings, `support/hoppscotch_browser.cjs` provides a
background Chrome runner. It renders the same white pointer as the
Stockroom walkthrough at the position of real Playwright mouse events.
Give the runner a private JSON file containing the Hoppscotch `url`, the
absolute path to the installed `playwright` module and the filename
`scenario` of an operator-owned CommonJS module in the same directory.
Set `channel` to `chromium` to use Playwright's managed browser. It defaults
to the system Chrome executable.
The directory and files use modes `0700` and `0600` respectively. Use a
separate directory for each account or environment. Its dedicated
`chrome` directory persists the normal browser session across runs.

Run the script with `check CONFIG` before reserving a QA attempt. The
scenario's `check(page)` confirms the signed-in account, workspace and
environment and performs a read-only credential check. It returns
`ready` or a blocker status. `enroll CONFIG` opens the dedicated browser
for normal sign-in and is an explicit operator action. Keep endpoint
secrets in the credential store or the client's private environment.

A trusted recorder can call `record CONFIG ABSOLUTE_OUTPUT.webm`.
Its scenario's `record(page, { pointAt, click })` performs and validates
the approved steps in the actual client. Reject an unexpected response,
page or fixture. Verify the finished take and publish it through the
existing recorder contract above. The browser runner does not publish
media itself. Bind the private scenario and its expected fixture to the
pinned host launcher. Keep setup, authentication widgets and sensitive
responses out of the evidence.

Use the on-demand commands below for private preparation and profile
diagnostics.

```bash
./bin/symphony assigned-qa check /absolute/private/WORKFLOW.md /absolute/private/request.json
./bin/symphony assigned-qa prepare /absolute/private/WORKFLOW.md /absolute/private/request.json
```

Use a dedicated private workflow with a `memory` tracker and a private QA
workspace root. A run directory under that root holds `assigned-qa-plan.json`
and provider audit records. Give the JSON file mode `0600` and its directory
and the run directory mode `0700`. The request contains these fields:

| Field | Contents |
| --- | --- |
| `workspace` | Absolute path to the run directory |
| `enrollment` | Absolute path to the private provider registry |
| `runner` | Absolute path to an operator-owned executable that invokes `support/project_repository.py "$@"` |
| `scope` | The enrolled `project`, `repositories`, and `data_class` |
| `source` | `ticket`, `candidate`, `deployed_build`, `deployment_evidence`, `environment`, `original_demo`, `demo_observations`, `diff`, and an array of `criteria` |

Record the actual build provenance and observed demo resources in the
snapshot. Keep credentials, tokens, and customer records out of these inputs.
`check` probes identity and scope without sending the source snapshot to a
model. `prepare` also checks identities immediately before each model call.
The command accepts local, test, sandbox, and staging environments.

The on-demand planning command produces an `awaiting_recording` packet.
The daemon uses the same packet when the tagged queue is enabled.

### Minimal workflow example

Minimal example:

```md
---
tracker:
  kind: linear
  provider:
    project_slug: "..."
workspace:
  root: ~/code/workspaces
hooks:
  after_create: |
    git clone git@github.com:your-org/your-repo.git .
agent:
  max_concurrent_agents: 10
  max_turns: 20
codex:
  command: codex app-server
---

You are working on an issue from the configured tracker {{ issue.identifier }}.

Title: {{ issue.title }} Body: {{ issue.description }}
```

Notes:

- If a value is missing, defaults are used.
- `tracker.kind` selects an adapter. Adapter-owned endpoint, scope, and auth settings belong under
  `tracker.provider`; the current Linear adapter still accepts the older flat `endpoint`,
  `api_key`, `project_slug`, and `assignee` aliases for compatibility.
- `tracker.required_labels` is optional. When set, an issue must have every
  configured label to dispatch or continue running. Label matching ignores
  case and surrounding whitespace. A blank configured label matches no issue.
- Safer Codex defaults are used when policy fields are omitted:
  - `codex.approval_policy` defaults to `{"reject":{"sandbox_approval":true,"rules":true,"mcp_elicitations":true}}`
  - `codex.thread_sandbox` defaults to `workspace-write`
  - `codex.turn_sandbox_policy` defaults to a `workspaceWrite` policy rooted at the current issue workspace
- `codex.turn_timeout_ms` is the maximum silence interval while a turn is streaming. Each
  app-server update resets it; it is not a total turn runtime cap.
- Supported `codex.approval_policy` values depend on the installed Codex App Server. Codex CLI
  0.170.0 accepts `on-request` and the object-form `granular` policy. It rejects the older
  `reject` object used by the bundled defaults. Use `on-request` in the personal workflow above
  to let Symphony surface requests for approval as blockers.
- Supported `codex.thread_sandbox` values: `read-only`, `workspace-write`, `danger-full-access`.
- When `codex.turn_sandbox_policy` is set explicitly, Symphony passes the map through to Codex
  unchanged. Compatibility then depends on the targeted Codex app-server version rather than local
  Symphony validation.
- Workflows that run package managers or other commands that resolve external hosts should set
  `networkAccess: true` in `codex.turn_sandbox_policy`; otherwise DNS/network access may be denied
  by the Codex turn sandbox.
- `agent.max_turns` caps how many back-to-back Codex turns Symphony will run in a single agent
  invocation when a turn completes normally but the issue is still in an active state. Default: `20`.
- If the Markdown body is blank, Symphony uses a default prompt template that includes the issue
  identifier, title, and body.
- Routed headless providers use `codex.turn_timeout_ms` as the silence interval and default
  elapsed-time cap. Set `agent.headless_max_duration_ms` to configure the elapsed limit separately.
  Classifier invocations retain a cap of at most one minute.
- Use `hooks.after_create` to bootstrap a fresh workspace. For a Git-backed repo, you can run
  `git clone ... .` there, along with any other setup commands you need.
- If a hook needs `mise exec` inside a freshly cloned workspace, trust the repo config and fetch
  the project dependencies in `hooks.after_create` before invoking `mise` later from other hooks.
- For the Linear adapter, `tracker.provider.api_key` reads from `LINEAR_API_KEY` when unset or
  when value is `$LINEAR_API_KEY`. The legacy flat `tracker.api_key` alias behaves the same way.
- Do not put a literal tracker token in a repo-owned `WORKFLOW.md` if Codex can read that
  workspace. Use `$VAR`/host-side secret references so Symphony can keep the token out of the
  child environment.
- For path values, `~` is expanded to the home directory.
- For env-backed path values, use `$VAR`. `workspace.root` resolves `$VAR` before path handling,
  while `codex.command` stays a shell command string and any `$VAR` expansion there happens in the
  launched shell.

```yaml
tracker:
  provider:
    api_key: $LINEAR_API_KEY
workspace:
  root: $SYMPHONY_WORKSPACE_ROOT
hooks:
  after_create: |
    git clone --depth 1 "$SOURCE_REPO_URL" .
codex:
  command: "$CODEX_BIN --config 'model=\"gpt-5.5\"' app-server"
```

- If `WORKFLOW.md` is missing or has invalid YAML at startup, Symphony does not boot.
- If a later reload fails, Symphony keeps running with the last known good workflow and logs the
  reload error until the file is fixed.
- `server.port` or CLI `--port` enables the optional Phoenix LiveView dashboard and JSON API at
  `/`, `/api/v1/state`, `/api/v1/<issue_identifier>`, and `/api/v1/refresh`.

### Linear adapter profile

- Config: use `tracker.kind: linear` with `tracker.provider.endpoint` (default
  `https://api.linear.app/graphql`), `api_key` (defaults to `LINEAR_API_KEY` and accepts
  `$VAR`), required `project_slug`, and optional `assignee` (a Linear user ID or `me`,
  defaulting to `LINEAR_ASSIGNEE`).
  The legacy flat `tracker.endpoint`, `api_key`, `project_slug`, and `assignee` aliases remain
  supported. `required_labels`, `active_states`, and `terminal_states` stay under `tracker`.
- Scope and paging: candidate reads filter the configured project slug and requested state names,
  following Linear pages of 50. ID refreshes are also project-scoped and batch up to 50 IDs. Empty
  state/ID lists return `{:ok, []}` without a Linear request.
- Identity and normalization: `issue.id` is the Linear issue ID and `issue.native_ref` is currently
  `nil`. Records missing a nonblank ID, identifier, title, or state are dropped from candidate
  pages and fail ID refreshes. State keeps Linear's spelling; integer priorities are preserved and
  other priority values become `nil`; RFC 3339 timestamps are parsed and unusable timestamps become
  `nil`. Labels are trimmed, lowercased, deduplicated, and blanks are dropped; blockers come from
  inverse `blocks` relations.
- Dispatchability: the adapter marks an issue dispatchable only when optional assignee routing
  matches and a `Todo` issue has no non-terminal blocker. The generic scheduler then applies
  active/terminal states, required labels, claims, retries, and concurrency.
- Tool: the Linear adapter advertises `linear_graphql`, accepting either a raw query string or an
  object with nonblank `query` and optional object `variables`. Symphony executes it host-side
  with the session-bound endpoint/token and strips declared token environment variables from the
  Codex child. `project_slug` scopes scheduler reads, not raw tool calls; the tool can access
  whatever the configured Linear token can access.
- Responsibility and errors: `linear_graphql` adds no idempotency key, retry, scope guard, or
  rate-limit policy, so workflows own idempotent mutations and handling provider errors. Read/config
  failures use `{:error, :missing_linear_api_token}`, `{:error, :missing_linear_project_slug}`,
  `{:error, :invalid_linear_endpoint}`, `{:error, :invalid_linear_assignee}`,
  `{:error, :missing_linear_viewer_identity}`, `{:error, {:linear_api_status, status}}`,
  `{:error, {:linear_api_request, reason}}`, `{:error, {:linear_graphql_errors, errors}}`,
  `{:error, :linear_unknown_payload}`, or `{:error, :linear_missing_end_cursor}`. Tool results
  are maps with `"success"`, JSON-string `"output"`, and text `"contentItems"`; invalid
  arguments, missing auth, and transport failures return `"success" => false` with
  `{"error": {"message": ...}}`, while top-level GraphQL errors preserve the response body with
  `"success" => false`.
  For portable reporting, map missing/invalid token, project, endpoint, assignee, or viewer errors
  to `tracker_config` or `tracker_auth`, request failures to `tracker_transport`, non-200 responses to
  `tracker_response` (`429` is `tracker_rate_limited`), GraphQL/unknown payload failures to
  `tracker_payload`, and missing cursors to `tracker_pagination`; logs and tool responses carry the
  human-readable provider detail.

### GitHub Issues adapter

- Config: use `tracker.kind: github` with required `tracker.provider.repo` in `owner/repo` form,
  optional `token` (defaults to `GITHUB_TOKEN` and accepts `$VAR`), and optional `api_url`
  (default `https://api.github.com`, HTTPS only). Set explicit `active_states` and
  `terminal_states`; active entries may be `open` and terminal entries may be `closed`.
- Reads and identity: polling is scoped to the configured repository; `issue.id` is the
  repository issue number, `issue.identifier` is `GH-<number>`, hidden or deleted `404` issues are
  omitted on refresh, and pull requests returned by the Issues API are not dispatchable.
- Tool and auth: `github_api` accepts a relative REST `path` plus optional `params` and JSON
  `body`; Symphony executes it host-side with the session-bound token, removes configured tracker
  credentials and provider authentication aliases from the Codex child, and leaves raw tool access
  limited by that token's GitHub permissions.

### Jira Cloud adapter

- Config: use `tracker.kind: jira` with provider `base_url`, `email`, `api_token`, and required
  `project_key`; the first three default to `JIRA_BASE_URL`, `JIRA_EMAIL`, and `JIRA_API_TOKEN`
  and accept `$VAR`. Set explicit Jira-native `active_states` and `terminal_states`.
- Issues and reads: candidate reads and ID refreshes stay scoped to the configured project and
  requested statuses; `issue.id` is Jira's immutable ID and `issue.identifier` is the issue key.
- Blockers: inward `Blocks` links populate `blocked_by`; issues in Jira's `new` status category
  wait until blockers reach configured terminal states, while in-progress categories keep running.
- Tool: `jira_rest` sends relative `/rest/api/3/` requests host-side with configured Basic auth,
  strips token environment variables from Codex, and can reach whatever the Jira credential can.

### Asana adapter

- Config: use `tracker.kind: asana` with required `tracker.provider.project_gid`, optional
  `endpoint` (default `https://app.asana.com/api/1.0`), and `api_key` (defaults to `ASANA_PAT` and
  accepts `$VAR`); `active_states` and `terminal_states` are project section names.
- Scope: Symphony polls tasks in the configured project, treats their section as state, and omits
  deleted or out-of-project tasks during ID refreshes.
- Tool: `asana_api` sends relative Asana REST requests host-side with the configured auth; Symphony
  strips `ASANA_PAT` and configured token variables from the Codex child, while raw tool calls are
  not limited to the configured project.

### GitLab adapter

- Configure `tracker.kind: gitlab` with `tracker.provider.project_path`, optional `api_url`, and
  `api_key` (default `GITLAB_PAT`); use `opened` and `closed` tracker states.
- Symphony reads project issues by IID and exposes route-safe `GL-<iid>` identifiers.
- `gitlab_api` forwards raw GitLab REST requests with host-side auth and keeps configured tracker
  credentials and provider authentication aliases out of the Codex child.

## Web dashboard

The observability UI now runs on a minimal Phoenix stack:

- LiveView for the dashboard at `/`
- JSON API for operational debugging under `/api/v1/*`
- Bandit as the HTTP server
- Phoenix dependency static assets for the LiveView client bootstrap
- Tracker issue identifiers link to the tracker-provided URL when it uses `http` or `https`

## Project Layout

- `lib/`: application code and Mix tasks
- `test/`: ExUnit coverage for runtime behavior
- `WORKFLOW.md`: in-repo workflow contract used by local runs
- `../.codex/`: repository-local Codex skills and setup helpers

## Testing

```bash
make all
```

Run the real external end-to-end test only when you want Symphony to create disposable Linear
resources and launch a real `codex app-server` session:

```bash
cd elixir
export LINEAR_API_KEY=...
make e2e
```

Optional environment variables:

- `SYMPHONY_LIVE_LINEAR_TEAM_KEY` defaults to `SYME2E`
- `SYMPHONY_LIVE_SSH_WORKER_HOSTS` uses those SSH hosts when set, as a comma-separated list

`make e2e` runs two live scenarios:
- one with a local worker
- one with SSH workers

If `SYMPHONY_LIVE_SSH_WORKER_HOSTS` is unset, the SSH scenario uses `docker compose` to start two
disposable SSH workers on `localhost:<port>`. The live test generates a temporary SSH keypair,
mounts the host `~/.codex/auth.json` into each worker, verifies that Symphony can talk to them
over real SSH, then runs the same orchestration flow against those worker addresses. This keeps
the transport representative without depending on long-lived external machines.

Set `SYMPHONY_LIVE_SSH_WORKER_HOSTS` if you want `make e2e` to target real SSH hosts instead.

The live test creates a temporary Linear project and issue, writes a temporary `WORKFLOW.md`, runs
a real agent turn, verifies the workspace side effect, requires Codex to comment on and close the
Linear issue, then marks the project completed so the run remains visible in Linear.

Run the opt-in GitHub Issues live test with a disposable/scratch repository:

```bash
cd elixir
export SYMPHONY_LIVE_GITHUB_REPO=owner/scratch-repo
export GITHUB_TOKEN=...
SYMPHONY_RUN_GITHUB_LIVE_E2E=1 mix test test/symphony_elixir/github_live_e2e_test.exs
```

Run the opt-in Jira Cloud live test against a disposable project whose credential can browse,
create, comment on, transition, and delete issues:

```bash
cd elixir
export JIRA_BASE_URL=https://your-site.atlassian.net
export JIRA_EMAIL=...
export JIRA_API_TOKEN=...
export SYMPHONY_LIVE_JIRA_PROJECT_KEY=TEST
SYMPHONY_RUN_JIRA_LIVE_E2E=1 mix test test/symphony_elixir/jira_live_e2e_test.exs
```

Run the opt-in Asana live E2E against disposable Asana resources:

```bash
cd elixir
export ASANA_PAT=...
export SYMPHONY_LIVE_ASANA_WORKSPACE_GID=...
# Required only when the workspace is an organization:
# export SYMPHONY_LIVE_ASANA_TEAM_GID=...
SYMPHONY_RUN_ASANA_LIVE_E2E=1 mix test test/symphony_elixir/asana_live_e2e_test.exs
```

Run the opt-in GitLab live E2E against a disposable project:

```bash
cd elixir
export GITLAB_PAT=...
export SYMPHONY_LIVE_GITLAB_PROJECT_ID=...
SYMPHONY_RUN_GITLAB_LIVE_E2E=1 mix test test/symphony_elixir/gitlab_live_e2e_test.exs
```

## FAQ

### Why Elixir?

Elixir is built on Erlang/BEAM/OTP, which is great for supervising long-running processes. It has an
active ecosystem of tools and libraries. It also supports hot code reloading without stopping
actively running subagents, which is very useful during development.

### What's the easiest way to set this up for my own codebase?

Launch `codex` in your repo, give it the URL to the Symphony repo, and ask it to set things up for
you.

## License

This project is licensed under the [Apache License 2.0](../LICENSE).


### Enrolled live repository pilot

The project helpers require Python 3.9+, Git and the enrolled provider CLIs.
Native Hoppscotch recording currently targets macOS with Accessibility and Screen
Recording access, Xcode command-line tools and ffmpeg/ffprobe. The Python protocol
checks run without those applications via `make project-checks`.

`agent.internal_pilot.implementation: project` reuses the existing scheduler,
reducer, container leases, checkpoints and tracker projector for one explicitly
selected real issue. It is opt-in. The default upstream App Server path is
unchanged. The real repository pilot is still being verified; do not treat the
fixture results as evidence for a live repository.

Configure a dedicated loopback daemon and a private `project_profile` JSON file
outside all workspaces. Keep its parent directory at 0700 and the regular,
single-link file at 0600. The profile enrolls the exact repository, base commit,
source URL, criteria, instructions, native-check registry and demo executor. Its
`pinned_files` map binds every referenced executable, policy, enrollment, context
and instruction file by SHA-256. Editing an enrolled input invalidates the policy
and requires explicit reconciliation; tickets cannot select executable paths.

The profile's `runner` wraps `support/project_repository.py` with its absolute
profile path. The trusted host runner clones an independent candidate, snapshots
only enrolled paths, runs provider processes in scratch directories and proposes
a bounded text patch. The implementation container has no network or credentials;
its Git metadata is read-only. The host commits only after draining and comparing
the exact proposed bytes. Validation uses the existing native-check registry and
scratch lease; review receives the full diff and actual validation output.

The private `enrollment` registry has version 1, an absolute `probe` executable,
provider-to-profile `bindings`, and `profiles` with `id`, `provider`, hashed
`account_key`, scoped access and model options. Each option declares `model`,
`effort` and named capabilities. Scope includes `project`, `repositories`,
`data_class`, `workspace_policy` and `access`. `support/provider_identity.py`
probes the existing authenticated CLI without ticket data. An unrecognized login,
expired observation or scope mismatch blocks execution; unknown quota stays
unknown. This does not implement automatic account rotation.

Complete each provider's normal sign-in and onboarding first. Antigravity's
data-free interactive status probe runs from the already trusted installation
workspace containing `provider_identity.py`, with a private temporary status hook. It
does not accept trust or legal prompts and never persists workspace permissions.

Rules assign understanding/investigation/planning to Gemini, implementation to
Codex and independent review to Claude Code. Expected Behavior/Behaviour counts
as an explicit criterion section. Only unclear intake consults Codex for scope,
once per requirements revision across restarts. An incomplete consultation claim
or unresolved product decision waits for operator recovery. Pre-lease availability
waits use capped backoff. Adapter errors retry twice and preserve a ready checkpoint
for a verified restart; an unconfirmed or dirty lease is held for inspection.

A native demo executor receives only the reviewed candidate and a bounded plan
ordering operator-approved scenarios. It starts the local environment, records
the actual client with cursor, verifies media, uploads the private video through
the existing Linear client, and reads back the exact attachment. Human Review
requires the same candidate, verified request links and native video asset. The
inline review intent preserves the reducer checkpoint during crash recovery.

The selected Linear issue shows a managed Symphony workflow section immediately
below its Jira link. The daemon confirms the checklist before launching each
phase and includes a bounded excerpt of the verified understanding before
implementation. The issue stays in In Progress until demo evidence is confirmed
and Human Review becomes the current phase. Keep operator notes outside the
managed section.

Use the existing operator intake with a non-active Backlog state to register the
Jira link and private context. Then configure the selected issue UUID, real
`jira_intake` (identical in agent and pilot settings), `in_progress_state_id`,
`human_review_state_id`, immutable worker `image`, Docker socket and private state
folder. Put the enrolled issue in Todo. Never include Human Review in active or
terminal states. Publication and review runners are disabled for this pilot;
company publication still requires a separately approved package.

See [ADR 0014](../docs/adr-0014-live-repository-effects.md).
