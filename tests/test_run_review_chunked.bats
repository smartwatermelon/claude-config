#!/usr/bin/env bats
# Tests for the chunked (medium-diff) path of hooks/run-review.sh:
# perform_chunked_review, which runs when a commit-mode diff is larger than
# review.maxLines but not larger than review.skipThreshold.
#
# Two false passes lived here:
#
#   claude-config#451 — a file whose diff was larger than review.chunkSize was
#     skipped, and the run still printed "Chunked review passed". On a large
#     diff the big new file is the one most likely to be skipped, so the
#     review read the docs and passed the code unread.
#   claude-config#558 — the chunked path only ever called code-reviewer.
#     adversarial-reviewer never ran, and nothing in the output or the review
#     log said so.
#
# Fixtures are kept tiny by lowering maxLines/chunkSize in the temp repo.
#
# Run: bats tests/test_run_review_chunked.bats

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

  # Small thresholds so a ~60-line diff lands in the chunked band.
  git -C "${TMPDIR_TEST}" config review.maxLines 50
  git -C "${TMPDIR_TEST}" config review.chunkSize 30

  export EXPECTED_LOG="${TMPDIR_TEST}/.git/last-review-result.log"

  MOCK_DIR="$(mktemp -d)"
  export MOCK_DIR

  # Fake HOME: run-review.sh decides whether adversarial-reviewer is installed
  # by looking under ${HOME}/.claude/plugins/marketplaces, and writes a global
  # log pointer under ${HOME}/.claude. Both must be deterministic and must not
  # touch the real home directory.
  FAKE_HOME="${MOCK_DIR}/home"
  export FAKE_HOME
  mkdir -p "${FAKE_HOME}/.claude/plugins/marketplaces/test/agents"
  touch "${FAKE_HOME}/.claude/plugins/marketplaces/test/agents/adversarial-reviewer.md"

  # Mock claude CLI. Records every --agent it is asked to run, one per line
  # (append-only, so parallel invocations do not clobber each other). Returns
  # PASS unless ${MOCK_DIR}/fail-<agent> exists, in which case that agent
  # returns a BLOCKING FAIL, or ${MOCK_DIR}/error-<agent> exists, in which
  # case the CLI exits 1 with no output (an agent error).
  #
  # The chunked-path arbiter (#647) is told apart by its argv, not its agent
  # name: it runs as adversarial-reviewer too, so fail-adversarial-reviewer
  # must not also fail it. A call carrying --allowedTools is the arbiter; it
  # is recorded as "arbiter:<agent>" and answers PASS unless
  # ${MOCK_DIR}/arbiter-fail (FAIL), arbiter-empty (exit 0, no output) or
  # arbiter-error (exit 1) exists. Every call's argv is appended to
  # ${ARGV_RECORD} as one line, each argument in brackets, so [--tools][]
  # is distinguishable from [--tools][Read,Grep,Glob]. The arbiter's prompt
  # (stdin) is saved to ${ARBITER_PROMPT}, overwritten on each arbiter call.
  export AGENT_RECORD="${MOCK_DIR}/agents-invoked"
  export ARGV_RECORD="${MOCK_DIR}/argv-invoked"
  export ARBITER_PROMPT="${MOCK_DIR}/arbiter-prompt"
  cat >"${MOCK_DIR}/claude" <<EOF
#!/usr/bin/env bash
agent=""
prev=""
is_arbiter=false
argv_line=""
for a in "\$@"; do
  if [[ "\$a" == "--version" ]]; then
    echo "mock-claude 0.0.1"
    exit 0
  fi
  [[ "\$prev" == "--agent" ]] && agent="\$a"
  [[ "\$a" == "--allowedTools" ]] && is_arbiter=true
  argv_line="\${argv_line}[\$a]"
  prev="\$a"
