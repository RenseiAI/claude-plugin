#!/usr/bin/env bash
# rensei-usage-report.sh — non-blocking Stop and SessionEnd usage-capture hook.
#
# Forwards Claude Code's hook metadata (stdin JSON and environment) to the
# pinned `rensei claude usage-report` command completely detached in the
# background so turn boundaries and session exits are never delayed by network
# I/O. Produces zero stdout/stderr and always exits 0.
#
# Never reads prompt or transcript text here — the pinned CLI handles metadata
# inspection and respects RENSEI_CLAUDE_SESSION=off.

LAUNCHER="${1:-}"
MODE="${2:---interval}"

case "$MODE" in
  --interval|--final) ;;
  *) MODE="--interval" ;;
esac

if [ -z "$LAUNCHER" ] || [ ! -x "$LAUNCHER" ]; then
  exit 0
fi

TMP_IN=""
if [ ! -t 0 ]; then
  TMP_IN="$(mktemp -t rensei-usage-in.XXXXXX 2>/dev/null || true)"
  if [ -n "$TMP_IN" ]; then
    { head -c 65536 >"$TMP_IN"; cat >/dev/null; } 2>/dev/null || true
    if [ ! -s "$TMP_IN" ]; then
      rm -f "$TMP_IN" 2>/dev/null || true
      TMP_IN=""
    fi
  fi
fi

# Run detached with all standard descriptors closed/redirected so Claude Code
# does not wait on open pipes, and enforce a bounded watchdog (8s for
# --interval, 15s for --final) in case the child lingers.
nohup bash -c '
  launcher="$1"
  mode="$2"
  tmp_in="$3"
  watchdog_seconds=8
  if [ "$mode" = "--final" ]; then
    watchdog_seconds=15
  fi

  cleanup() {
    if [ -n "$tmp_in" ]; then
      rm -f "$tmp_in" 2>/dev/null || true
    fi
  }
  trap cleanup EXIT

  if [ -n "$tmp_in" ]; then
    "$launcher" claude usage-report "$mode" --stdin-file "$tmp_in" </dev/null >/dev/null 2>&1 &
  else
    "$launcher" claude usage-report "$mode" </dev/null >/dev/null 2>&1 &
  fi
  child_pid=$!

  waited=0
  while kill -0 "$child_pid" 2>/dev/null; do
    if [ "$waited" -ge "$watchdog_seconds" ]; then
      pkill -TERM -P "$child_pid" 2>/dev/null || true
      kill -TERM "$child_pid" 2>/dev/null || true
      sleep 1
      pkill -KILL -P "$child_pid" 2>/dev/null || true
      kill -KILL "$child_pid" 2>/dev/null || true
      wait "$child_pid" 2>/dev/null || true
      exit 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$child_pid" 2>/dev/null || true
' _ "$LAUNCHER" "$MODE" "$TMP_IN" </dev/null >/dev/null 2>&1 &

exit 0
