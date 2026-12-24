#!/usr/bin/env bash
# rensei-inbox-follow.sh — the "swarm-inbox" monitor (fallback ladder rung 2).
#
# A monitor is a persistent background command Claude Code starts once and
# keeps reading: every stdout line becomes a notification, no --channels flag
# and no channels-preview allowlist required (see monitors/monitors.json and
# the plugin README's allowlist caveat). This script is the sanctioned,
# flag-free push path for installs that can't or don't run the channel rung.
#
# Claude Code arms it when the session starts (monitors.json "when":
# "always"), in every session, so an idle session that never used a skill
# still hears about new messages.
#
# It loops the pinned `rensei claude channel poll-inbox` on an interval and
# prints whatever new lines it returns — that subcommand does the inbox poll
# and keeps the read position. The position is per Claude session: the CLI
# keys it on CLAUDE_CODE_SESSION_ID, which Claude Code sets for the commands
# it runs. If it is missing, this script keys the position on its own process
# instead, so it is still never shared with the user's other sessions (the
# Stop hook then keeps a separate one, and an event can surface twice; events
# carry a msg_id to dedupe on). This script only adds the "loop forever", the
# failure reporting, and the double-delivery guard below.
#
# STDOUT IS THE ONLY CHANNEL THAT REACHES ANYONE. Claude Code turns each
# stdout line into a notification and DISCARDS a monitor's stderr entirely.
# It also does not restart a monitor that exits — one exit and rung 2 is dead
# for the rest of the session. So every condition a human needs to know about
# (missing CLI, a persistently failing poll) must be announced on stdout
# before we exit or settle into a retry loop, and routine per-cycle noise must
# stay OFF stdout so it doesn't spam the notification stream.
#
# Double-delivery guard (opt-in — see RENSEI_MONITOR_RESPECT_CHANNEL below):
# if the pinned channel server (rung 1) is ALSO running and its channel actually
# registered, both rungs would deliver the same events. The channel server
# touches a heartbeat file (~/.rensei/channel-active.flag) after every
# successful poll tick. But that heartbeat proves only that the rung-1 poll
# loop is ALIVE, not that any notification it sent was ever DELIVERED — and
# Claude Code spawns the pinned server as the "rensei-events" stdio
# server on every session regardless of whether --channels was passed. So on
# a default install (no --channels, the mode the README says most people run)
# the heartbeat is fresh while rung 1 delivers nothing, and honoring it would
# suppress rung 2 permanently — losing rungs 1 AND 2 together and leaving
# only the Stop hook.
#
# The asymmetry decides it: honoring a stale-but-live heartbeat costs a LOST
# delivery path; ignoring a genuinely-live channel costs a DUPLICATE
# notification, which skills already dedupe by msg_id. So the guard is
# off by default — set RENSEI_MONITOR_RESPECT_CHANNEL=1 to re-enable it if
# you actually run with --channels and would rather not see duplicates.
# (CLI-side follow-up: make the heartbeat record channel REGISTRATION rather
# than poll liveness, and this can safely go back to being the default.)
#
# Outage reporting (hysteresis). Every stdout line wakes the session, so a
# slow or flapping platform must not turn into a stream of "failed" /
# "recovered" pairs. An outage starts at the first failed poll and ends only
# after RENSEI_MONITOR_RECOVERY_SUCCESSES polls in a row succeed. Within one
# outage:
#   - the failure line prints at most once, and only after the retry backoff
#     has reached RENSEI_MONITOR_MAX_BACKOFF and at least
#     RENSEI_MONITOR_FAILURE_NOTICE_AFTER polls have failed;
#   - a lone success (fewer than RENSEI_MONITOR_RECOVERY_SUCCESSES in a row)
#     neither ends the outage nor re-arms the failure line, and it does not
#     restart the backoff: the next failure waits longer than the last one,
#     so a flapping platform cannot drive a hot retry loop. The poll after a
#     success runs at the base interval, so recovery is confirmed promptly;
#   - the recovery line prints only if the failure line printed. An outage
#     that was never announced ends silently.
# When the outage ends, polling returns to the base interval.
#
# Settings (environment; an out-of-range value prints one line and exits 1):
#   RENSEI_MONITOR_POLL_INTERVAL         base poll interval, seconds
#                                        (default 15, 1-3600). The backoff
#                                        grows by this much per failed poll.
#   RENSEI_MONITOR_MAX_BACKOFF           backoff cap, seconds (default 300,
#                                        1-86400). The failure line waits for
#                                        the backoff to reach it.
#   RENSEI_MONITOR_FAILURE_NOTICE_AFTER  minimum failed polls in an outage
#                                        before the failure line may print
#                                        (default 4, 1-1000). With the other
#                                        defaults the cap is reached first,
#                                        at the 20th failed poll.
#   RENSEI_MONITOR_RECOVERY_SUCCESSES    polls in a row that must succeed to
#                                        end an outage (default 3, 1-1000).
#   RENSEI_MONITOR_RESPECT_CHANNEL       1 = skip the poll while the channel
#                                        heartbeat is fresh (default 0).
#   RENSEI_USAGE_FLUSH_INTERVAL_SECONDS  usage flush period, seconds (default
#                                        300, clamped softly to 60-3600).
set -euo pipefail