done
printf '%s\n' "\${argv_line}" >>"${ARGV_RECORD}"
if [[ "\${is_arbiter}" == true ]]; then
  cat >"${ARBITER_PROMPT}"
  pwd -P >"${MOCK_DIR}/arbiter-cwd"
  printf 'arbiter:%s\n' "\${agent}" >>"${AGENT_RECORD}"
  [[ -f "${MOCK_DIR}/arbiter-error" ]] && exit 1
  [[ -f "${MOCK_DIR}/arbiter-empty" ]] && exit 0
  # The arbiter answers ARBITER_JSON_SCHEMA (claude-config#799). Default is a
  # REFUTED with location and quoted code, which clears. arbiter-fail is
  # CONFIRMED, arbiter-unproven UNPROVEN, arbiter-noquote a REFUTED with no
  # quoted code, and arbiter-oldpass the pre-#799 {verdict:PASS} shape.
  if [[ -f "${MOCK_DIR}/arbiter-fail" ]]; then
    so='{"ruling":"CONFIRMED","reason":"The finding holds."}'
  elif [[ -f "${MOCK_DIR}/arbiter-unproven" ]]; then
    so='{"ruling":"UNPROVEN","reason":"Could not tell from the file."}'
  elif [[ -f "${MOCK_DIR}/arbiter-noquote" ]]; then
    so='{"ruling":"REFUTED","reason":"Not severe enough to block.","refutation":{"location":"a.sh:1","quoted_code":"","reason":"minor"}}'
  elif [[ -f "${MOCK_DIR}/arbiter-fakequote" ]]; then
    so='{"ruling":"REFUTED","reason":"r","refutation":{"location":"a.sh:1","quoted_code":"swap_args \\"\$2\\" \\"\$1\\" # reversed on purpose","reason":"invented"}}'
  elif [[ -f "${MOCK_DIR}/arbiter-oldpass" ]]; then
    so='{"verdict":"PASS","blocking":false,"findings":[]}'
  else
    so='{"ruling":"REFUTED","reason":"Read a.sh; the claim does not match the code.","refutation":{"location":"a.sh:1-2","quoted_code":"echo \"line 0\"\necho \"line 1\"","reason":"MOCK_REFUTATION_REASON the call takes no arguments."}}'
  fi
  jq -nc --argjson so "\${so}" '{type:"result",subtype:"success",is_error:false,result:(\$so|tojson),structured_output:\$so}'
  exit 0
fi
cat >/dev/null
printf '%s\n' "\${agent}" >>"${AGENT_RECORD}"
[[ -f "${MOCK_DIR}/error-\${agent}" ]] && exit 1
if [[ -f "${MOCK_DIR}/fail-\${agent}" ]]; then
  # A non-empty fail-<agent> file overrides the finding: line 1 ISSUE,
  # line 2 LOCATION, line 3 DETAILS.
  issue="mock blocking issue"; loc="x:1"; details="mock"
  if [[ -s "${MOCK_DIR}/fail-\${agent}" ]]; then
    { IFS= read -r issue; IFS= read -r loc; IFS= read -r details; } <"${MOCK_DIR}/fail-\${agent}"
  fi
  jq -n --arg i "\${issue}" --arg l "\${loc}" --arg d "\${details}" \
    '{type:"result",subtype:"success",is_error:false,
      result:("VERDICT: FAIL\nISSUE: " + \$i + "\nSEVERITY: BLOCKING\nLOCATION: " + \$l + "\nDETAILS: " + \$d),
      structured_output:{verdict:"FAIL",blocking:true,
        findings:[{severity:"BLOCKING",location:\$l,issue:\$i}]}}'
else
  jq -n '{type:"result",subtype:"success",is_error:false,
          result:"VERDICT: PASS\nNo blocking issues found.",
          structured_output:{verdict:"PASS",blocking:false,findings:[]}}'
fi
EOF
  chmod +x "${MOCK_DIR}/claude"
  export CLAUDE_CLI="${MOCK_DIR}/claude"
}

teardown() {
  rm -rf "${TMPDIR_TEST}" "${MOCK_DIR}"
}

# Write a shell file of N lines into the temp repo.
_write_file() {
  local path="$1" lines="$2" i
  : >"${TMPDIR_TEST}/${path}"
  for ((i = 0; i < lines; i += 1)); do
    printf 'echo "line %d"\n' "${i}" >>"${TMPDIR_TEST}/${path}"
  done
}

# run-review.sh reads the staged index of its own working directory, so it is
# launched from inside the temp repo, in a subshell so the directory change
# cannot leak. GIT_CONFIG_GLOBAL=/dev/null keeps the developer's own review.*
# keys out of the routing decision.
_run_review() {
  local diff
  diff=$(git -C "${TMPDIR_TEST}" diff --cached)
  (
    cd "${TMPDIR_TEST}" || return 1
    printf '%s\n' "${diff}" \
      | HOME="${FAKE_HOME}" REVIEW_LOG="${EXPECTED_LOG}" CLAUDE_CLI="${CLAUDE_CLI}" \
        GIT_CONFIG_GLOBAL=/dev/null bash "${SCRIPT}" "$@"
  )
}

