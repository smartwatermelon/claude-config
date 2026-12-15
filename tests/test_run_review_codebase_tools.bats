#!/usr/bin/env bats
# Tests for the tool flags hooks/run-review.sh passes in --mode=codebase.
#
# claude-config#681: codebase mode passed --allowedTools "Read,Grep,Glob"
# alone. A probe during #680 showed that this still loads every configured
# MCP server (Gmail, Drive, Notion, 1Password) into the reviewer. The chunked
# arbiter passes --tools, --allowedTools and --strict-mcp-config; codebase
# mode must pass the same three.
#
# Run: bats tests/test_run_review_codebase_tools.bats

# Resolve the script under test relative to THIS test file, not via
# ${HOME}/.claude/hooks, so a worktree tests its own copy.
SCRIPT="${BATS_TEST_DIRNAME}/../hooks/run-review.sh"

setup() {
  TMPDIR_TEST="$(mktemp -d)"
  export TMPDIR_TEST
  git -C "${TMPDIR_TEST}" init -q
  git -C "${TMPDIR_TEST}" checkout -q -b test-branch
  git -C "${TMPDIR_TEST}" config user.email "test@test.com"
  git -C "${TMPDIR_TEST}" config user.name "Test"
  touch "${TMPDIR_TEST}/init.txt"
  git -C "${TMPDIR_TEST}" add init.txt
  GIT_CONFIG_GLOBAL=/dev/null git -C "${TMPDIR_TEST}" commit -q -m "initial commit message"

  export EXPECTED_LOG="${TMPDIR_TEST}/.git/last-review-result.log"

  MOCK_DIR="$(mktemp -d)"
  export MOCK_DIR
  # Fake HOME so the run cannot read or write the real ~/.claude.
  FAKE_HOME="${MOCK_DIR}/home"
  export FAKE_HOME
  mkdir -p "${FAKE_HOME}/.claude"

  # Mock claude CLI. Every --agent call appends its argv to ${ARGV_RECORD} as
  # one line, each argument in brackets, so [--tools][] is distinguishable
  # from [--tools][Read,Grep,Glob]. It always answers PASS.
  export ARGV_RECORD="${MOCK_DIR}/argv-invoked"
  cat >"${MOCK_DIR}/claude" <<EOF
#!/usr/bin/env bash
argv_line=""
is_agent=false
for a in "\$@"; do
  if [[ "\$a" == "--version" ]]; then
    echo "mock-claude 0.0.1"
    exit 0
  fi
  [[ "\$a" == "--agent" ]] && is_agent=true
  argv_line="\${argv_line}[\$a]"
done
cat >"${MOCK_DIR}/prompt"
if [[ "\${is_agent}" == true ]]; then
  printf '%s\n' "\${argv_line}" >>"${ARGV_RECORD}"
  pwd -P >"${MOCK_DIR}/cwd"
  # What the reviewer could see in each --add-dir directory, at call time.
  prev=""
  for a in "\$@"; do
    [[ "\$prev" == "--add-dir" ]] && ls -A "\$a" >>"${MOCK_DIR}/add-dir-listing"
    prev="\$a"
  done
fi
jq -n '{type:"result",subtype:"success",is_error:false,
        result:"VERDICT: PASS\nNo blocking issues found.",
        structured_output:{verdict:"PASS",blocking:false,findings:[]}}'
EOF
  chmod +x "${MOCK_DIR}/claude"
  export CLAUDE_CLI="${MOCK_DIR}/claude"
}

teardown() {
  rm -rf "${TMPDIR_TEST}" "${MOCK_DIR}"
}

# _run_codebase_review [subdir]: run from the repo, or from a subdirectory of it.
_run_codebase_review() {
  local diff
  printf 'echo "hello"\n' >"${TMPDIR_TEST}/a.sh"
  git -C "${TMPDIR_TEST}" add a.sh
  diff=$(git -C "${TMPDIR_TEST}" diff --cached)
  (
    cd "${TMPDIR_TEST}/${1:-}" || return 1
    printf '%s\n' "${diff}" \
      | HOME="${FAKE_HOME}" REVIEW_LOG="${EXPECTED_LOG}" CLAUDE_CLI="${CLAUDE_CLI}" \
        GIT_CONFIG_GLOBAL=/dev/null bash "${SCRIPT}" --mode=codebase --no-file
  )
}

@test "#681: codebase mode passes --tools, --allowedTools and --strict-mcp-config" {
  run _run_codebase_review
  [ "$status" -eq 0 ]
  grep -q '^codebase: PASS' "${EXPECTED_LOG}"
  # Exactly one reviewer call: the codebase adversarial-reviewer.
  [ "$(grep -c . "${ARGV_RECORD}")" -eq 1 ]
  local argv
  argv=$(cat "${ARGV_RECORD}")
  [[ "${argv}" == *"[--agent][adversarial-reviewer]"* ]]
  [[ "${argv}" == *"[--tools][Read,Grep,Glob]"* ]]
  [[ "${argv}" == *"[--allowedTools][Read,Grep,Glob]"* ]]
  [[ "${argv}" == *"[--strict-mcp-config]"* ]]
  [[ "${argv}" != *"[--tools][]"* ]]
}

# --- #684: the reviewer's file tools stop at the repository ------------------
#
# A diff could ask the reviewer to Read a file outside the repository and
# quote it into the review log. blockReadsOutsideWorkingDirectories makes the
# CLI refuse those reads. The diff file the prompt points at lives in its own
# temp directory, which is the only directory added.

_settings='[--settings][{"permissions":{"blockReadsOutsideWorkingDirectories":true}}]'

@test "#684: codebase mode blocks reads outside the working directories" {
  run _run_codebase_review
  [ "$status" -eq 0 ]
  [[ "$(cat "${ARGV_RECORD}")" == *"${_settings}"* ]]
}

@test "#684: codebase mode adds only the diff's own directory, then removes it" {
  run _run_codebase_review
  [ "$status" -eq 0 ]
  local argv dir
  argv=$(cat "${ARGV_RECORD}")
  [ "$(grep -o '\[--add-dir\]' <<<"${argv}" | grep -c .)" -eq 1 ]
  dir=$(sed -E 's/.*\[--add-dir\]\[([^]]*)\].*/\1/' <<<"${argv}")
  [[ "${dir}" == /* ]]
  # Not the shared temp directory itself, and not the repository.
  [ "${dir}" != "$(cd "${TMPDIR:-/tmp}" && pwd -P)" ]
  [ "${dir}" != "${TMPDIR:-/tmp}" ]
  [[ "${dir}" != "$(cd "${TMPDIR_TEST}" && pwd -P)"* ]]
  # The directory held the diff file and nothing else.
  [ "$(grep -c . "${MOCK_DIR}/add-dir-listing")" -eq 1 ]
  # The prompt names the diff file inside that directory.
  grep -qF "Diff file (re-readable): ${dir}/" "${MOCK_DIR}/prompt"
  # Cleaned up after the run.
  [ ! -e "${dir}" ]
}

@test "#684: the codebase reviewer starts at the repository top level" {
  mkdir -p "${TMPDIR_TEST}/sub/dir"
  run _run_codebase_review sub/dir
  [ "$status" -eq 0 ]
  [ "$(cat "${MOCK_DIR}/cwd")" = "$(cd "${TMPDIR_TEST}" && pwd -P)" ]
}