LAUNCHER="${1:?Rensei launcher path is required}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
USAGE_REPORT_HELPER="${SCRIPT_DIR}/rensei-usage-report.sh"

POLL_INTERVAL_SECONDS="${RENSEI_MONITOR_POLL_INTERVAL:-15}"
RESPECT_CHANNEL="${RENSEI_MONITOR_RESPECT_CHANNEL:-0}"
HEARTBEAT_FLAG="${HOME}/.rensei/channel-active.flag"

# Outage thresholds; see "Outage reporting" above. The backoff stretches the
# interval while failing, so a hard outage (expired credential, platform 403)
# degrades to a slow retry instead of a hot loop.
FAILURE_NOTICE_AFTER="${RENSEI_MONITOR_FAILURE_NOTICE_AFTER:-4}"
MAX_BACKOFF_SECONDS="${RENSEI_MONITOR_MAX_BACKOFF:-300}"
RECOVERY_SUCCESSES="${RENSEI_MONITOR_RECOVERY_SUCCESSES:-3}"
USAGE_FLUSH_INTERVAL_SECONDS="${RENSEI_USAGE_FLUSH_INTERVAL_SECONDS:-300}"

require_uint_between() {
  name="$1"
  value="$2"
  minimum="$3"
  maximum="$4"
  case "$value" in
    '' | *[!0-9]*)
      echo "rensei-inbox-follow: ${name} must be a decimal integer from ${minimum} to ${maximum}."
      exit 1
      ;;
  esac
  if [ "$value" -lt "$minimum" ] || [ "$value" -gt "$maximum" ]; then
    echo "rensei-inbox-follow: ${name} must be from ${minimum} to ${maximum}."
    exit 1
  fi
}

require_uint_between RENSEI_MONITOR_POLL_INTERVAL "$POLL_INTERVAL_SECONDS" 1 3600
require_uint_between RENSEI_MONITOR_RESPECT_CHANNEL "$RESPECT_CHANNEL" 0 1
require_uint_between RENSEI_MONITOR_FAILURE_NOTICE_AFTER "$FAILURE_NOTICE_AFTER" 1 1000
require_uint_between RENSEI_MONITOR_MAX_BACKOFF "$MAX_BACKOFF_SECONDS" 1 86400
require_uint_between RENSEI_MONITOR_RECOVERY_SUCCESSES "$RECOVERY_SUCCESSES" 1 1000

# Clamp/default RENSEI_USAGE_FLUSH_INTERVAL_SECONDS softly instead of exiting
# 1, so a misconfigured usage-flush env var never disables the rung-2 monitor.
case "$USAGE_FLUSH_INTERVAL_SECONDS" in
  '' | *[!0-9]*) USAGE_FLUSH_INTERVAL_SECONDS=300 ;;
  *)
    USAGE_FLUSH_INTERVAL_SECONDS="${USAGE_FLUSH_INTERVAL_SECONDS#"${USAGE_FLUSH_INTERVAL_SECONDS%%[!0]*}"}"
    [ -z "$USAGE_FLUSH_INTERVAL_SECONDS" ] && USAGE_FLUSH_INTERVAL_SECONDS=0
    if [ "${#USAGE_FLUSH_INTERVAL_SECONDS}" -gt 4 ]; then
      USAGE_FLUSH_INTERVAL_SECONDS=3600
    elif [ "$USAGE_FLUSH_INTERVAL_SECONDS" -lt 60 ]; then
      USAGE_FLUSH_INTERVAL_SECONDS=60
    elif [ "$USAGE_FLUSH_INTERVAL_SECONDS" -gt 3600 ]; then
      USAGE_FLUSH_INTERVAL_SECONDS=3600
    fi
    ;;