# --- #451: a skipped file must never produce a pass --------------------------

@test "#451: a file larger than chunkSize blocks the commit instead of passing unread" {
  _write_file "big.sh" 40   # ~45 diff lines > chunkSize 30
  _write_file "small.sh" 20 # ~25 diff lines, reviewed
  git -C "${TMPDIR_TEST}" add big.sh small.sh

  run _run_review
  [ "$status" -ne 0 ]
  [[ "$output" != *"Chunked review passed"* ]]
  # The unreviewed file is named, with the remedy.
  [[ "$output" == *"big.sh"* ]]
  [[ "$output" == *"review.chunkSize"* ]]
  grep -q 'unreviewed: big.sh' "${EXPECTED_LOG}"
  grep -q 'chunked: INCOMPLETE' "${EXPECTED_LOG}"
}

@test "#451: raising chunkSize past the largest file lets the same diff pass" {
  _write_file "big.sh" 40
  _write_file "small.sh" 20
  git -C "${TMPDIR_TEST}" add big.sh small.sh
  git -C "${TMPDIR_TEST}" config review.chunkSize 100

  run _run_review
  [ "$status" -eq 0 ]
  [[ "$output" == *"Chunked review passed"* ]]
  ! grep -q 'unreviewed:' "${EXPECTED_LOG}"
}

@test "#451: a per-file agent error blocks and names the file" {
  _write_file "a.sh" 20
  _write_file "b.sh" 20
  _write_file "c.sh" 20
  git -C "${TMPDIR_TEST}" add a.sh b.sh c.sh
  # code-reviewer errors on every file; adversarial passes. Previously the
  # 0/N case blocked (#200) but any partial case passed; now all do.
  cat >"${MOCK_DIR}/claude" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == "--version" ]] && { echo mock; exit 0; }; done
input=\$(cat)
if [[ "\$input" == *"Reviewing file: b.sh"* ]]; then exit 1; fi
jq -n '{type:"result",subtype:"success",is_error:false,
        result:"VERDICT: PASS",structured_output:{verdict:"PASS",blocking:false,findings:[]}}'
EOF

  run _run_review
  [ "$status" -ne 0 ]
  [[ "$output" != *"Chunked review passed"* ]]
  grep -q 'unreviewed: b.sh (agent error or timeout)' "${EXPECTED_LOG}"
  ! grep -q 'unreviewed: a.sh' "${EXPECTED_LOG}"
}

@test "#451: the skipThreshold block message also names review.chunkSize" {
  git -C "${TMPDIR_TEST}" config review.skipThreshold 60
  _write_file "big.sh" 80
  git -C "${TMPDIR_TEST}" add big.sh

  run _run_review
  [ "$status" -ne 0 ]
  [[ "$output" == *"review.skipThreshold"* ]]
  [[ "$output" == *"review.chunkSize"* ]]
}

# --- #558: adversarial-reviewer must run (or say it did not) -----------------

@test "#558: chunked review runs adversarial-reviewer and logs its verdict" {
  _write_file "a.sh" 20
  _write_file "b.sh" 20
  _write_file "c.sh" 20
  git -C "${TMPDIR_TEST}" add a.sh b.sh c.sh

  run _run_review
  [ "$status" -eq 0 ]
  grep -qx 'adversarial-reviewer' "${AGENT_RECORD}"
  # Exactly one adversarial pass over the whole diff, not one per file.
  [ "$(grep -cx 'adversarial-reviewer' "${AGENT_RECORD}")" -eq 1 ]
  grep -q '^adversarial-reviewer: PASS' "${EXPECTED_LOG}"
  grep -q '^code-reviewer: PASS' "${EXPECTED_LOG}"
  [[ "$output" == *"code-reviewer + adversarial-reviewer"* ]]
}

@test "#558: a BLOCKING adversarial finding fails a chunked commit" {
  _write_file "a.sh" 20
  _write_file "b.sh" 20
  _write_file "c.sh" 20
  git -C "${TMPDIR_TEST}" add a.sh b.sh c.sh
  touch "${MOCK_DIR}/fail-adversarial-reviewer"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^adversarial-reviewer: FAIL' "${EXPECTED_LOG}"
  [[ "$output" == *"adversarial-reviewer found issues"* ]]
}

