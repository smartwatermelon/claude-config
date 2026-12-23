#!/usr/bin/env bats
# Tests for the PreToolUse hook that keeps merge authorization human-only.
# Run: bats tests/test_hook_block_merge_lock_authorize.bats
#
# The extension-less spelling cases exist because ~/.local/bin/merge-lock is a
# symlink to the script, and it is the form a human actually types. A regex
# anchored on "merge-lock.sh" left that name unguarded (found while building
# mobile authorization, issue #509).

HOOK="${BATS_TEST_DIRNAME}/../scripts/hook-block-merge-lock-authorize.sh"

setup() {
  TMP_HOME="$(mktemp -d)"
  readonly TMP_HOME
  export HOME="${TMP_HOME}"
}

teardown() {
  rm -rf "${TMP_HOME}"
}

# Feed a command to the hook the way the harness does. Exit 2 means blocked.
run_hook() {
  printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$1" | jq -Rs .)" |
    bash "${HOOK}"
}

# --- blocked: authorize ------------------------------------------------------

@test "blocks merge-lock.sh authorize" {
  run run_hook 'merge-lock.sh authorize 42 "ok"'
  [ "${status}" -eq 2 ]
}

@test "the block message tells the agent to run gh pr merge, not the authorize command" {
  run run_hook 'merge-lock.sh authorize 42 "ok"'
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Merge approval is not an agent task. Run gh pr merge <N> --squash --delete-branch and report its result as is."* ]]
  [[ "${output}" != *"Ask the human to run"* ]]
  [[ "${output}" != *'authorize <PR>'* ]]
}

@test "blocks the auth abbreviation" {
  run run_hook 'merge-lock.sh auth 42 "ok"'
  [ "${status}" -eq 2 ]
}

@test "blocks the extension-less merge-lock authorize" {
  run run_hook 'merge-lock authorize 42 "ok"'
  [ "${status}" -eq 2 ]
}

@test "blocks the extension-less merge-lock auth" {
  run run_hook 'merge-lock auth 42 "ok"'
  [ "${status}" -eq 2 ]
}

@test "blocks an absolute path to the script" {
  run run_hook "${HOME}/.claude/hooks/merge-lock.sh authorize 42 \"ok\""
  [ "${status}" -eq 2 ]
}

@test "blocks authorize buried later in a compound command" {
  run run_hook 'cd /tmp && merge-lock auth 42 "ok"'
  [ "${status}" -eq 2 ]
}


# --- allowed -----------------------------------------------------------------


@test "allows check" {
  run run_hook 'merge-lock.sh check 42'
  [ "${status}" -eq 0 ]
}

@test "allows status" {
  run run_hook 'merge-lock.sh status 42'
  [ "${status}" -eq 0 ]
}

@test "allows list" {
  run run_hook 'merge-lock.sh list'
  [ "${status}" -eq 0 ]
}


@test "allows an unrelated command that merely mentions the word" {
  run run_hook 'grep -n authorize scripts/post-push-status.sh'
  [ "${status}" -eq 0 ]
}

# --- blocked: guard-skip skip ------------------------------------------------

@test "blocks guard-skip.sh skip" {
  run run_hook "${HOME}/.claude/hooks/guard-skip.sh skip hook-block-no-verify.sh r"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"human-only"* ]]
}

@test "blocks the extension-less guard-skip skip" {
  run run_hook 'ls; guard-skip skip hook-block-no-verify.sh r'
  [ "${status}" -eq 2 ]
}

@test "blocks a quoted guard-skip path or subcommand" {
  run run_hook "\"\${HOME}/.claude/hooks/guard-skip.sh\" skip hook-block-no-verify.sh r"
  [ "${status}" -eq 2 ]
  run run_hook "guard-skip.sh 'skip' hook-block-no-verify.sh r"
  [ "${status}" -eq 2 ]
  run run_hook 'guard-skip.sh \skip hook-block-no-verify.sh r'
  [ "${status}" -eq 2 ]
}

@test "allows guard-skip list and clear" {
  run run_hook 'guard-skip.sh list'
  [ "${status}" -eq 0 ]
  run run_hook 'guard-skip.sh clear hook-block-no-verify.sh'
  [ "${status}" -eq 0 ]
}

# --- logging -----------------------------------------------------------------

@test "a blocked command is recorded in the blocked-commands log" {
  mkdir -p "${HOME}/.claude"
  run run_hook 'merge-lock auth 42 "ok"'
  [ "${status}" -eq 2 ]
  grep -q "BLOCKED MERGE-LOCK AUTHORIZE" "${HOME}/.claude/blocked-commands.log"
}
