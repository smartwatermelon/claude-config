#!/usr/bin/env bats
# Tests for hooks/guard-skip.sh, the human-only 30-minute skip for one crashed guard.
# Run: bats tests/test_guard_skip.bats
#
# HOME is a temp dir, so the state lands in a throwaway merge-locks/guard-skips/.

SCRIPT="${BATS_TEST_DIRNAME}/../hooks/guard-skip.sh"

setup() {
  unset BASH_ENV
  unset CDPATH
  TMP_HOME="$(mktemp -d)"
  readonly TMP_HOME
  export HOME="${TMP_HOME}"
  SKIPS="${TMP_HOME}/.claude/merge-locks/guard-skips"
}

teardown() {
  rm -rf "${TMP_HOME}"
}

@test "skip writes a skip file and a ledger row for a dispatcher hook" {
  run bash "${SCRIPT}" skip hook-block-no-verify.sh "regex broke in #999"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"30 minutes"* ]]
  [ -f "${SKIPS}/hook-block-no-verify.sh.skip" ]
  grep -qx 'HOOK=hook-block-no-verify.sh' "${SKIPS}/hook-block-no-verify.sh.skip"
  grep -qE '^TIMESTAMP=[0-9]+$' "${SKIPS}/hook-block-no-verify.sh.skip"
  grep -q $'\tskip\thook-block-no-verify.sh\t1800\t' "${SKIPS}/ledger.tsv"
}

@test "the skip file is not writable by group or others" {
  run bash "${SCRIPT}" skip hook-block-no-verify.sh "r"
  [ "${status}" -eq 0 ]
  [ -z "$(find "${SKIPS}/hook-block-no-verify.sh.skip" -perm -020 -o -perm -002)" ]
}

@test "skip refuses a name that is not in the dispatcher's hook list" {
  run bash "${SCRIPT}" skip hook-block-nope.sh "r"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not a guard"* ]]
  [ ! -e "${SKIPS}/hook-block-nope.sh.skip" ]
}

@test "skip refuses a path-like name" {
  run bash "${SCRIPT}" skip ../hook-block-no-verify.sh "r"
  [ "${status}" -eq 1 ]
}

@test "skip refuses the guards that protect the skip and merge-lock state" {
  for name in hook-block-gate-dir-write.sh hook-block-merge-lock-authorize.sh; do
    run bash "${SCRIPT}" skip "${name}" "r"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"cannot be skipped"* ]]
    [ ! -e "${SKIPS}/${name}.skip" ]
  done
}

@test "skip needs a reason" {
  run bash "${SCRIPT}" skip hook-block-no-verify.sh ""
  [ "${status}" -eq 1 ]
  [ ! -e "${SKIPS}/hook-block-no-verify.sh.skip" ]
}

@test "a tab or newline in the reason cannot break the ledger row" {
  run bash "${SCRIPT}" skip hook-block-no-verify.sh $'a\tb\nc'
  [ "${status}" -eq 0 ]
  [ "$(grep -vc '^#' "${SKIPS}/ledger.tsv")" -eq 1 ]
}

@test "a skip file that cannot be written leaves a skip-failed row" {
  bash "${SCRIPT}" skip hook-block-pr-approve.sh "r" >/dev/null
  chmod 500 "${SKIPS}"
  run bash "${SCRIPT}" skip hook-block-no-verify.sh "r"
  chmod 700 "${SKIPS}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT granted"* ]]
  grep -q $'\tskip-failed\thook-block-no-verify.sh\t' "${SKIPS}/ledger.tsv"
}

@test "list shows an active skip with its time left" {
  bash "${SCRIPT}" skip hook-block-no-verify.sh "broke" >/dev/null
  run bash "${SCRIPT}" list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"hook-block-no-verify.sh"*"broke"*"m left"* ]]
}

@test "list purges an expired skip" {
  mkdir -p "${SKIPS}"
  printf 'HOOK=hook-block-no-verify.sh\nTIMESTAMP=%s\n' "$(($(date +%s) - 1900))" \
    >"${SKIPS}/hook-block-no-verify.sh.skip"
  run bash "${SCRIPT}" list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"(none)"* ]]
  [ ! -e "${SKIPS}/hook-block-no-verify.sh.skip" ]
}

@test "list purges a future-dated skip, which the dispatcher also ignores" {
  mkdir -p "${SKIPS}"
  printf 'HOOK=hook-block-no-verify.sh\nTIMESTAMP=%s\n' "$(($(date +%s) + 3600))" \
    >"${SKIPS}/hook-block-no-verify.sh.skip"
  run bash "${SCRIPT}" list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"(none)"* ]]
}

@test "list removes skip files the dispatcher would ignore" {
  mkdir -p "${SKIPS}"
  now="$(date +%s)"
  printf 'HOOK=hook-block-other.sh\nTIMESTAMP=%s\n' "${now}" >"${SKIPS}/hook-block-no-verify.sh.skip"
  printf 'HOOK=hook-block-pr-approve.sh\nTIMESTAMP=%s\n' "${now}" >"${SKIPS}/hook-block-pr-approve.sh.skip"
  chmod 666 "${SKIPS}/hook-block-pr-approve.sh.skip"
  ln -s "${SKIPS}/hook-block-pr-approve.sh.skip" "${SKIPS}/hook-block-gh-auth.sh.skip"
  printf 'HOOK=hook-block-gate-dir-write.sh\nTIMESTAMP=%s\n' "${now}" >"${SKIPS}/hook-block-gate-dir-write.sh.skip"
  run bash "${SCRIPT}" list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"(none)"* ]]
  [ -z "$(find "${SKIPS}" -name '*.skip')" ]
}

@test "clear removes one skip and logs it" {
  bash "${SCRIPT}" skip hook-block-no-verify.sh "r" >/dev/null
  bash "${SCRIPT}" skip hook-block-pr-approve.sh "r" >/dev/null
  run bash "${SCRIPT}" clear hook-block-no-verify.sh
  [ "${status}" -eq 0 ]
  [ ! -e "${SKIPS}/hook-block-no-verify.sh.skip" ]
  [ -e "${SKIPS}/hook-block-pr-approve.sh.skip" ]
  grep -q $'\tclear\thook-block-no-verify.sh\t' "${SKIPS}/ledger.tsv"
}

@test "clear with no name removes every skip" {
  bash "${SCRIPT}" skip hook-block-no-verify.sh "r" >/dev/null
  bash "${SCRIPT}" skip hook-block-pr-approve.sh "r" >/dev/null
  run bash "${SCRIPT}" clear
  [ "${status}" -eq 0 ]
  [ -z "$(find "${SKIPS}" -name '*.skip')" ]
}

@test "an unknown subcommand prints usage and fails" {
  run bash "${SCRIPT}" grant hook-block-no-verify.sh "r"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Usage"* ]]
}
