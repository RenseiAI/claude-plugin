# Rensei Claude Code plugin

Spawn, steer, and hear back from Rensei-hosted sub-agents from inside a
Claude Code session - the swarm coordinator front-end for Claude.

## What's in here

| Piece | What it does |
| --- | --- |
| `rensei` MCP server (`.mcp.json`) | Remote HTTP MCP over `/api/cli/mcp`: spawn/steer/observe tools plus the durable A2A mailbox. Auth and org/project scope come from the profile created by `rensei claude install`; the bearer is refreshed on every connection or reconnect. |
| `rensei-events` MCP server (`.mcp.json`) | The stdio **channel**: `rensei claude channel serve` through the generated launcher, so it uses the same pinned identity and scope as HTTP MCP. |
| Monitor (`monitors/monitors.json`) | `rensei-inbox-follow.sh` — flag-free fallback push: a background loop, started with every session, that prints one line per new message or event. |
| Hooks (`hooks/hooks.json`) | `SessionStart` prints the start-up text the CLI generates (where the session is and how to reach other agents), or one reinstall line when the install is unusable; `Stop` runs the inbox drain-check and a detached interval usage report (`--interval`); `SessionEnd` flushes a detached final usage report (`--final`). |
| Skills (`skills/`) | `/rensei:setup`, `/rensei:swarm`, `/rensei:delegate`, `/rensei:swarm-status` — usage patterns for the spawn tools above. The full guide ships with the CLI: `rensei skill show`. |
| Agent (`agents/swarm-triage.md`) | Read-only local subagent that summarizes a child's transcript/receipt with untrusted-content handling, so you don't have to hold a full transcript in your own context. |

## Install

Install and authenticate the `rensei` CLI, choose the org/project Claude should
use, then let Rensei install the plugin:

```bash
brew install RenseiAI/tap/rensei
rensei auth add --user
rensei org activate my-org
rensei project switch my-project # optional
rensei claude install --scope user
```

The command uses Claude Code's native marketplace/install commands, writes no
credential into Claude settings, and creates a stable local launcher so GUI
sessions do not depend on your shell `PATH`. Restart Claude Code (or run
`/reload-plugins`) and use `/rensei:setup` to verify the tool surface.

Useful lifecycle commands:

```bash
rensei claude status
rensei claude update
rensei claude uninstall
```

To work on the plugin itself, point Claude Code at a checkout directly
instead of installing from the marketplace:

```bash
claude --plugin-dir /path/to/claude-plugin/plugins/rensei
```

## The channel allowlist caveat — read this before assuming push works

Claude Code **channels** (the live-push mechanism `rensei-events` uses) are a
**research preview** with an allowlist a third-party plugin cannot self-serve
onto. Concretely, as of 2026-08-12:

- The channel MCP server **always connects and its tools still work**
  regardless of allowlist status — only the live push notifications don't
  arrive. Nothing breaks; you just don't get rung 1.
- To actually get channel push, one of two things must be true:
  1. **Team/Enterprise org**: an Owner sets `channelsEnabled: true` and adds
     this plugin to `allowedChannelPlugins` in managed settings:
     ```json
     {
       "channelsEnabled": true,
       "allowedChannelPlugins": [{ "marketplace": "rensei", "plugin": "rensei" }]
     }
     ```
  2. **Anyone else**: launch with
     `claude --channels plugin:rensei@rensei --dangerously-load-development-channels`
     — a per-entry bypass behind a full-screen "I am using this for local
     development" warning dialog. There is no other self-serve path; the
     community marketplace is explicitly not on Anthropic's default
     allowlist, and official-listing is a partner-contact process, not an
     application.
  3. Either way, being listed in `.mcp.json` is **not enough** — the session
     must also be launched with `--channels plugin:rensei@rensei` (space-
     separated if combined with other channel plugins).
- **Pro/Max individual accounts have no org-level check at all** — only the
  `--channels`/dev-flag requirement above applies to you.

**You do not need any of this to get real value from the plugin.** The
monitor (rung 2) and Stop hook (rung 3) require no flags, run by default, and
degrade to nothing worse than "you find out at the next turn boundary
instead of mid-turn." Rung 1 is the fastest rung, not the only functional
one — see `/rensei:setup` for the full ladder.

## Fallback ladder

| Rung | Mechanism | Needs |
| --- | --- | --- |
| 1 | Channel push + permission relay | Allowlist/dev-flag above |
| 2 | Monitor (`rensei-inbox-follow.sh`) | Nothing |
| 3 | Stop hook drain-check | Nothing |
| 4 | Durable poll (`a2a_list_unread`, or `/rensei:swarm-status`) | MCP reachability only |

Rungs 2 and 3 both run by default and both poll the same durable inbox. They
share one read position per Claude session (keyed on Claude Code's session
id), so another session of the same user keeps its own position and still
sees the message. The channel server (rung 1) keeps a separate position, so
it never takes a message before the monitor can print it. A session's first
poll prints one line counting the mail that was already unread, instead of
replaying it. Rungs 2 and 3 watch the project pinned by `rensei claude
install`; with no pinned project the start-up text says so. The same event can still surface
twice. That is deliberate. Every event carries a
`msg_id` regardless of which rung delivered it and the skills dedupe on it,
so a duplicate costs nothing — whereas suppressing a rung costs a delivery
path.

The pinned channel server does write a heartbeat file after each poll tick, and
the monitor *can* skip its own poll while that heartbeat is fresh — but this
is **off by default**, because Claude Code starts the pinned channel server as
the `rensei-events` MCP server on every session whether or not `--channels`
was passed. On a default install the heartbeat is therefore fresh while rung
1 delivers nothing, and honoring it would silently disable rung 2 as well.
If you actually run with `--channels` and would rather not see duplicates,
set `RENSEI_MONITOR_RESPECT_CHANNEL=1`.