esac

if ! "$LAUNCHER" claude profile-check >/dev/null 2>&1; then
  # stdout, not stderr: a monitor's stderr is discarded, and this is the one
  # message that explains why rung 2 is about to be dead for the session.
  echo "rensei-inbox-follow: the pinned Rensei Claude profile is unavailable, so swarm-event polling is off for this session — run 'rensei claude install --scope user' from a terminal and restart Claude Code."
  exit 1
fi

# Never fall back to the CLI's host-wide read position: with it, the first of
# the user's Claude sessions to poll consumes every other session's events.
HAS_REAL_SESSION_ID=1
if [ -z "${CLAUDE_CODE_SESSION_ID:-}" ]; then
  HAS_REAL_SESSION_ID=0
  CLAUDE_CODE_SESSION_ID="inbox-follow-$$-$(date +%s)"
  export CLAUDE_CODE_SESSION_ID
fi

heartbeat_is_fresh() {
  # Fresh = modified within the last minute. find's -mmin is the one mtime-age
  # check both BSD (macOS) and GNU find support identically.
  [ -f "$HEARTBEAT_FLAG" ] && [ -n "$(find "$HEARTBEAT_FLAG" -mmin -1 2>/dev/null)" ]
}

# Outage state. outage_failures counts failed polls since the outage began
# (a lone success does not clear it, so it also drives the backoff);
# successes_in_row counts the successes that may end it.
in_outage=0
outage_failures=0
successes_in_row=0
announced_failure=0
last_usage_flush="$(date +%s)"

while true; do
  sleep_for="$POLL_INTERVAL_SECONDS"

  if [ "$HAS_REAL_SESSION_ID" = "1" ]; then
    now_epoch="$(date +%s)"
    if [ $((now_epoch - last_usage_flush)) -ge "$USAGE_FLUSH_INTERVAL_SECONDS" ]; then
      if [ -x "$USAGE_REPORT_HELPER" ]; then
        "$USAGE_REPORT_HELPER" "$LAUNCHER" --interval </dev/null >/dev/null 2>&1 || true
      fi
      last_usage_flush="$now_epoch"
    fi
  fi

  if [ "$RESPECT_CHANNEL" = "1" ] && heartbeat_is_fresh; then
    : # channel rung appears live this cycle — skip the redundant poll.
  elif RENSEI_EVENT_SOURCE=monitor "$LAUNCHER" claude channel poll-inbox 2>/dev/null; then
    if [ "$in_outage" = "1" ]; then
      successes_in_row=$((successes_in_row + 1))
      if [ "$successes_in_row" -ge "$RECOVERY_SUCCESSES" ]; then
        if [ "$announced_failure" = "1" ]; then
          echo "rensei-inbox-follow: swarm-event polling recovered (${successes_in_row} polls in a row succeeded)."
        fi
        in_outage=0
        outage_failures=0
        successes_in_row=0
        announced_failure=0
      fi
    fi
  else
    in_outage=1
    successes_in_row=0
    outage_failures=$((outage_failures + 1))
    # Linear backoff, capped. It keeps growing across lone successes inside
    # the outage and restarts only when the outage ends.
    sleep_for=$((POLL_INTERVAL_SECONDS * outage_failures))
    [ "$sleep_for" -gt "$MAX_BACKOFF_SECONDS" ] && sleep_for="$MAX_BACKOFF_SECONDS"
    if [ "$announced_failure" = "0" ] && [ "$sleep_for" -ge "$MAX_BACKOFF_SECONDS" ] && [ "$outage_failures" -ge "$FAILURE_NOTICE_AFTER" ]; then
      echo "rensei-inbox-follow: swarm-event polling is failing (${outage_failures} failed polls in this outage; fallback rung 2 is not delivering). Run 'rensei claude status' from a terminal to diagnose the pinned integration. Retrying with backoff of up to ${MAX_BACKOFF_SECONDS}s; this monitor reports again only after ${RECOVERY_SUCCESSES} polls in a row succeed."
      announced_failure=1
    fi
  fi

  sleep "$sleep_for"
done
