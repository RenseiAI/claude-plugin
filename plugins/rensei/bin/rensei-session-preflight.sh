#!/usr/bin/env bash
# rensei-session-preflight.sh — the SessionStart hook.
#
# For a SessionStart hook exiting 0, stdout becomes session context for the
# model. On a healthy install this hook prints the start-up text the Rensei
# CLI generates (`rensei claude session-start`: where the session is and the
# few commands that reach other agents, under 1,000 characters). The text is
# never written here: it comes from the installed CLI, so upgrading the CLI
# updates what every new session is told.
#
# When the pinned install is unusable it prints a single reinstall line
# instead. It never fails the session start: every path exits 0, and a CLI
# too old to know `claude session-start` prints nothing.
#
# Claude Code sends the hook payload as JSON on stdin, including
# `session_id` and `cwd`. The environment is not guaranteed to carry
# CLAUDE_CODE_SESSION_ID or CLAUDE_PROJECT_DIR, so they are filled from the
# payload when missing; the CLI uses them to remember this session's
# directory.
#
# This hook must stay cheap: it runs on every session start. Both CLI calls
# read local metadata and the CLI's own credential store; no network call.
# hooks.json also pins a short timeout.
set -euo pipefail

LAUNCHER="${1:?Rensei launcher path is required}"

TMP_IN=""
cleanup() {
  if [ -n "$TMP_IN" ]; then
    rm -f "$TMP_IN" 2>/dev/null || true
  fi
}
trap cleanup EXIT

INPUT=""
if [ ! -t 0 ]; then
  TMP_IN="$(mktemp -t rensei-preflight-in.XXXXXX 2>/dev/null || true)"
  if [ -n "$TMP_IN" ]; then
    # Capture up to 64 KiB and drain any remaining stdin so the caller never
    # hits EPIPE on a large hook payload.
    { head -c 65536 >"$TMP_IN"; cat >/dev/null; } 2>/dev/null || true
    INPUT="$(cat "$TMP_IN" 2>/dev/null || true)"
  else
    INPUT="$(head -c 65536 2>/dev/null || true)"
    cat >/dev/null 2>&1 || true
  fi
fi

# payload_field NAME prints the string value of a top-level JSON field.
# No jq dependency: session ids and paths carry no escaped quotes.
payload_field() {
  printf '%s' "$INPUT" | tr -d '\n' |
    sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" || true
}

if [ -z "${CLAUDE_CODE_SESSION_ID:-}" ]; then
  session_id="$(payload_field session_id)"
  if [ -n "$session_id" ]; then export CLAUDE_CODE_SESSION_ID="$session_id"; fi
fi
if [ -z "${CLAUDE_PROJECT_DIR:-}" ]; then
  cwd="$(payload_field cwd)"
  if [ -n "$cwd" ]; then export CLAUDE_PROJECT_DIR="$cwd"; fi
fi

# Feed stdin via file redirection (or here-string fallback) instead of a pipe
# so a large hook payload (>64 KiB) cannot trip SIGPIPE under `set -o pipefail`
# when `claude profile-check` exits 0 without draining all of stdin.
if [ -n "$TMP_IN" ]; then
  profile_ok=0
  "$LAUNCHER" claude profile-check <"$TMP_IN" >/dev/null 2>&1 || profile_ok=$?
else
  profile_ok=0
  "$LAUNCHER" claude profile-check <<<"$INPUT" >/dev/null 2>&1 || profile_ok=$?
fi
if [ "$profile_ok" -ne 0 ]; then
  echo "Rensei plugin: the pinned local integration is unavailable; run 'rensei claude install --scope user' from a terminal, then restart Claude Code."
  exit 0
fi

if text="$("$LAUNCHER" claude session-start 2>/dev/null)"; then
  printf '%s\n' "$text"
fi

exit 0
