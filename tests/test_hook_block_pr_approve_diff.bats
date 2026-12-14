#!/usr/bin/env bats
# Differential test of the pr-approve early allow (#858, #930).

# Baseline: the hook minus its early-allow line. An untagged record must get its verdict.

HOOK="${BATS_TEST_DIRNAME}/../scripts/hook-block-pr-approve.sh"
FIX="${BATS_TEST_DIRNAME}/fixtures/pr-approve-diff"
ALLOW_LINE='if (is_allowlisted); then exit 0; fi'

setup() {
  TMP_HOME="$(mktemp -d)"
  export HOME="${TMP_HOME}"
  mkdir -p "${HOME}/.claude"
  BASE="${TMP_HOME}/base.sh"
  grep -vxF "${ALLOW_LINE}" "${HOOK}" >"${BASE}"
}

teardown() {
  rm -rf "${TMP_HOME}"
}

# Exit code of hook $1 for command $2.
verdict() {
  local rc=0
  jq -n --arg c "$2" '{tool_input:{command:$c}}' | bash "$1" >/dev/null 2>&1 || rc=$?
  printf '%s' "${rc}"
}

# Records in file $1, separated by a line "----", into the array RECS.
load_records() {
  local line rec=""
  RECS=()
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" == "----" ]]; then
      RECS+=("${rec%$'\n'}")
      rec=""
    else
      rec+="${line}"$'\n'
    fi
  done <"$1"
  [[ -z "${rec}" ]] || RECS+=("${rec%$'\n'}")
}

@test "the baseline differs from the hook by exactly the early-allow line" {
  [ "$(grep -cxF "${ALLOW_LINE}" "${HOOK}")" -eq 1 ]
  [ "$(diff "${HOOK}" "${BASE}" | grep -c '^<')" -eq 1 ]
  [ "$(diff "${HOOK}" "${BASE}" | grep -c '^>')" -eq 0 ]
}

@test "every allowlisted record passes the new hook" {
  local c bad=0
  load_records "${FIX}/allowlisted.txt"
  [ "${#RECS[@]}" -ge 9 ]
  for c in "${RECS[@]}"; do
    if [[ "$(verdict "${HOOK}" "${c}")" != 0 ]]; then
      echo "not allowed: ${c}"
      bad=$((bad + 1))
    fi
  done
  [ "${bad}" -eq 0 ]
}

@test "every untagged record gets the baseline's verdict" {
  local f c t new old bad=0 blocked=0 total=0 tagged=0 is_tag
  load_records "${FIX}/allowlisted.txt"
  local -a tags=("${RECS[@]}")
  for f in corpus-934.txt near-miss.txt; do
    load_records "${FIX}/${f}"
    for c in "${RECS[@]}"; do
      total=$((total + 1))
      is_tag=0
      for t in "${tags[@]}"; do [[ "${t}" != "${c}" ]] || is_tag=1; done
      if ((is_tag)); then
        tagged=$((tagged + 1))
        continue
      fi
      new="$(verdict "${HOOK}" "${c}")"
      old="$(verdict "${BASE}" "${c}")"
      [[ "${old}" == 0 ]] || blocked=$((blocked + 1))
      if [[ "${new}" != "${old}" ]]; then
        echo "differs (new=${new} base=${old}): ${c:0:200}"
        bad=$((bad + 1))
      fi
    done
  done
  echo "records=${total} tagged=${tagged} base-blocked=${blocked} differ=${bad}"
  [ "${total}" -ge 200 ]
  [ "${bad}" -eq 0 ]
}

# The #934 corpus held this record at full size; the fixture keeps ten lines of it.
@test "long records get the baseline's verdict" {
  local c a
  c="gh api repos/o/r/pulls/7/reviews"
  for ((a = 0; a < 1500; a++)); do c+=$'\n'"echo a"; done
  [ "$(verdict "${HOOK}" "${c}")" = "$(verdict "${BASE}" "${c}")" ]
  c="gh api repos/o/r/pulls/7/reviews --jq '$(printf '%4000s' '' | tr ' ' x)'"
  [ "$(verdict "${HOOK}" "${c}")" = "$(verdict "${BASE}" "${c}")" ]
}
