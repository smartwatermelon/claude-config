#!/usr/bin/env bash
# Shared rules for hook-worktree-create.sh and worktree-reap.sh.
# Sourced, not run: change a rule here and both scripts follow it.

# hook-block-enter-worktree.sh keeps its own copy of the name rule.
# Keep the two in step.
WT_NAME_RE='^[a-z0-9][a-z0-9._-]{0,63}$'

# The rule texts that refusals quote. Exported only so shellcheck sees a use.
export WT_NAME_RULE WT_OWNERS
printf -v WT_NAME_RULE '%s' '1-64 of a-z 0-9 . _ -, starting with a letter or digit; no "..", no "." or ".lock" at the end'
printf -v WT_OWNERS '%s' 'smartwatermelon, nightowlstudiollc, twistedmelonman, beacon-biosignals'

# wt_name_ok <name>: 0 when the name is a plain slug, safe as a path part and a branch part.
wt_name_ok() {
  [[ "${1}" =~ ${WT_NAME_RE} && "${1}" != *..* && "${1}" != *. && "${1}" != *.lock ]]
}

# wt_parse_origin <raw origin url>: for an allowed GitHub owner, sets
# WT_OWNER, WT_REPO and WT_PREFIX and returns 0; otherwise returns 1.

# Fully anchored, so evil.com:owner/x and github.com.evil fail.
wt_parse_origin() {
  local tail='([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$' owner repo prefix
  export WT_OWNER WT_REPO WT_PREFIX
  printf -v WT_OWNER '%s' ""
  printf -v WT_REPO '%s' ""
  printf -v WT_PREFIX '%s' ""
  if [[ "${1}" =~ ^git@github\.com:${tail} || "${1}" =~ ^https://github\.com/${tail} ]]; then
    owner="${BASH_REMATCH[1]}"
    repo="${BASH_REMATCH[2]%.git}"
  else
    return 1
  fi
  [[ -n "${repo}" && "${repo}" != . && "${repo}" != .. ]] || return 1
  case "${owner}" in
    smartwatermelon | nightowlstudiollc | twistedmelonman) prefix=claude ;;
    beacon-biosignals) prefix=arich ;;
    *) return 1 ;;
  esac
  printf -v WT_OWNER '%s' "${owner}"
  printf -v WT_REPO '%s' "${repo}"
  printf -v WT_PREFIX '%s' "${prefix}"
}