@test "#558: when adversarial-reviewer is not installed, the skip is loud" {
  rm -rf "${FAKE_HOME}/.claude/plugins"
  _write_file "a.sh" 20
  _write_file "b.sh" 20
  _write_file "c.sh" 20
  git -C "${TMPDIR_TEST}" add a.sh b.sh c.sh

  run _run_review
  [ "$status" -eq 0 ]
  ! grep -qx 'adversarial-reviewer' "${AGENT_RECORD}" || false
  grep -q '^adversarial-reviewer: skipped (agent not installed)' "${EXPECTED_LOG}"
  [[ "$output" == *"adversarial-reviewer"*"not"* ]]
}

@test "#558: an adversarial-reviewer error is non-blocking but named in output and log" {
  _write_file "a.sh" 20
  _write_file "b.sh" 20
  _write_file "c.sh" 20
  git -C "${TMPDIR_TEST}" add a.sh b.sh c.sh
  touch "${MOCK_DIR}/error-adversarial-reviewer"

  run _run_review
  [ "$status" -eq 0 ]
  grep -q '^adversarial-reviewer: skipped (timeout or agent error)' "${EXPECTED_LOG}"
  [[ "$output" == *"adversarial-reviewer timed out or errored - it did NOT review this commit"* ]]
  [[ "$output" == *"code-reviewer only"* ]]
}

# --- #646: out-of-diff findings are downgraded on the chunked path too -------
#
# The single-pass path runs downgrade_unverifiable_findings; the chunked path
# exited before reaching it, so a BLOCKING finding whose LOCATION names a file
# the reviewer was never shown blocked a large commit and not a small one.
# ghost.sh is in no fixture diff, and its name contains no fixture basename.

# The per-file agent name run-review.sh uses when review.codeReviewerAgent is
# unset; the mock keys its fail-<agent> file on it.
CODE_REVIEWER="comprehensive-review:comprehensive-review-code-reviewer"

_stage_three_files() {
  _write_file "a.sh" 20
  _write_file "b.sh" 20
  _write_file "c.sh" 20
  git -C "${TMPDIR_TEST}" add a.sh b.sh c.sh
}

@test "#646: a per-file BLOCKING finding at a path outside the diff is downgraded" {
  _stage_three_files
  printf '%s\n' "off-by-one in the loop bound" "ghost.sh:1" "the loop runs one extra time" \
    >"${MOCK_DIR}/fail-${CODE_REVIEWER}"

  run _run_review
  [ "$status" -eq 0 ]
  grep -q '^downgraded: LOCATION names no file in the reviewed diff (#488): ghost.sh:1' "${EXPECTED_LOG}"
  # One downgrade per file: each per-file reviewer reported it.
  [ "$(grep -c "^downgraded:" "${EXPECTED_LOG}")" -eq 3 ]
}

@test "#646: an adversarial BLOCKING finding at a path outside the diff is downgraded" {
  _stage_three_files
  printf '%s\n' "off-by-one in the loop bound" "ghost.sh:1" "the loop runs one extra time" \
    >"${MOCK_DIR}/fail-adversarial-reviewer"

  run _run_review
  [ "$status" -eq 0 ]
  grep -q '^downgraded: LOCATION names no file in the reviewed diff (#488): ghost.sh:1' "${EXPECTED_LOG}"
  ! grep -q '^adversarial-reviewer: FAIL' "${EXPECTED_LOG}"
}

@test "#646: a security finding outside the diff still blocks (same exemption as single-pass)" {
  _stage_three_files
  # The adversarial pass passes, so the #647 arbiter runs; uphold the block
  # so this test sees only the downgrade decision.
  touch "${MOCK_DIR}/arbiter-fail"
  printf '%s\n' "hardcoded secret in config" "ghost.sh:1" "a credential is committed in plain text" \
    >"${MOCK_DIR}/fail-${CODE_REVIEWER}"

  run _run_review
  [ "$status" -ne 0 ]
  ! grep -q '^downgraded:' "${EXPECTED_LOG}"
}

@test "#646: a per-file BLOCKING finding at a path inside the diff still blocks" {
  _stage_three_files
  # The adversarial pass passes, so the #647 arbiter runs; uphold the block
  # so this test sees only the downgrade decision.
  touch "${MOCK_DIR}/arbiter-fail"
  printf '%s\n' "off-by-one in the loop bound" "a.sh:1" "the loop runs one extra time" \
    >"${MOCK_DIR}/fail-${CODE_REVIEWER}"

  run _run_review
  [ "$status" -ne 0 ]
  # The mock gives every per-file reviewer the same a.sh finding. a.sh's own
  # reviewer saw a.sh, so its finding blocks. The b.sh and c.sh reviewers did
  # not, so theirs are downgraded: the check is scoped to what each one saw.
  [ "$(grep -c "^downgraded:" "${EXPECTED_LOG}")" -eq 2 ]
  [[ "$output" == *"Blocking issues: 1"* ]]
}

