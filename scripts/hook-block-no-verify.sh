#!/usr/bin/env bash
# Hook: Block --no-verify flag on any command
# This enforces mandatory code review before commits

set -euo pipefail

input=$(cat)
cmd=$(printf '%s\n' "$input" | jq -r '.tool_input.command // empty')

# pre-commit's SKIP=<hook-id> skips any hook by id: the same bypass as
# --no-verify (#650). Unless it names only allowlisted lint hooks (below),
# block a SKIP= assignment sitting in command position
# (bare, after env/export, or after other assignments) on a line that also
# runs `git commit` or `pre-commit run`. Text inside a quoted message is not
# in command position, so it does not match. A quoted `; SKIP=x` is a known
# false positive; a regex cannot tell it from a real separator.
bt=$(printf '\140')
sq=$(printf '\047')
_aval="([^[:space:]\"${sq}]|\"[^\"]*\"|${sq}[^${sq}]*${sq})*"
_sep="(^|&&|\\|\\||;|\\||&|\\(|\\{|${bt}|[[:space:]]then|[[:space:]]do)"
_wrap="((env|export|command|sudo|!)[[:space:]]+(-[^[:space:]]+[[:space:]]+)*)*"
_skip_re="${_sep}[[:space:]]*${_wrap}([A-Za-z_][A-Za-z0-9_]*=${_aval}[[:space:]]+)*SKIP="
# Same subcommand-position shape as hook-block-main-commit.sh's commit_re.
_optval="(\"[^\"]*\"[[:space:]]+|${sq}[^${sq}]*${sq}[[:space:]]+|[^-][^|;&${bt}[:space:]]*[[:space:]]+)?"
_commit_re="${_sep}[[:space:]]*${_wrap}([A-Za-z_][A-Za-z0-9_]*=${_aval}[[:space:]]+)*(([^[:space:]|;&(){${bt}]*/)?git[[:space:]]+(-[^[:space:]]+[[:space:]]+${_optval})*commit|pre-commit[[:space:]]+run)([[:space:]]|$)"

# Lint hooks agents may SKIP= (zizmor flags existing repo findings). Never a gate.
skip_allowlist=(zizmor)

# Counts SKIP= occurrences that are not part of a longer name, quoted or not.
_count_skip() { grep -oE '(^|[^A-Za-z0-9_])SKIP=' | wc -l; }
# In one match, the shell uses the last unquoted SKIP= assignment.
_last_skip_re="(^|[[:space:];&|({${bt}])SKIP=(${_aval})\$"

