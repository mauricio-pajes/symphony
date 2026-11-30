# Symphony TUI

The terminal console is a read-only client for the local Symphony daemon. It
shows the active, retrying, and blocked tickets returned by the daemon, plus
recent events for the selected ticket. Provider cards identify workers when
the daemon reports their provider. Quota and token figures reflect reported
Codex data.

## Run

With Go 1.26 or later, run this from the repository root to discover the
current user's local Symphony daemons with an observability port.

```sh
cd tui
go run .
```

The console discovers running daemons owned by the current user. It reads
explicit `--port` arguments and uses `lsof`, when available, to find a daemon's
local listening port when the workflow supplies it. The console uses port 4000
when it cannot discover a running daemon.
Use `-url` for a specific daemon or repeated `-project` flags for an explicit
list. To name a discovered project, put the display name on the first line of
a `console-project` file beside its absolute workflow path or daemon executable.
The queue shows each project even when it has no active tickets or is offline.
Expand a project to see its running, retrying and blocked tickets. The inspector
loads the selected ticket from its own daemon and shows the latest reported
activity and agent. The Agents view shows activity across all projects.

```sh
go run . -project 'Sandbox=http://127.0.0.1:4847' \
  -project 'CiberHéroes=http://127.0.0.1:4848'
```

Use the unauthenticated endpoint for synthetic or shareable data. The client
uses two local GET endpoints and retries with backoff when the daemon is
unreachable. The last successful snapshot stays on screen with a stale
indicator. Closing the console with `q` leaves Symphony running.

Pass the actual daemon port with `-url` for a separate sandbox. For animated
artwork, start the client without `NO_COLOR` in a graphics-capable terminal
such as Ghostty. `NO_COLOR` requests the monochrome presentation, which also
hides the artwork.

## Original provider art

Place original PNG assets you may use locally in
`symphony-tui/assets` under the operating system's user config directory.
Use `-assets /path/to/assets` to select a different directory.

| PNG | Representation |
| --- | --- |
| `codex.png` | One frame of the original Codex pet |
| `claude.png` | The original Clawd artwork |
| `antigravity.png` | The official Antigravity icon |

Optional animation strips go in the same directory. A strip contains two to
eight square PNG frames on a single horizontal row, in playback order.
Each cell is at most 224 pixels. Add `-work.png` for running sessions,
`-review.png` for review states, and `-rest.png` when no session is running.
The prefix matches the still image, for example `codex-work.png`.
Missing review strips use the work strip. Missing work and rest strips
use a quick lift and slow breathing movement, respectively.

Ghostty and Kitty use native PNG graphics in the alternate screen. Other
terminals, multiplexers and inline mode use crisp terminal color cells.
Use `-graphics cells` to select the cell renderer explicitly. Providers
without a readable asset use text labels.

The rest loop starts while the console connects and continues offline.
A current snapshot with a running session selects the livelier work
loop. An unchanged poll leaves the current loop running. Agent status
shows as unknown until the daemon returns a current snapshot. The [terminal design](../docs/personal-symphony-tui.md)
records asset provenance and the wider console scope.

`NO_COLOR=1` selects monochrome. `-ascii` selects monochrome and ASCII
interface markers. Use `-no-motion` for static indicators,
`-no-alt-screen` for inline output, and `-theme light` or `-theme dark`
to override automatic color detection.

## Navigate

Use `1`, `2`, and `3` for Queue, Agents, and Timeline. In Queue, use
`j/k` or the arrow keys to select rows. `Enter` toggles a project or opens
a ticket's inspector. `Right` expands a project and then enters its tickets.
`Left` returns to the project and collapses it from there. Use `Tab` to
switch focus between the queue and inspector. `/` filters by project, ticket,
state, status, agent or reported activity and temporarily reveals matching
tickets inside collapsed projects. `Esc` returns to the queue or clears the
filter. `?` shows help. In the alternate screen, click a project to toggle it,
or click a tab or ticket to open it. The mouse wheel navigates the queue or
scrolls the inspector under the pointer.

## Verify

```sh
go test -race ./...
go vet ./...
go build .
```