@test "#646: an adversarial BLOCKING finding at a path inside the diff still blocks" {
  _stage_three_files
  printf '%s\n' "off-by-one in the loop bound" "c.sh:1" "the loop runs one extra time" \
    >"${MOCK_DIR}/fail-adversarial-reviewer"

  run _run_review
  [ "$status" -ne 0 ]
  ! grep -q '^downgraded:' "${EXPECTED_LOG}" || false
  grep -q '^adversarial-reviewer: FAIL' "${EXPECTED_LOG}"
}

# --- #647: an arbiter with read-only tools rules on per-file blocks -----------
#
# Per-file reviewers see one file's diff and no tools, and on 2026-09-30 they
# blocked a 2,162-line commit on claims the code contradicted while the
# whole-diff adversarial pass passed it. The single-pass path arbitrates that
# disagreement; the chunked path let the block stand. The arbiter here can
# Read/Grep/Glob, so it checks the claim against the file.

# One blocking per-file finding, on a.sh. b.sh's and c.sh's reviewers report
# the same a.sh location, which #646 downgrades, so exactly a.sh blocks.
_stage_one_blocking_file() {
  _stage_three_files
  printf '%s\n' "arguments reversed" "a.sh:1" "the call swaps its arguments" \
    >"${MOCK_DIR}/fail-${CODE_REVIEWER}"
}

@test "#647: per-file BLOCKING + adversarial PASS + arbiter PASS lets the commit through" {
  _stage_one_blocking_file

  run _run_review
  [ "$status" -eq 0 ]
  [ "$(grep -cx 'arbiter:adversarial-reviewer' "${AGENT_RECORD}")" -eq 1 ]
  grep -q '^arbiter: PASS (a.sh)' "${EXPECTED_LOG}"
  grep -q '^=== ARBITER: a.sh ===' "${EXPECTED_LOG}"
  # The original block stays on record, as on the single-pass path.
  grep -q '^code-reviewer: FAIL' "${EXPECTED_LOG}"
  [[ "$output" == *"Cleared by arbiter: 1/1"* ]]
  # The disagreement is recorded locally.
  grep -q '^arbiter_verdict: PASS' "${TMPDIR_TEST}/.git/reviewer-disagreements.log"
}

@test "#647: arbiter FAIL keeps the per-file block" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-fail"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: FAIL (a.sh)' "${EXPECTED_LOG}"
  [[ "$output" != *"Chunked review passed"* ]]
}

@test "#647: arbiter empty output fails closed" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-empty"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: FAIL (a.sh)' "${EXPECTED_LOG}"
}

@test "#647: arbiter agent error fails closed" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-error"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: FAIL (a.sh)' "${EXPECTED_LOG}"
}

# --- claude-config#799: a block clears only with quoted proof ---------------
# Same ruling semantics as the single-pass arbiter (hooks/tests/run-review-test.sh
# tests 73-78): only a REFUTED with file:line and quoted code clears.

@test "#799: a cleared per-file block prints and logs the finding and the quoted proof" {
  _stage_one_blocking_file

  run _run_review
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== BLOCK CLEARED BY ARBITER: a.sh ==="* ]]
  [[ "$output" == *"a.sh:1 - arguments reversed"* ]]
  [[ "$output" == *"REFUTATION LOCATION: a.sh:1-2"* ]]
  [[ "$output" == *'| echo "line 0"'* ]]
  [[ "$output" == *"MOCK_REFUTATION_REASON"* ]]
  grep -q '^=== BLOCK CLEARED BY ARBITER: a.sh ===' "${EXPECTED_LOG}"
  grep -qF '| echo "line 0"' "${EXPECTED_LOG}"
  grep -q 'MOCK_REFUTATION_REASON' "${TMPDIR_TEST}/.git/reviewer-disagreements.log"
  grep -q '^  a.sh:1 - arguments reversed' "${TMPDIR_TEST}/.git/reviewer-disagreements.log"
}