# True if every SKIP= sits in a parsed command position and names only
# allowlisted literal ids. Any SKIP= the regexes cannot place blocks.
skip_is_allowlisted() {
  local matches match value id allowed found all_count parsed_count
  local -a ids
  matches=$(printf '%s\n' "$cmd" | grep -oE "${_skip_re}${_aval}") || return 1
  all_count=$(printf '%s\n' "$cmd" | _count_skip)
  parsed_count=$(printf '%s\n' "$matches" | _count_skip)
  [[ "${all_count}" -eq "${parsed_count}" ]] || return 1
  while IFS= read -r match; do
    [[ "${match}" =~ ${_last_skip_re} ]] || return 1
    value="${BASH_REMATCH[2]}"
    value="${value//\"/}"
    value="${value//${sq}/}"
    [[ -n "${value}" && "${value}" != *[\$${bt}]* ]] || return 1
    IFS=, read -ra ids <<<"${value}"
    [[ ${#ids[@]} -gt 0 ]] || return 1
    for id in "${ids[@]}"; do
      found=false
      for allowed in "${skip_allowlist[@]}"; do
        if [[ "${id}" == "${allowed}" ]]; then found=true; fi
      done
      [[ "${found}" == true ]] || return 1
    done
  done <<<"${matches}"
}

if grep -qE "${_skip_re}" <<<"$cmd" \
  && grep -qE "${_commit_re}" <<<"$cmd" \
  && ! skip_is_allowlisted; then
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) BLOCKED: SKIP= on commit" >>"${HOME}/.claude/blocked-commands.log" || true
  echo '🛑 BLOCKED: SKIP= bypasses pre-commit hooks, like --no-verify. Code review is mandatory.' >&2
  echo "Agents may skip only these lint hooks: ${skip_allowlist[*]}." >&2
  echo '' >&2
  echo 'For genuine emergencies (rare), ask the human to commit manually with SKIP=<hook-id>.' >&2
  exit 2
fi

# Deny what switches off or re-rolls the OpenAI review gate (docs/INFRASTRUCTURE.md, OpenAI review).

# The command minus quotes and backslashes; an empty quoted value becomes a marker, not a lone key.
ncmd=${cmd//\"\"/ EMPTYVAL }
ncmd=${ncmd//${sq}${sq}/ EMPTYVAL }
ncmd=$(printf '%s\n' "$ncmd" | tr -d "\"${sq}\\\\")

# git, with optional path and global options, up to the subcommand.
_gitcmd="(([^[:space:]|;&(){${bt}]*/)?git[[:space:]]+(-[^[:space:]]+[[:space:]]+${_optval})*)"
_cmdpos="${_sep}[[:space:]]*${_wrap}([A-Za-z_][A-Za-z0-9_]*=${_aval}[[:space:]]+)*"

# Env assignment, git config write, git -c override, and openai-* cache tampering.
_openai_env_re="${_cmdpos}REVIEW_OPENAI_[A-Z0-9_]+="
_openai_cfg_re="${_cmdpos}${_gitcmd}config[[:space:]][^|;&${bt}]*(review\\.openai|--(remove|rename)-section[[:space:]]+review)[^|;&${bt}]*"
_openai_dashc_re="${_cmdpos}${_gitcmd}-c[[:space:]]+review\\.openai"
_cache_target="openai-|claude-review-cache(/?([^A-Za-z0-9_./*?[-]|$)|/[^[:space:]]*[*?[])"

# True if a `git config` segment naming review.openai* is a write. Read flags count only before the key.
openai_config_is_write() {
  local seg low prefix
  while IFS= read -r seg; do
    [[ -n "${seg}" ]] || continue
    low="${seg,,}"
    [[ "${low}" =~ ^(.*)review\.openai ]] || return 0
    prefix="${BASH_REMATCH[1]}"
    grep -qE '(^|[[:space:]])(--get[a-z-]*|--list|-l)([[:space:]]|$)' <<<"${prefix}" && continue
    # One key and no value reads it; --unset and friends take a lone key too.
    if grep -qiE 'review\.openai[A-Za-z]*[[:space:]]*$' <<<"${seg}" \
      && ! grep -qE '(^|[[:space:]])(--(unset|unset-all|add|replace-all|rename-section|remove-section|edit)|-e)([[:space:]]|$)' <<<"${prefix}"; then
      continue
    fi
    return 0
  done < <(grep -oiE "${_openai_cfg_re}" <<<"$ncmd" || true)
  return 1
}

# True if a command names an openai-* path (or the dir, or a glob) under the cache and its verb is not on a read-only list.
openai_cache_is_tampered() {
  local seg word
  if grep -qE 'find[[:space:]].*openai-' <<<"$ncmd" && grep -qE '[[:space:]]-(delete|exec|execdir|ok|okdir|fprint|fls)' <<<"$ncmd"; then
    return 0
  fi
  grep -q 'claude-review-cache' <<<"$ncmd" || return 1
  grep -qE '>[^|;&]*openai-' <<<"$ncmd" && return 0
  grep -qE "${_cache_target}" <<<"$ncmd" || return 1
  while IFS= read -r seg; do
    read -r word _ <<<"${seg}" || true
    case "${word##*/}" in
      '' | ls | cat | head | tail | stat | file | wc | grep | rg | diff | cmp | du | test | '[' | cd | echo) ;;
      find) grep -qE '(^|[[:space:]])-(delete|exec|execdir|ok|fprint|fls)' <<<"${seg}" && return 0 ;;
      *) return 0 ;;
    esac
  done <<<"${ncmd//[;&|]/$'\n'}"
  return 1
}

if grep -qE "${_openai_env_re}" <<<"$ncmd" \
  || grep -qiE "${_openai_dashc_re}" <<<"$ncmd" \
  || openai_config_is_write \
  || openai_cache_is_tampered; then
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) BLOCKED: OpenAI review gate: $cmd" >>"${HOME}/.claude/blocked-commands.log" || true
  echo '🛑 BLOCKED: this switches off the OpenAI review gate. Ask Andrew; his way through a block is override <code>.' >&2
  exit 2
fi

if grep -qE '(^|[[:space:]])--no-verify([[:space:]]|$)' <<<"$cmd"; then
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) BLOCKED: $cmd" >>"${HOME}/.claude/blocked-commands.log" || true
  echo '🛑 BLOCKED: --no-verify is forbidden. Code review is mandatory.' >&2
  echo '' >&2
  echo 'The review hooks exist to catch bugs before CI. Skipping them wastes money.' >&2
  echo '' >&2
  echo 'If review times out, retry or fix the timeout:' >&2
  echo '  git config review.timeout 300' >&2
  echo '' >&2
  echo 'For genuine emergencies (rare), ask the human to commit manually.' >&2
  exit 2
fi
