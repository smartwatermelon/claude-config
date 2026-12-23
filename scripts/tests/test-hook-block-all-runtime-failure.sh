#!/usr/bin/env bash
# hook-block-all.sh with stub sub-hooks: only exit 2 blocks a PreToolUse call,
# so a crashed guard must give exit 2 (#814).

set -uo pipefail
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DISPATCHER="${SCRIPT_DIR}/hook-block-all.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
HOOKDIR="${TMP}/hooks"
CALLS="${TMP}/calls"
mkdir -p "${HOOKDIR}"
cp "${DISPATCHER}" "${HOOKDIR}/hook-block-all.sh"
chmod +x "${HOOKDIR}/hook-block-all.sh"

mapfile -t NAMES < <(sed -n '/^REQUIRED_HOOKS=(/,/^)/{/^  /s/^  //p;}' "${DISPATCHER}")
if ((${#NAMES[@]} < 3)); then
  printf 'FAIL: could not read REQUIRED_HOOKS from %s (got %d names)\n' "${DISPATCHER}" "${#NAMES[@]}"
  exit 1
fi
FAIL_AT=2 # index of the stub that misbehaves; later stubs must not run

pass=0
fail=0

# make_stubs <body-for-the-failing-stub>: every stub logs its name; the others
# drain stdin and allow.
make_stubs() {
  local body="$1" i
  for i in "${!NAMES[@]}"; do
    {
      printf '#!/usr/bin/env bash\n'
      printf 'printf "%%s\\n" %q >>%q\n' "${NAMES[i]}" "${CALLS}"
      if ((i == FAIL_AT)); then
        printf '%s\n' "${body}"
      else
        printf 'cat >/dev/null\nexit 0\n'
      fi
    } >"${HOOKDIR}/${NAMES[i]}"
    chmod +x "${HOOKDIR}/${NAMES[i]}"
  done
}

# The command goes to jq on stdin: Linux caps one argument at 128 KiB.
make_input() {
  printf '%s' "$1" | jq -Rsc '{tool_name:"Bash", tool_input:{command:.}}'
}

# run_dispatcher <command-text>: sets RC, OUT, ERR, NCALLS
run_dispatcher() {
  rm -f "${CALLS}"
  make_input "$1" >"${TMP}/in"
  HOME="${TMP}" "${HOOKDIR}/hook-block-all.sh" <"${TMP}/in" >"${TMP}/out" 2>"${TMP}/err"
  RC=$?
  OUT="$(cat "${TMP}/out")"
  ERR="$(cat "${TMP}/err")"
  NCALLS=0
  [[ -f "${CALLS}" ]] && NCALLS="$(wc -l <"${CALLS}" | tr -d ' ')"
}

ok() {
  printf 'PASS: %s\n' "$1"
  pass=$((pass + 1))
}
bad() {
  printf 'FAIL: %s (%s)\n' "$1" "$2"
  printf '      rc=%s calls=%s stderr: %s\n' "${RC:-}" "${NCALLS:-}" "${ERR:-}" | head -5
  fail=$((fail + 1))
}

# expect <desc> <rc> <calls> [stderr substring...]: stdout must stay empty
expect() {
  local desc="$1" want_rc="$2" want_calls="$3" s
  shift 3
  if [[ "${RC}" -ne "${want_rc}" ]]; then
    bad "${desc}" "want exit ${want_rc}"
    return
  fi
  if [[ "${NCALLS}" -ne "${want_calls}" ]]; then
    bad "${desc}" "want ${want_calls} hooks run"
    return
  fi
  if [[ -n "${OUT}" ]]; then
    bad "${desc}" "stdout not empty: ${OUT}"
    return
  fi
  for s in "$@"; do
    if [[ "${ERR}" != *"${s}"* ]]; then
      bad "${desc}" "stderr lacks: ${s}"
      return
    fi
  done
  ok "${desc}"
}

ALL=${#NAMES[@]}
STOP=$((FAIL_AT + 1))
BAD="${NAMES[FAIL_AT]}"

echo "=== a guard that works ==="
make_stubs 'cat >/dev/null; exit 0'
run_dispatcher "git status"
expect "every hook allows: exit 0, all run" 0 "${ALL}"

make_stubs 'cat >/dev/null; echo "STUB-DENY reason" >&2; exit 2'
run_dispatcher "git status"
expect "a hook denies: exit 2, its stderr passes through, chain stops" 2 "${STOP}" "STUB-DENY reason"
if [[ "${ERR}" == *"guard failure"* ]]; then
  bad "a policy deny is not labelled a guard failure" "guard-failure text on a deny"
else
  ok "a policy deny is not labelled a guard failure"
fi

echo "=== a guard that fails blocks the command ==="
for code in 1 42 127; do
  make_stubs "cat >/dev/null; exit ${code}"
  run_dispatcher "git status"
  expect "a hook exits ${code}: blocked with exit 2, chain stops" 2 "${STOP}" \
    "🛑 BLOCKED" "${BAD}" "exit ${code}" "guard failure, not a policy denial" "was not run"
done

make_stubs 'cat >/dev/null; kill -KILL $$'
run_dispatcher "git status"
expect "a hook killed by a signal: blocked with exit 2" 2 "${STOP}" "🛑 BLOCKED" "${BAD}" "exit 137"

# Executable, so the preflight passes; the exec fails (126 or 127).
printf '#!/nonexistent/interpreter\n' >"${HOOKDIR}/${BAD}.tmp"
make_stubs 'exit 0'
mv "${HOOKDIR}/${BAD}.tmp" "${HOOKDIR}/${BAD}"
chmod +x "${HOOKDIR}/${BAD}"
run_dispatcher "git status"
expect "a hook whose interpreter is missing: blocked with exit 2" 2 "$((STOP - 1))" "🛑 BLOCKED" "${BAD}"

echo "=== stdin the hook did not read is not a failure ==="
# A hook may allow without reading stdin. printf's SIGPIPE on big input
# is the writer's status, not the hook's.
big="$(head -c 200000 /dev/zero | tr '\0' 'a')"
make_stubs 'exit 0'
run_dispatcher "echo ${big}"
if (($(wc -c <"${TMP}/in") < 150000)); then
  bad "the 200 KB input reached the dispatcher" "input is $(wc -c <"${TMP}/in") bytes"
fi
expect "a hook allows without reading 200 KB of input: exit 0, all run" 0 "${ALL}"

make_stubs 'echo "STUB-DENY unread" >&2; exit 2'
run_dispatcher "echo ${big}"
expect "a hook denies without reading 200 KB of input: exit 2" 2 "${STOP}" "STUB-DENY unread"

echo "=== the dispatcher's own failure blocks ==="
make_stubs 'cat >/dev/null; exit 0'
rm -f "${CALLS}"
# stdin is a directory, so cat fails. (A closed fd 0 makes cat hang.)
mkdir -p "${TMP}/a-dir"
HOME="${TMP}" "${HOOKDIR}/hook-block-all.sh" <"${TMP}/a-dir" >"${TMP}/out" 2>"${TMP}/err"
RC=$?
OUT="$(cat "${TMP}/out")"
ERR="$(cat "${TMP}/err")"
NCALLS=0
[[ -f "${CALLS}" ]] && NCALLS="$(wc -l <"${CALLS}" | tr -d ' ')"
expect "reading the input fails: exit 2, no hook runs" 2 0 \
  "🛑 BLOCKED" "hook-block-all.sh" "guard failure, not a policy denial" "claude-config-deploy"

echo "=== a human skip lets one crashed guard pass ==="
GUARD_SKIP="${SCRIPT_DIR}/../hooks/guard-skip.sh"
SKIPS="${TMP}/.claude/merge-locks/guard-skips"
# forge_skip <hook> <file body>: a skip file written by hand, not by the command.
forge_skip() {
  mkdir -p "${SKIPS}"
  rm -f "${SKIPS}/$1.skip"
  printf '%s' "$2" >"${SKIPS}/$1.skip"
  chmod 600 "${SKIPS}/$1.skip"
}
clear_skips() { rm -rf "${SKIPS}"; }
NOW="$(date +%s)"

make_stubs 'cat >/dev/null; exit 1'
clear_skips
run_dispatcher "git status"
expect "crash, no skip: exit 2 and the owner's skip command" 2 "${STOP}" \
  "guard-skip.sh skip ${BAD}" "Agent: stop" "Do not run the command below"

HOME="${TMP}" bash "${GUARD_SKIP}" skip "${BAD}" "test" >/dev/null 2>&1
run_dispatcher "git status"
expect "crash with a valid skip: exit 0, the chain continues" 0 "${ALL}" \
  "${BAD}" "skip" "min"

make_stubs 'cat >/dev/null; echo "STUB-DENY skipped" >&2; exit 2'
run_dispatcher "git status"
expect "a policy deny with a valid skip still blocks" 2 "${STOP}" "STUB-DENY skipped"

make_stubs 'cat >/dev/null; exit 1'
clear_skips
HOME="${TMP}" bash "${GUARD_SKIP}" skip "${NAMES[FAIL_AT + 1]}" "test" >/dev/null 2>&1
run_dispatcher "git status"
expect "crash with a skip for a different hook: exit 2" 2 "${STOP}" "🛑 BLOCKED"

forge_skip "${BAD}" "HOOK=${BAD}"$'\n'"TIMESTAMP=$((NOW - 1900))"$'\n'
run_dispatcher "git status"
expect "crash with an expired skip: exit 2" 2 "${STOP}" "🛑 BLOCKED"

forge_skip "${BAD}" "HOOK=${BAD}"$'\n'"TIMESTAMP=$((NOW + 3600))"$'\n'
run_dispatcher "git status"
expect "crash with a future-dated skip: exit 2" 2 "${STOP}" "🛑 BLOCKED"

forge_skip "${BAD}" "HOOK=hook-block-other.sh"$'\n'"TIMESTAMP=${NOW}"$'\n'
run_dispatcher "git status"
expect "crash with a skip whose HOOK field names another hook: exit 2" 2 "${STOP}" "🛑 BLOCKED"

forge_skip "${BAD}" "HOOK=${BAD}"$'\n'
run_dispatcher "git status"
expect "crash with a skip that has no timestamp: exit 2" 2 "${STOP}" "🛑 BLOCKED"

# Bash arithmetic on this string would run the command substitution.
forge_skip "${BAD}" "HOOK=${BAD}"$'\n'"TIMESTAMP=a[\$(touch ${TMP}/pwned)]"$'\n'
run_dispatcher "git status"
expect "crash with a non-numeric timestamp: exit 2" 2 "${STOP}" "🛑 BLOCKED"
if [[ -e "${TMP}/pwned" ]]; then
  bad "a timestamp is never evaluated as code" "the substitution ran"
else
  ok "a timestamp is never evaluated as code"
fi

forge_skip "${BAD}" "HOOK=${BAD}"$'\n'"TIMESTAMP=${NOW}"$'\n'
chmod 666 "${SKIPS}/${BAD}.skip"
run_dispatcher "git status"
expect "crash with a world-writable skip file: exit 2" 2 "${STOP}" "🛑 BLOCKED"

forge_skip real "HOOK=${BAD}"$'\n'"TIMESTAMP=${NOW}"$'\n'
ln -sf "${SKIPS}/real.skip" "${SKIPS}/${BAD}.skip"
run_dispatcher "git status"
expect "crash with a skip file that is a symlink: exit 2" 2 "${STOP}" "🛑 BLOCKED"

# Known limit: bash exits 2 on a syntax error, which reads as a deny, so even a valid skip does not apply.
make_stubs $'cat >/dev/null\nif [[ x ]; then :; fi'
clear_skips
if ! HOME="${TMP}" bash "${GUARD_SKIP}" skip "${BAD}" "test" >/dev/null 2>&1 || [[ ! -f "${SKIPS}/${BAD}.skip" ]]; then
  bad "the syntax-error case has a valid skip to ignore" "guard-skip.sh skip failed"
fi
run_dispatcher "git status"
expect "a guard with a syntax error exits 2 and blocks, even with a skip" 2 "${STOP}" "syntax error"
if [[ "${ERR}" == *"guard-skip.sh skip"* ]]; then
  bad "a syntax-error block prints no skip command" "skip command printed"
else
  ok "a syntax-error block prints no skip command"
fi
clear_skips

# A guard that protects the skip state: a hand-made skip for it is ignored.
SAVED_FAIL_AT=${FAIL_AT}
for i in "${!NAMES[@]}"; do
  [[ "${NAMES[i]}" == hook-block-gate-dir-write.sh ]] && FAIL_AT=${i}
done
make_stubs 'cat >/dev/null; exit 1'
clear_skips
forge_skip hook-block-gate-dir-write.sh "HOOK=hook-block-gate-dir-write.sh"$'\n'"TIMESTAMP=${NOW}"$'\n'
run_dispatcher "git status"
expect "a crash of a guard that protects the skip state cannot be skipped" 2 "$((FAIL_AT + 1))" \
  "cannot be skipped" "claude-config-deploy"
FAIL_AT=${SAVED_FAIL_AT}
clear_skips

echo "=== no bash 4+ to re-exec under ==="
# Needs bash 3.x at /bin/bash (macOS). The copy's candidates do not exist.
old_major="$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null || echo 0)"
if [[ "${old_major}" -ge 4 || "${old_major}" -eq 0 ]]; then
  echo "SKIP: /bin/bash is not bash 3.x"
else
  make_stubs 'cat >/dev/null; exit 0'
  old="${TMP}/old"
  mkdir -p "${old}"
  sed -e 's#^  for candidate in .*#  for candidate in /nonexistent/bash \\#' \
    -e 's#^    /opt/homebrew/bin/bash /usr/local/bin/bash; do#    /nonexistent/bash2; do#' \
    "${DISPATCHER}" >"${old}/hook-block-all.sh"
  if grep -q '/opt/homebrew' "${old}/hook-block-all.sh"; then
    RC=x
    bad "bash 3.x with no bash 4+: exit 2" "could not rewrite the candidate list"
  else
    rm -f "${CALLS}"
    make_input "git status" | /bin/bash "${old}/hook-block-all.sh" >"${TMP}/out" 2>"${TMP}/err"
    RC=$?
    OUT="$(cat "${TMP}/out")"
    ERR="$(cat "${TMP}/err")"
    NCALLS=0
    expect "bash 3.x with no bash 4+: exit 2" 2 0 "too old"
  fi

  # A candidate that passes -x but fails to exec: still exit 2.
  printf '#!/nonexistent/interpreter\n' >"${TMP}/badbash"
  chmod +x "${TMP}/badbash"
  sed -e "s#^  for candidate in .*#  for candidate in ${TMP}/badbash \\\\#" \
    -e 's#^    /opt/homebrew/bin/bash /usr/local/bin/bash; do#    /nonexistent/bash2; do#' \
    "${DISPATCHER}" >"${old}/hook-block-all.sh"
  make_input "git status" | /bin/bash "${old}/hook-block-all.sh" >"${TMP}/out" 2>"${TMP}/err"
  RC=$?
  OUT="$(cat "${TMP}/out")"
  ERR="$(cat "${TMP}/err")"
  NCALLS=0
  expect "bash 3.x whose only bash 4+ candidate fails to exec: exit 2" 2 0 "too old"
fi

echo
echo "======================================="
printf 'Results: %d passed, %d failed\n' "${pass}" "${fail}"
echo "======================================="
[[ "${fail}" -eq 0 ]]