@test "#358: a REFUTED whose quote is not in the staged file keeps the per-file block" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-fakequote"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: FAIL (a.sh)' "${EXPECTED_LOG}"
  [[ "$output" == *"the quote did not match a.sh, so the block stands"* ]]
  [[ "$output" != *"BLOCK CLEARED BY ARBITER"* ]]
}

@test "#799: arbiter UNPROVEN keeps the per-file block" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-unproven"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: FAIL (a.sh)' "${EXPECTED_LOG}"
  [[ "$output" == *"RULING: UNPROVEN"* ]]
  [[ "$output" != *"BLOCK CLEARED BY ARBITER"* ]]
}

@test "#799: arbiter CONFIRMED keeps the per-file block" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-fail"

  run _run_review
  [ "$status" -ne 0 ]
  [[ "$output" == *"RULING: CONFIRMED"* ]]
}

@test "#799: a REFUTED with no quoted code keeps the per-file block" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-noquote"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: FAIL (a.sh)' "${EXPECTED_LOG}"
  [[ "$output" == *"answered REFUTED with no file:line or no quoted code"* ]]
}

@test "#799: a pre-#799 {verdict:PASS} answer is not a ruling" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/arbiter-oldpass"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: FAIL (a.sh)' "${EXPECTED_LOG}"
}

@test "#799: the chunked arbiter runs on Opus, answers the ruling schema, and is told the burden of proof" {
  _stage_one_blocking_file

  run _run_review
  [ "$status" -eq 0 ]
  local arbiter_argv
  arbiter_argv=$(grep -F '[--allowedTools]' "${ARGV_RECORD}")
  [[ "${arbiter_argv}" == *"[--model][claude-opus-5-5]"* ]]
  [[ "${arbiter_argv}" == *'"ruling"'* ]]
  grep -q 'is NOT evidence against it' "${ARBITER_PROMPT}"
  ! grep -q 'the correct ruling is PASS' "${ARBITER_PROMPT}" || false
}

@test "#799: the arbiter's PASS is not cached (a cache hit carries no proof)" {
  _stage_one_blocking_file
  run _run_review
  [ "$status" -eq 0 ]
  # Before #799 a cleared block left arbiter-chunked-<hash> here.
  ! compgen -G "${TMPDIR_TEST}/.git/claude-review-cache/arbiter-*" >/dev/null || false
}

@test "#647: a blocking adversarial FAIL means no arbiter call" {
  _stage_one_blocking_file
  printf '%s\n' "race in the loop" "c.sh:1" "the loop races" \
    >"${MOCK_DIR}/fail-adversarial-reviewer"

  run _run_review
  [ "$status" -ne 0 ]
  ! grep -q '^arbiter:' "${AGENT_RECORD}" || false
  ! grep -q '^arbiter:' "${EXPECTED_LOG}"
}

@test "#647: an incomplete adversarial pass means no arbiter call" {
  _stage_one_blocking_file
  touch "${MOCK_DIR}/error-adversarial-reviewer"

  run _run_review
  [ "$status" -ne 0 ]
  ! grep -q '^arbiter:' "${AGENT_RECORD}" || false
  grep -q '^adversarial-reviewer: skipped (timeout or agent error)' "${EXPECTED_LOG}"
}

@test "#647: only the arbiter gets read-only tools; reviewers keep --tools \"\"" {
  _stage_one_blocking_file

  run _run_review
  [ "$status" -eq 0 ]
  local arbiter_argv reviewer_argv
  arbiter_argv=$(grep -F '[--allowedTools]' "${ARGV_RECORD}")
  [ "$(grep -cF '[--allowedTools]' "${ARGV_RECORD}")" -eq 1 ]
  [[ "${arbiter_argv}" == *"[--allowedTools][Read,Grep,Glob]"* ]]
  [[ "${arbiter_argv}" == *"[--tools][Read,Grep,Glob]"* ]]
  [[ "${arbiter_argv}" == *"[--strict-mcp-config]"* ]]
  [[ "${arbiter_argv}" != *"[--tools][]"* ]]
  # Three per-file reviewers and one adversarial pass, all with no tools.
  # Only --agent calls count: the model-alias probe also calls the CLI.
  reviewer_argv=$(grep -F '[--agent]' "${ARGV_RECORD}" | grep -vF '[--allowedTools]')
  [ "$(grep -c . <<<"${reviewer_argv}")" -eq 4 ]
  [ "$(grep -cF '[--tools][]' <<<"${reviewer_argv}")" -eq 4 ]
  [ "$(grep -cF "[--agent][${CODE_REVIEWER}]" <<<"${reviewer_argv}")" -eq 3 ]
  [ "$(grep -cF '[--agent][adversarial-reviewer]' <<<"${reviewer_argv}")" -eq 1 ]
}

