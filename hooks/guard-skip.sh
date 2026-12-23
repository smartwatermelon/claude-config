#!/usr/bin/env bash
# Human-only: lets one crashed Bash guard pass for 30 minutes. See docs/HUMAN-BYPASS.md section 7.

set -euo pipefail
unset CDPATH

SKIP_DIR="${HOME}/.claude/merge-locks/guard-skips"
LEDGER_FILE="${SKIP_DIR}/ledger.tsv"
SKIP_TTL_SECONDS=1800 # fixed; hook-block-all.sh hard-codes the same

# They guard this state. Keep in step with NOT_SKIPPABLE in scripts/hook-block-all.sh.
NOT_SKIPPABLE=(hook-block-gate-dir-write.sh hook-block-merge-lock-authorize.sh)

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

die() {
  echo -e "${RED}[guard-skip]${NC} $*" >&2
  exit 1
}

# The dispatcher's own REQUIRED_HOOKS list, read from the copy beside this script's real path.
known_hooks() {
  local self dispatcher
  self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
  dispatcher="$(dirname "${self}")/../scripts/hook-block-all.sh"
  [[ -r "${dispatcher}" ]] || die "cannot read the hook list from ${dispatcher}"
  sed -n '/^REQUIRED_HOOKS=(/,/^)/{/^  /s/^  //p;}' "${dispatcher}"
}

append_ledger() {
  local ts="$1" action="$2" hook="$3" ttl="$4" reason="$5"
  if [[ ! -f "${LEDGER_FILE}" ]]; then
    # noclobber: a racing run's `>` fails instead of truncating the header.
    (
      set -o noclobber
      printf '# guard-skip ledger v1, started %s\n# timestamp\taction\thook\tttl_seconds\tby\treason\n' \
        "${ts}" >"${LEDGER_FILE}"
    ) 2>/dev/null || true
  fi
  reason="${reason//$'\t'/ }"
  reason="${reason//$'\n'/ }"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${ts}" "${action}" "${hook}" "${ttl}" "$(whoami)" "${reason}" >>"${LEDGER_FILE}"
}

# field <file> <KEY>: the value of the first KEY= line, or empty.
field() {
  sed -n "s/^$2=//p" "$1" | head -n 1
}

is_not_skippable() {
  local n
  for n in "${NOT_SKIPPABLE[@]}"; do
    [[ "$1" == "${n}" ]] && return 0
  done
  return 1
}

skip_guard() {
  local hook="$1" reason="$2" n ts file found=false
  [[ -n "${reason}" ]] || die "a reason is required: guard-skip.sh skip <hook-name> \"<reason>\""
  if is_not_skippable "${hook}"; then
    die "${hook} protects the skip and merge-lock state, so it cannot be skipped. Revert the change that broke it, then run claude-config-deploy."
  fi
  while IFS= read -r n; do
    [[ "${n}" == "${hook}" ]] && found=true
  done < <(known_hooks)
  [[ "${found}" == true ]] || die "${hook} is not a guard that hook-block-all.sh runs. Use the name from the block message."

  umask 077
  mkdir -p "${SKIP_DIR}"
  ts=$(date +%s)
  file="${SKIP_DIR}/${hook}.skip"
  # Row first, file second, as merge-lock does (#597): a kill leaves a row, never an unlogged skip.
  append_ledger "${ts}" skip "${hook}" "${SKIP_TTL_SECONDS}" "${reason}" ||
    die "skip NOT granted: could not append to ${LEDGER_FILE}"
  rm -f "${file}"
  if ! (
    set -o noclobber
    {
      echo "HOOK=${hook}"
      echo "AUTHORIZED_BY=$(whoami)"
      echo "TIMESTAMP=${ts}"
      echo "TTL_SECONDS=${SKIP_TTL_SECONDS}"
      echo "REASON=${reason//$'\n'/ }"
    } >"${file}"
  ); then
    rm -f "${file}"
    append_ledger "$(date +%s)" skip-failed "${hook}" 0 "could not write the skip file" || true
    die "skip NOT granted: could not write ${file}"
  fi
  echo -e "${GREEN}[guard-skip]${NC} A failure of ${hook} now passes for 30 minutes."
  echo -e "${GREEN}[guard-skip]${NC} The guard still runs; a policy denial still blocks."
  echo -e "${GREEN}[guard-skip]${NC} Fix or revert the guard before then. Undo now: guard-skip.sh clear ${hook}"
}

