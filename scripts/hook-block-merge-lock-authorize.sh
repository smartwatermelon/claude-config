#!/usr/bin/env bash
# Hook: Block Bash execution of "merge-lock.sh authorize"
# Merge authorization is a human-only action.
#
# The Write/Edit hooks already block direct file writes to merge-locks/.
# This hook blocks the higher-level authorization command via the Bash tool.
#
# Both spellings are matched. `merge-lock` without the extension is the
# symlink installed at ~/.local/bin/merge-lock, and it is the form a human
# actually types; matching only `merge-lock.sh` left the shorter name as an
# unguarded path to the same script.

set -euo pipefail

input=$(cat)
cmd=$(printf '%s\n' "$input" | jq -r '.tool_input.command // empty')

# `tui` is blocked for the same reason: it grants locks through the same
# authorize_batch call, and piped stdin drives its selection without a
# terminal, so it needs no TTY to be driven by an agent.
if grep -qE 'merge-lock(\.sh)?[[:space:]]+(authorize|auth|tui)([[:space:]]|$)' <<<"$cmd"; then
  printf '%s BLOCKED MERGE-LOCK AUTHORIZE: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ || true)" "$cmd" >>"${HOME}/.claude/blocked-commands.log" || true
  printf '🛑 BLOCKED: merge-lock.sh authorize is a human-only action.\n' >&2
  printf '\n' >&2
  printf 'Merge authorization must be granted by the human, not Claude.\n' >&2
  printf 'Merge approval is not an agent task. Run gh pr merge <N> --squash --delete-branch and report its result as is.\n' >&2
  exit 2
fi

# guard-skip.sh skip lets a crashed guard pass; only Andrew grants it. Quotes and backslashes are dropped first.
unquoted=$(tr -d "\"'\\\\" <<<"$cmd")
if grep -qE 'guard-skip(\.sh)?[[:space:]]+skip([[:space:]]|$)' <<<"$unquoted"; then
  printf '%s BLOCKED GUARD-SKIP: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ || true)" "$cmd" >>"${HOME}/.claude/blocked-commands.log" || true
  printf '🛑 BLOCKED: guard-skip.sh skip is a human-only action.\n' >&2
  printf 'Stop and report the failed guard to Andrew. He runs the skip in his own terminal.\n' >&2
  exit 2
fi