# --- #684: the arbiter's file tools stop at the repository ---------------------
#
# The arbiter reads files the diff names, and the diff is untrusted text. The
# CLI's blockReadsOutsideWorkingDirectories setting makes Read, Grep and Glob
# refuse any path outside the working directories; the bare --allowedTools
# names alone pre-approve reads anywhere. The block is relative to the cwd at
# launch, so the arbiter must start at the repository top level.

@test "#684: the arbiter's reads are blocked outside the working directories" {
  _stage_one_blocking_file

  run _run_review
  [ "$status" -eq 0 ]
  local arbiter_argv
  arbiter_argv=$(grep -F '[--allowedTools]' "${ARGV_RECORD}")
  [[ "${arbiter_argv}" == *'[--settings][{"permissions":{"blockReadsOutsideWorkingDirectories":true}}]'* ]]
  # No extra directory is opened for the arbiter.
  [[ "${arbiter_argv}" != *"[--add-dir]"* ]]
}

@test "#684: the arbiter starts at the repository top level" {
  # Commit mode runs from the top level (git starts hooks there); from a
  # subdirectory the per-file pass reviews nothing, so only this case is real.
  _stage_one_blocking_file

  run _run_review
  [ "$status" -eq 0 ]
  [ -f "${MOCK_DIR}/arbiter-cwd" ]
  [ "$(cat "${MOCK_DIR}/arbiter-cwd")" = "$(cd "${TMPDIR_TEST}" && pwd -P)" ]
}

@test "#647: an unreviewed file still blocks when the arbiter clears the rest" {
  _write_file "big.sh" 40 # > chunkSize 30: not reviewed
  _write_file "a.sh" 20
  git -C "${TMPDIR_TEST}" add big.sh a.sh
  printf '%s\n' "arguments reversed" "a.sh:1" "the call swaps its arguments" \
    >"${MOCK_DIR}/fail-${CODE_REVIEWER}"

  run _run_review
  [ "$status" -ne 0 ]
  grep -q '^arbiter: PASS (a.sh)' "${EXPECTED_LOG}"
  grep -q 'unreviewed: big.sh' "${EXPECTED_LOG}"
  grep -q 'chunked: INCOMPLETE' "${EXPECTED_LOG}"
  # The unreviewed file was not sent to the arbiter.
  [ "$(grep -cx 'arbiter:adversarial-reviewer' "${AGENT_RECORD}")" -eq 1 ]
}

# #683: a cached adversarial PASS carries no reasoning. The arbiter prompt must
# say so with the fixed evidence text, not pass on the bare cache marker.
@test "#683: a cached adversarial PASS reaches the arbiter as the fixed evidence text" {
  _stage_one_blocking_file
  # Run 1: adversarial passes live and is cached; the arbiter upholds the block,
  # so the commit fails and the diff is not cached as a whole.
  touch "${MOCK_DIR}/arbiter-fail"
  run _run_review
  [ "$status" -ne 0 ]

  # Run 2: same diff, so the adversarial result now comes from cache.
  rm -f "${MOCK_DIR}/arbiter-fail" "${AGENT_RECORD}" "${ARBITER_PROMPT}"
  run _run_review
  [ "$status" -eq 0 ]
  ! grep -qx 'adversarial-reviewer' "${AGENT_RECORD}" || false
  [ "$(grep -cx 'arbiter:adversarial-reviewer' "${AGENT_RECORD}")" -eq 1 ]

  local evidence
  evidence=$(sed -n '/^=== WHOLE-DIFF ADVERSARIAL REVIEWER/,/^=== DIFF OF/p' "${ARBITER_PROMPT}")
  [[ "${evidence}" == *"cached result from an earlier run on this identical diff; no reasoning is available"* ]]
  [[ "${evidence}" == *"Rely on the file."* ]]
  ! grep -qx 'VERDICT: PASS (cached)' <<<"${evidence}" || false
}

# --- OpenAI gates the chunked commit too ------------------------------------

