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
set -euo pipefail

LAUNCHER="${1:?Rensei launcher path is required}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
USAGE_REPORT_HELPER="${SCRIPT_DIR}/rensei-usage-report.sh"

POLL_INTERVAL_SECONDS="${RENSEI_MONITOR_POLL_INTERVAL:-15}"
RESPECT_CHANNEL="${RENSEI_MONITOR_RESPECT_CHANNEL:-0}"
HEARTBEAT_FLAG="${HOME}/.rensei/channel-active.flag"

# How many consecutive failed polls before we say so on stdout (once), and
# how much we stretch the interval while failing, so a hard outage (expired
# credential, platform 403) degrades to a slow retry instead of a hot loop.
FAILURE_NOTICE_AFTER="${RENSEI_MONITOR_FAILURE_NOTICE_AFTER:-4}"
MAX_BACKOFF_SECONDS="${RENSEI_MONITOR_MAX_BACKOFF:-300}"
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

consecutive_failures=0
notified_failure=0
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
  elif "$LAUNCHER" claude channel poll-inbox 2>/dev/null; then
    if [ "$notified_failure" = "1" ]; then
      echo "rensei-inbox-follow: swarm-event polling recovered."
    fi
    consecutive_failures=0
    notified_failure=0
  else
    consecutive_failures=$((consecutive_failures + 1))
    if [ "$consecutive_failures" -ge "$FAILURE_NOTICE_AFTER" ] && [ "$notified_failure" = "0" ]; then
      echo "rensei-inbox-follow: swarm-event polling has failed ${consecutive_failures} times in a row (fallback rung 2 is not delivering). Run 'rensei claude status' from a terminal to diagnose the pinned integration. Retrying with backoff."
      notified_failure=1
    fi
    # Linear backoff, capped, while we are failing.
    sleep_for=$((POLL_INTERVAL_SECONDS * consecutive_failures))
    [ "$sleep_for" -gt "$MAX_BACKOFF_SECONDS" ] && sleep_for="$MAX_BACKOFF_SECONDS"
  fi

  sleep "$sleep_for"
done