### Monitor settings

The monitor reports a polling outage at most once, so a slow or flapping
platform does not wake the session over and over. An outage starts at the
first failed poll and ends only after `RENSEI_MONITOR_RECOVERY_SUCCESSES`
polls in a row succeed. The failure line prints once per outage, after the
retry backoff has reached `RENSEI_MONITOR_MAX_BACKOFF` and at least
`RENSEI_MONITOR_FAILURE_NOTICE_AFTER` polls have failed. The recovery line
prints only if the failure line did; an outage that was never announced ends
silently. A lone success inside an outage does not end it, re-arm the failure
line, or restart the backoff.

| Variable | Default | Range | Meaning |
| --- | --- | --- | --- |
| `RENSEI_MONITOR_POLL_INTERVAL` | 15 | 1-3600 | Base poll interval in seconds; the backoff grows by this much per failed poll. |
| `RENSEI_MONITOR_MAX_BACKOFF` | 300 | 1-86400 | Backoff cap in seconds; the failure line waits until the backoff reaches it. |
| `RENSEI_MONITOR_FAILURE_NOTICE_AFTER` | 4 | 1-1000 | Minimum failed polls in an outage before the failure line may print. |
| `RENSEI_MONITOR_RECOVERY_SUCCESSES` | 3 | 1-1000 | Polls in a row that must succeed to end an outage. |
| `RENSEI_MONITOR_RESPECT_CHANNEL` | 0 | 0-1 | Skip the poll while the channel heartbeat is fresh (see above). |

With the defaults, the failure line appears at the 20th failed poll of an
outage (when the backoff reaches 300 seconds). A value outside its range makes
the monitor print one line and exit.

### Event source tag

Each script tells the CLI which source is polling, through the
`RENSEI_EVENT_SOURCE` environment variable on that one `poll-inbox` command:
the monitor sets `monitor` and the Stop hook drain-check sets `stop`. A CLI
that supports per-session event controls uses the tag to skip the poll when
that source is disabled. An older CLI ignores the variable, so the scripts
behave as before.

## Usage capture

The plugin captures session usage metadata automatically at turn boundaries (`Stop` hook, `--interval`), periodically during long sessions (`rensei-inbox-follow.sh`, every `RENSEI_USAGE_FLUSH_INTERVAL_SECONDS:-300` seconds), and on session exit (`SessionEnd` hook, `--final`):

- **Privacy**: only token counts and model metadata are reported — never prompt or transcript text.
- **Non-blocking**: `rensei-usage-report.sh` forwards hook metadata to the pinned `rensei` binary in a detached background process with silent stdout/stderr, a bounded watchdog (8s `--interval`, 15s `--final`), and an unconditional `exit 0`, so turn ends and session exits are never delayed.
- **Zero configuration**: works with no environment variables set by the user. Set `RENSEI_CLAUDE_SESSION=off` to disable usage reporting.

## Honest status: what's real vs. what needs a live platform

Everything in this plugin — the MCP protocol handling, the `a2a_inbox`/
`a2a_send_message`/`a2a_complete_task` wire calls, the event mapping, the
permission-relay mechanics, `ack_event`/`mark_handled`, the redelivery sweep —
is implemented and covered by unit tests in `rensei-tui`'s `internal/channel`
package against fake MCP servers, because that's what's testable without a
deployed platform. What is NOT verified end-to-end against a live platform:

- Whether the typed `dispatch_child`/`steer_child`/`watch_session`/
  `replay_session`/`cancel_session`/`get_session_receipt` tools are live on
  your org's `/api/cli/mcp` yet - they require a server-side capability
  handshake this plugin depends on but does not implement. If a
  call to one of them fails with a connection/handshake error rather than a
  normal tool error, check with your platform admin whether that rollout has
  landed; `a2a_list_agents`/`a2a_send_message`/`a2a_inbox` do not depend on it
  and should work regardless.
- The permission relay's `RequestApproval` posts to a placeholder a2a handle
  (`--permission-relay-recipient`, default `rensei-permission-relay`) — until
  something on the platform side actually reads that handle's mailbox and
  answers, every relayed approval request times out. This is expected, not a
  bug: there is no dedicated approval UX (dashboard/phone) shipped yet.

## Authentication

The `headersHelper` calls `rensei claude mcp-headers` through the generated
launcher. Before reading the secret store it verifies that Claude's actual MCP
URL matches the installed platform origin and that the pinned auth context is
still a user login. It then emits Authorization, `X-Rensei-Org`, and optional
`X-Rensei-Project` together. The channel, monitor, and Stop hook load that same
profile. There is no ambient active-context or static-token fallback.

To move Claude to another org, project, custom platform endpoint, or user
identity, select it in the Rensei CLI and rerun `rensei claude install
--scope user`.

## Troubleshooting

- **Setup, auth, or launcher failure**: run `rensei claude status`, then rerun
  `rensei claude install --scope user` to repair the profile and native plugin
  registration. The generated launcher avoids GUI `PATH` differences.
- **MCP tools connect but every call errors**: a `403` mentioning a missing
  capability is org-side. Other connection/auth problems should appear in
  `rensei claude status`.
- **No channel push, ever**: expected unless you did one of the two allowlist
  things above. Confirm the monitor is running instead (`/status` should list
  the "swarm-inbox" monitor) — that's rung 2, and it's what most installs run
  on.
- **Duplicate notifications for the same event**: dedupe by `msg_id` — this
  can happen when rung 3 (Stop hook) and rung 2 (monitor) both fire close
  together before the session's read position catches up; it is a
  documented, tolerated failure mode, not a bug report.