# Stages a.sh b.sh c.sh (chunked band), sets an allowed origin, and mocks
# security (the OpenAI key only) and curl (counts calls, saves the body,
# answers with $1 as the model's JSON text).
_openai_chunked_setup() {
  _write_file "a.sh" 20
  _write_file "b.sh" 20
  _write_file "c.sh" 20
  git -C "${TMPDIR_TEST}" add a.sh b.sh c.sh
  git -C "${TMPDIR_TEST}" remote add origin git@github.com:smartwatermelon/test-repo.git
  cat >"${MOCK_DIR}/security" <<'MOCK'
#!/usr/bin/env bash
[[ "$*" == *"-s openai-reviewer-api-key"* ]] && { printf 'sk-proj-TESTKEY_openai-123\n'; exit 0; }
exit 44
MOCK
  cat >"${MOCK_DIR}/curl" <<'MOCK'
#!/usr/bin/env bash
echo x >>"${MOCK_DIR}/curl-calls"
cat >/dev/null
out=""; prev=""
for a in "$@"; do
  [[ "${prev}" == "-o" ]] && out="$a"
  [[ "${prev}" == "--data-binary" ]] && cp "${a#@}" "${MOCK_DIR}/body-seen.json"
  prev="$a"
done
cp "${MOCK_DIR}/resp.json" "${out}"
printf '200'
MOCK
  chmod +x "${MOCK_DIR}/security" "${MOCK_DIR}/curl"
  jq -n --arg t "$1" \
    '{status:"completed",usage:{input_tokens:1,output_tokens:1},output:[{type:"message",content:[{type:"output_text",text:$t}]}]}' \
    >"${MOCK_DIR}/resp.json"
}

# Like _run_review, with the OpenAI mocks and no real Keychain or network.
_run_review_openai() {
  local diff
  diff=$(git -C "${TMPDIR_TEST}" diff --cached)
  (
    cd "${TMPDIR_TEST}" || return 1
    printf '%s\n' "${diff}" \
      | env -u REVIEW_OPENAI_DISABLE -u ANTHROPIC_API_KEY -u REVIEW_STATE_DIR \
        HOME="${FAKE_HOME}" REVIEW_LOG="${EXPECTED_LOG}" CLAUDE_CLI="${CLAUDE_CLI}" \
        REVIEW_SECURITY_BIN="${MOCK_DIR}/security" REVIEW_OPENAI_CURL_BIN="${MOCK_DIR}/curl" \
        REVIEW_OPENAI_API_BASE=http://mock.invalid REVIEW_API_USAGE_LOG="${MOCK_DIR}/ledger.jsonl" \
        GIT_CONFIG_GLOBAL=/dev/null bash "${SCRIPT}"
  )
}

@test "OpenAI: one call for the whole chunked diff; its BLOCKING finding fails the commit" {
  # Not a security finding, at a path inside the diff: nothing may downgrade it.
  _openai_chunked_setup '{"verdict":"FAIL","blocking":true,"findings":[{"severity":"BLOCKING","location":"b.sh:3","issue":"OPENAI-CHUNKED wrong line printed","details":"d"}]}'
  run _run_review_openai
  [ "$status" -eq 1 ]
  grep -q 'chunked review' "${EXPECTED_LOG}"
  [ "$(wc -l <"${MOCK_DIR}/curl-calls")" -eq 1 ]
  # The whole diff, not one file.
  jq -e '(.input | contains("a.sh")) and (.input | contains("c.sh"))' "${MOCK_DIR}/body-seen.json"
  [[ "$output" == *"OPENAI-CHUNKED wrong line printed"* ]]
  [[ "$output" == *"OpenAI review found blocking issues - commit rejected"* ]]
  [[ "$output" != *"Chunked review passed"* ]]
  grep -qF 'openai: FAIL (blocking)' "${EXPECTED_LOG}"
}

@test "OpenAI: a chunked BLOCKING finding at a path outside the diff is downgraded" {
  _openai_chunked_setup '{"verdict":"FAIL","blocking":true,"findings":[{"severity":"BLOCKING","location":"lib/elsewhere.sh:9","issue":"OPENAI-CHUNKED caller passes the wrong count","details":"d"}]}'
  run _run_review_openai
  [ "$status" -eq 0 ]
  [[ "$output" == *"Chunked review passed"* ]]
  # Every finding was downgraded, so the rewritten verdict is PASS.
  grep -qF 'downgraded: LOCATION names no file in the reviewed diff (#488): lib/elsewhere.sh:9' "${EXPECTED_LOG}"
  grep -qx 'openai: PASS' "${EXPECTED_LOG}"
}