list_skips() {
  local file now ts left hook
  echo "=== Active guard skips ==="
  now=$(date +%s)
  local found=false
  for file in "${SKIP_DIR}"/*.skip; do
    [[ -e "${file}" || -L "${file}" ]] || continue
    # The dispatcher's skip_left tests, so list never shows a file it would ignore. Such a file is removed.
    hook="" ts=""
    if ! is_not_skippable "$(basename "${file}" .skip)" &&
      [[ -f "${file}" && ! -L "${file}" && -O "${file}" ]] &&
      [[ -n "$(find "${file}" -prune ! -perm -020 ! -perm -002 2>/dev/null)" ]]; then
      hook=$(field "${file}" HOOK)
      ts=$(field "${file}" TIMESTAMP)
    fi
    if [[ "${hook}" != "$(basename "${file}" .skip)" || ! "${ts}" =~ ^[0-9]{1,12}$ ]] ||
      ((10#${ts} > now || now - 10#${ts} > SKIP_TTL_SECONDS)); then
      rm -f "${file}" 2>/dev/null ||
        echo -e "${YELLOW}[guard-skip]${NC} Could not remove expired or invalid ${file}" >&2
      continue
    fi
    found=true
    left=$((SKIP_TTL_SECONDS - (now - 10#${ts})))
    if ((left < 60)); then
      left="<1m left"
    else
      left="$((left / 60))m left"
    fi
    echo "  ${hook:-?} - by $(field "${file}" AUTHORIZED_BY) - $(field "${file}" REASON) (${left})"
  done
  [[ "${found}" == true ]] || echo "  (none)"
}

clear_skips() {
  local hook="${1:-}" file ts
  ts=$(date +%s)
  if [[ -n "${hook}" ]]; then
    [[ "${hook}" != */* ]] || die "not a hook name: ${hook}"
    file="${SKIP_DIR}/${hook}.skip"
    if [[ -e "${file}" || -L "${file}" ]]; then
      append_ledger "${ts}" clear "${hook}" 0 "cleared" || true
      rm -f "${file}"
      echo -e "${GREEN}[guard-skip]${NC} Cleared the skip for ${hook}"
    else
      echo -e "${YELLOW}[guard-skip]${NC} No skip for ${hook}"
    fi
    return 0
  fi
  for file in "${SKIP_DIR}"/*.skip; do
    [[ -e "${file}" || -L "${file}" ]] || continue
    hook="$(basename "${file}" .skip)"
    append_ledger "${ts}" clear "${hook}" 0 "cleared" || true
    rm -f "${file}"
    echo -e "${GREEN}[guard-skip]${NC} Cleared the skip for ${hook}"
  done
}

case "${1:-}" in
  skip)
    [[ $# -ge 2 ]] || die "usage: guard-skip.sh skip <hook-name> \"<reason>\""
    skip_guard "$2" "${3:-}"
    ;;
  list | status)
    list_skips
    ;;
  clear)
    clear_skips "${2:-}"
    ;;
  *)
    echo "Usage: $0 {skip|list|status|clear} [args...]"
    echo ""
    echo "  skip <hook-name> <reason>  - Let that guard's failure pass for 30 minutes"
    echo "  list | status              - Active skips, with time left"
    echo "  clear [hook-name]          - Remove one skip, or every skip"
    echo ""
    echo "Human-only: run it in your own terminal, never through Claude Code."
    exit 1
    ;;
esac
