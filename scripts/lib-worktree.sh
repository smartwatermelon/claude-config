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

# --- where the repo may be ---
# Not any ~/Developer/<link>: the sandbox can write ~/Developer.
WT_HOME_CLONE='smartwatermelon/dotfiles'
export WT_PLACE_ALSO
printf -v WT_PLACE_ALSO '%s' "or ${WT_HOME_CLONE} at ~/.dotfiles"

# wt_place <repo real path> <~/Developer real path>: 0 directly under
# ~/Developer; 2 the real path of ~/.dotfiles; 1 anywhere else.
wt_place() {
  local dot
  [[ "${1%/*}" != "${2}" ]] || return 0
  dot=$(cd -P -- "${HOME}/.dotfiles" 2>/dev/null && pwd -P) || return 1
  [[ "${1}" == "${dot}" ]] || return 1
  return 2
}

# wt_place_origin_ok <wt_place result>: after wt_parse_origin.
# The ~/.dotfiles place holds only WT_HOME_CLONE.
wt_place_origin_ok() {
  [[ "${1}" -eq 0 || "${WT_OWNER}/${WT_REPO}" == "${WT_HOME_CLONE}" ]]
}

# --- config an agent could write: no filters and no includes ---
# A filter or include there could run code outside the sandbox.
export WT_CFG_RULE WT_CFG_BAD WT_CFG_PART_FIX
printf -v WT_CFG_RULE '%s' "no filter.* or include in the repo's own config (it could run code outside the sandbox)"
WT_CFG_RULE+=", except claude-config's iterm-home trio, exact names and values"
printf -v WT_CFG_PART_FIX '%s' 'set all three iterm-home keys as in claude-config, or remove them; or ask Andrew'

# wt_check_config <repo> <git command...>: local and worktree scope.
# 0 clean; 1 bad key, 3 part trio (WT_CFG_BAD says); 2 unreadable.

# The one allowed filter (Andrew, 2026-12-16): claude-config's iterm-home,
# all three keys, local scope, these exact values.
wt_check_config() {
  local repo="${1}" out line entry seen=0 matched=() i allowed
  shift
  allowed=(
    "filter.iterm-home.clean ${repo}/scripts/normalize-iterm-home.sh"
    "filter.iterm-home.smudge cat"
    "filter.iterm-home.required true"
  )
  printf -v WT_CFG_BAD '%s' ""
  out=$("$@" config --show-scope --get-regexp '^(filter|include|includeif)\.' 2>/dev/null) || {
    # exit 1 means no match; anything else is a lookup failure.
    [[ $? -eq 1 ]] && return 0
    return 2
  }
  while IFS= read -r line; do
    case "${line}" in
      local$'\t'* | worktree$'\t'*)
        entry="${line#*$'\t'}"
        if [[ "${line}" == local$'\t'filter.* ]]; then
          for i in "${!allowed[@]}"; do
            if [[ "${entry}" == "${allowed[${i}]}" && -z "${matched[${i}]:-}" ]]; then
              matched[i]=1
              seen=$((seen + 1))
              continue 2
            fi
          done
        fi
        printf -v WT_CFG_BAD "has config '%s' = '%s'" "${entry%% *}" "${entry#* }"
        return 1
        ;;
      *) ;;
    esac
  done <<<"${out}"
  # The allowed keys pass only as the whole trio.
  if [[ "${seen}" -ne 0 && "${seen}" -ne "${#allowed[@]}" ]]; then
    printf -v WT_CFG_BAD 'has only part of the iterm-home filter (%s of %s keys)' "${seen}" "${#allowed[@]}"
    return 3
  fi
  return 0
}
