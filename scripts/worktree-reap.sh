#!/usr/bin/env bash
# worktree-reap.sh <repo> <name>: removes one merged agent worktree
# and its branch. Usage and refusals: docs/GOTCHAS.md.

# Runs outside the sandbox through one excludedCommands entry, so it
# can write .git/worktrees. It refuses all it cannot prove safe.

# Removes only <repo>/.claude/worktrees/<name> on a claude/ or arich/
# branch, when the worktree is clean and nothing on it would be lost.

# Nothing lost, read from GitHub as the checks App: a merged PR has
# the local tip as its head, or the tip is on the default branch.

# No fetch, no pull, no rm. Every refusal exits 1: BLOCKED, Rule, Fix.

set -euo pipefail
unset CDPATH

# Injected so tests can stub every git call; all writes go through it.
GIT_BIN="${GIT_BIN:-git}"

# Keep the caller's git environment out of every call below.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_NAMESPACE
export GIT_PAGER=cat GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0

# die <what was refused> <the rule> <fix line>...: stderr only, exit 1.
die() {
  printf '🛑 BLOCKED: worktree-reap refused: %s\n' "${1//[[:cntrl:]]/?}" >&2
  printf '  Rule: %s\n' "${2}" >&2
  shift 2
  local line
  for line in "$@"; do printf '  Fix: %s\n' "${line//[[:cntrl:]]/?}" >&2; done
  exit 1
}

usage_fix="run: ${HOME}/.claude/scripts/worktree-reap.sh <primary checkout path> <worktree name>"
ask_fix='if you cannot fix that, leave the worktree and ask Andrew'

# --- the shared rules and the App token reader, by this file's real path ---
self=$(realpath -- "${BASH_SOURCE[0]}" 2>/dev/null) || self=""
[[ "${self}" == /*/scripts/worktree-reap.sh ]] ||
  die "cannot resolve this script's real path (${BASH_SOURCE[0]})" \
    "the script runs from a claude-config checkout, beside lib-worktree.sh" "run claude-config-deploy, then ${usage_fix}"
root="${self%/scripts/worktree-reap.sh}"
for lib in "${root}/scripts/lib-worktree.sh" "${root}/hooks/lib-app-token.sh"; do
  [[ -f "${lib}" && -r "${lib}" ]] ||
    die "${lib} is missing" "the script needs its shared rules and the App token reader" "run claude-config-deploy"
done
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-worktree.sh
source "${root}/scripts/lib-worktree.sh"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../hooks/lib-app-token.sh
source "${root}/hooks/lib-app-token.sh"

# git with no repo hooks and no fsmonitor daemon, on every call.
qgit=("${GIT_BIN}" -c core.hooksPath=/dev/null -c core.fsmonitor=false)

# --- arguments: exactly <repo> <name> ---
[[ $# -eq 2 ]] ||
  die "${#} arguments" "exactly two: the absolute path of the repo's primary checkout, and the worktree name" "${usage_fix}"
repo_arg="${1}"
name="${2}"
if [[ "${repo_arg}" == *[[:cntrl:]]* ]]; then
  die "repo path '${repo_arg}' holds control characters" "the repo path is plain text" "${usage_fix}"
fi
wt_name_ok "${name}" ||
  die "worktree name '${name}' is not allowed" "name: ${WT_NAME_RULE}" \
    "pass the last part of <repo>/.claude/worktrees/<name>; ${usage_fix}"
[[ "${repo_arg}" == /* ]] ||
  die "repo path '${repo_arg}' is not absolute" "the first argument is an absolute path" "${usage_fix}"

# --- the repo: a primary checkout directly under ~/Developer, or ~/.dotfiles ---
dev=$(cd -P -- "${HOME}/Developer" 2>/dev/null && pwd -P) ||
  die "${HOME}/Developer does not exist" "worktrees are reaped only in clones directly under ~/Developer/<dir>" "${ask_fix}"
repo_rule="the repo must be a primary checkout directly under ${dev}/<dir> (${WT_PLACE_ALSO}), with a real .git directory"
repo=$(cd -P -- "${repo_arg}" 2>/dev/null && pwd -P) ||
  die "repo ${repo_arg} is not a directory" "${repo_rule}" "${usage_fix}"
place=0
wt_place "${repo}" "${dev}" || place=$?
[[ "${place}" -ne 1 ]] ||
  die "repo ${repo_arg} (real path ${repo}) is not directly under ${dev}" "${repo_rule}" \
    "pass the primary checkout ${dev}/<dir>, not a worktree, a subfolder or a path elsewhere"
[[ -d "${repo}/.git" && ! -L "${repo}/.git" ]] ||
  die "${repo}/.git is not a real directory" "${repo_rule}" \
    "pass the primary checkout; a linked worktree has a .git file, not a directory"
cfg="${repo}/.git/config"
[[ -f "${cfg}" && ! -L "${cfg}" ]] ||
  die "${cfg} is missing or a symlink" "${repo_rule}" "${ask_fix}"

# --- config the agent could write: no filters and no includes ---
# The rule and the one allowed filter: wt_check_config in lib-worktree.sh.

# check_config <where> <git command...>: refuses local or worktree-scope filter/include keys.
check_config() {
  local where="${1}" rc=0
  shift
  wt_check_config "${repo}" "$@" || rc=$?
  case "${rc}" in
    0) ;;
    2) die "cannot read the git config of ${where}" "${WT_CFG_RULE}" "${ask_fix}" ;;
    3) die "${where} ${WT_CFG_BAD}" "${WT_CFG_RULE}" "${WT_CFG_PART_FIX}" ;;
    *) die "${where} ${WT_CFG_BAD}" "${WT_CFG_RULE}" \
      "remove that key from ${cfg} (or config.worktree), or ask Andrew; the reap stays refused until then" ;;
  esac
}
check_config "${repo}" "${qgit[@]}" -C "${repo}"

common=$("${qgit[@]}" -C "${repo}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=""
top=$("${qgit[@]}" -C "${repo}" rev-parse --show-toplevel 2>/dev/null) || top=""
[[ "${common}" == "${repo}/.git" && "${top}" == "${repo}" ]] ||
  die "git sees ${repo} as git dir '${common}', top '${top}'" "${repo_rule}" "${ask_fix}"

# --- the owner, from the raw config value ---
origin=$("${qgit[@]}" -C "${repo}" config --get remote.origin.url 2>/dev/null) ||
  die "repo ${repo} has no origin remote" "the origin owner must be one of: ${WT_OWNERS}" "${ask_fix}"
wt_parse_origin "${origin}" ||
  die "origin ${origin} of ${repo} is not a GitHub repo of an allowed owner" \
    "the origin owner must be one of: ${WT_OWNERS}" "${ask_fix}"
wt_place_origin_ok "${place}" ||
  die "repo ${repo} has origin ${WT_OWNER}/${WT_REPO}" "outside ${dev}, only ${WT_HOME_CLONE} at ~/.dotfiles is allowed" "${ask_fix}"

# --- the target: real directories all the way down ---
path="${repo}/.claude/worktrees/${name}"
for d in "${repo}/.claude" "${repo}/.claude/worktrees" "${path}"; do
  [[ -d "${d}" && ! -L "${d}" ]] ||
    die "${d} is missing, a symlink or not a directory" "the worktree must be a real directory at ${path}" \
      "check the name with: git -C ${repo} worktree list"
done

# --- registered with the repo, from both sides ---
reg_rule="the target must be a registered linked worktree of ${repo}, on a branch, not locked"
list=$("${qgit[@]}" -C "${repo}" worktree list --porcelain 2>/dev/null) ||
  die "cannot list the worktrees of ${repo}" "${reg_rule}" "${ask_fix}"
first=1 in_rec=0 found=0 head="" branch_ref="" flags=""
while IFS= read -r line; do
  if [[ -z "${line}" ]]; then
    in_rec=0
    first=0
    continue
  fi
  if [[ "${line}" == "worktree "* ]]; then
    in_rec=0
    if [[ "${line}" == "worktree ${path}" ]]; then
      [[ "${first}" -eq 0 ]] || die "${path} is the primary checkout" "${reg_rule}" "${ask_fix}"
      found=$((found + 1))
      in_rec=1
    fi
    continue
  fi
  [[ "${in_rec}" -eq 1 ]] || continue
  case "${line}" in
    "HEAD "*) head="${line#HEAD }" ;;
    "branch "*) branch_ref="${line#branch }" ;;
    detached | bare | locked | "locked "* | prunable | "prunable "*) flags+="${line%% *} " ;;
    *) ;;
  esac
done <<<"${list}"
[[ "${found}" -eq 1 ]] ||
  die "${path} is not a registered worktree of ${repo}" "${reg_rule}" "check the name with: git -C ${repo} worktree list"
[[ -z "${flags}" ]] ||
  die "worktree ${path} is ${flags% }" "${reg_rule}" "a locked worktree is kept on purpose: ${ask_fix}"
[[ -n "${branch_ref}" ]] || die "worktree ${path} has no branch" "${reg_rule}" "${ask_fix}"

admin="${repo}/.git/worktrees/${name}"
link_rule="the worktree and ${admin} must point at each other, as git worktree add left them"
[[ -d "${admin}" && ! -L "${admin}" ]] || die "${admin} is missing or a symlink" "${link_rule}" "${ask_fix}"
for f in "${admin}/gitdir" "${admin}/commondir" "${path}/.git"; do
  [[ -f "${f}" && ! -L "${f}" ]] || die "${f} is missing, a symlink or not a file" "${link_rule}" "${ask_fix}"
done
[[ "$(<"${admin}/gitdir")" == "${path}/.git" ]] ||
  die "${admin}/gitdir does not point at ${path}/.git" "${link_rule}" "${ask_fix}"
[[ "$(<"${admin}/commondir")" == "../.." ]] ||
  die "${admin}/commondir is not ../.." "${link_rule}" "${ask_fix}"
[[ "$(<"${path}/.git")" == "gitdir: ${admin}" ]] ||
  die "${path}/.git does not point at ${admin}" "${link_rule}" "${ask_fix}"

# Every read inside the worktree pins its git dirs, so files there cannot redirect git.
wgit=("${qgit[@]}" -C "${path}")
wenv=("GIT_DIR=${admin}" "GIT_COMMON_DIR=${repo}/.git" "GIT_WORK_TREE=${path}")
check_config "worktree ${path}" env "${wenv[@]}" "${wgit[@]}"

# --- the branch: an agent branch, not the default one ---
branch="${branch_ref#refs/heads/}"
br_rule="the branch must be ${WT_PREFIX}/<...> for ${WT_OWNER}, and not the default or primary branch"
[[ "${branch_ref}" == refs/heads/"${WT_PREFIX}"/* && "${branch}" =~ ^[A-Za-z0-9._/-]+$ ]] ||
  die "worktree ${path} is on ${branch_ref}" "${br_rule}" "${ask_fix}"
"${qgit[@]}" check-ref-format "${branch_ref}" >/dev/null 2>&1 ||
  die "branch ${branch} is not a valid ref name" "${br_rule}" "${ask_fix}"
base=$("${qgit[@]}" -C "${repo}" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) ||
  die "refs/remotes/origin/HEAD is not set in ${repo}" "the default branch must be known, so it is never reaped" \
    "run: git -C ${repo} remote set-head origin -a (if origin was never fetched, run git -C ${repo} fetch origin first)"
[[ "${base}" =~ ^refs/remotes/origin/[A-Za-z0-9._/-]+$ ]] ||
  die "origin/HEAD in ${repo} points at ${base}" "origin/HEAD must name an origin branch" \
    "run: git -C ${repo} remote set-head origin -a"
[[ "${branch}" != "${base#refs/remotes/origin/}" ]] ||
  die "branch ${branch} is origin's default branch (origin/HEAD: ${base})" "${br_rule}" "${ask_fix}"
primary=$("${qgit[@]}" -C "${repo}" symbolic-ref --quiet HEAD 2>/dev/null) || primary=""
[[ "${branch_ref}" != "${primary}" ]] ||
  die "branch ${branch} is checked out in the primary checkout" "${br_rule}" "${ask_fix}"

sha_re='^([0-9a-f]{40}|[0-9a-f]{64})$'
tip=$("${qgit[@]}" -C "${repo}" rev-parse --verify --quiet "${branch_ref}^{commit}" 2>/dev/null) || tip=""
[[ "${tip}" =~ ${sha_re} && "${tip}" == "${head}" ]] ||
  die "branch ${branch} tip '${tip}' does not match the worktree HEAD '${head}'" "${reg_rule}" "${ask_fix}"

# --- clean, untracked files included ---
# Attributes come from the empty tree: a .gitattributes there selects no filter.
clean_rule="the worktree must have no modified, staged or untracked files (ignored files are deleted with it)"
empty_tree=$("${qgit[@]}" -C "${repo}" hash-object -t tree /dev/null 2>/dev/null) || empty_tree=""
[[ "${empty_tree}" =~ ${sha_re} ]] || die "cannot name the empty tree in ${repo}" "${clean_rule}" "${ask_fix}"

# check_unchanged: clean, submodule folders empty, HEAD still the tip.

# Runs before the PR lookup and again just before the writes.
check_unchanged() {
  local status staged line sub sub_path now
  status=$(env "${wenv[@]}" "${wgit[@]}" --attr-source="${empty_tree}" status --porcelain=v1 \
    --untracked-files=all --ignore-submodules=all --no-renames 2>/dev/null) ||
    die "git status failed in ${path}" "${clean_rule}" "${ask_fix}"
  if [[ -n "${status}" ]]; then
    die "worktree ${path} is not clean: $(head -3 <<<"${status}" | tr '\n' ';')" "${clean_rule}" \
      "commit and push the work (or move it out), then run the reap again" "${ask_fix}"
  fi
  # Submodules are not looked into: each one must be an empty, unpopulated folder.
  staged=$(env "${wenv[@]}" "${wgit[@]}" ls-files --stage 2>/dev/null) ||
    die "git ls-files failed in ${path}" "${clean_rule}" "${ask_fix}"
  while IFS= read -r line; do
    [[ "${line}" == 160000\ * ]] || continue
    sub="${line#*$'\t'}"
    sub_path="${path}/${sub}"
    if [[ "${sub}" == \"* || -L "${sub_path}" ]] ||
      { [[ -e "${sub_path}" ]] && [[ ! -d "${sub_path}" || -n "$(find "${sub_path}" -mindepth 1 -maxdepth 1 -print -quit)" ]]; }; then
      die "submodule ${sub} in ${path} is populated" "a worktree is reaped only with every submodule folder empty" \
        "remove it by hand after checking the submodule: ${ask_fix}"
    fi
  done <<<"${staged}"
  now=$(env "${wenv[@]}" "${wgit[@]}" rev-parse --verify --quiet HEAD 2>/dev/null) || now=""
  [[ "${now}" == "${tip}" ]] ||
    die "worktree ${path} HEAD is '${now}', not the checked tip ${tip}" "${reg_rule}" "run the reap again" "${ask_fix}"
}
check_unchanged

# --- nothing lost, proof 1: a merged PR of this repo has the local tip as its head ---
merged=""
pr_rule="nothing is lost: a merged PR of ${WT_OWNER}/${WT_REPO} has head ${branch} at ${tip:0:12}, the local tip,"
pr_rule+=" or GitHub shows that tip already on the repo's default branch"
# On success the reader prints only the token; on failure, only a reason (never a secret).
token=""
if mint=$(app_token_mint "${WT_OWNER}" "${WT_REPO}" 2>&1); then token="${mint}"; fi
[[ -n "${token}" ]] ||
  die "cannot read PRs of ${WT_OWNER}/${WT_REPO}: no read-only App token (${mint:-no reason given})" "${pr_rule}" \
    "check that the checks App is installed on ${WT_OWNER} and 1Password is unlocked" "${ask_fix}"
mint=""
url="${PRE_MERGE_GITHUB_API}/repos/${WT_OWNER}/${WT_REPO}/pulls?state=closed&per_page=100"
url+="&head=${WT_OWNER}:${branch//\//%2F}"
prs=$(_app_curl "${token}" "${url}") || prs=""
[[ -n "${prs}" ]] ||
  die "the PR lookup for ${branch} in ${WT_OWNER}/${WT_REPO} failed" "${pr_rule}" \
    "if the repo was renamed, update origin; ${ask_fix}"
# Prints "<n> <head sha> <merged?>" per PR of this branch from this repo, or fails on any other shape.
rows=$(jq -r --arg b "${branch}" --arg r "${WT_OWNER}/${WT_REPO}" '
  if type != "array" then error("not an array") else .[] end
  | select(.head.ref == $b
      and ((.head.repo.full_name // "") | ascii_downcase) == ($r | ascii_downcase)
      and ((.base.repo.full_name // "") | ascii_downcase) == ($r | ascii_downcase))
  | "\(.number) \(.head.sha) \(if .merged_at == null then "unmerged" else "merged" end)"' \
  <<<"${prs}" 2>/dev/null) ||
  die "the PR lookup for ${branch} returned data this script cannot read" "${pr_rule}" "${ask_fix}"
seen=""
while read -r n sha state; do
  [[ -n "${n:-}" ]] || continue
  [[ "${n}" =~ ^[0-9]+$ && "${sha}" =~ ${sha_re} ]] ||
    die "the PR lookup for ${branch} returned a bad row" "${pr_rule}" "${ask_fix}"
  seen+="#${n} ${state} at ${sha:0:12}; "
  if [[ "${state}" == merged && "${sha}" == "${tip}" ]]; then
    merged="PR #${n} merged with head ${tip:0:12}"
    break
  fi
done <<<"${rows}"

# no_proof <why> [fix...]: neither proof holds; names both.
no_proof() {
  local why="${1}"
  shift
  token=""
  die "no merged PR has head ${tip:0:12} for ${branch} (closed PRs: ${seen:-none}), and ${why}" "${pr_rule}" "$@" \
    "if the PR is open, wait until it merges; if the branch has commits after the merge, push them in a new PR" \
    "${ask_fix}"
}

# --- proof 2, only if proof 1 found none: the tip has no commits of its own ---

# GitHub shows the tip in the default branch. GitHub names that branch, and origin/HEAD must agree.
if [[ -z "${merged}" ]]; then
  origin_default="${base#refs/remotes/origin/}"
  repo_json=$(_app_curl "${token}" "${PRE_MERGE_GITHUB_API}/repos/${WT_OWNER}/${WT_REPO}") || repo_json=""
  [[ -n "${repo_json}" ]] ||
    no_proof "the lookup of ${WT_OWNER}/${WT_REPO}'s default branch failed" "if the repo was renamed, update origin"
  default=$(jq -r 'if type == "object" and (.default_branch | type) == "string" then .default_branch
    else error("no default_branch") end' <<<"${repo_json}" 2>/dev/null) || default=""
  [[ "${default}" =~ ^[A-Za-z0-9._-]+$ && "${default}" != *..* ]] ||
    no_proof "GitHub's default branch for ${WT_OWNER}/${WT_REPO} is unreadable or not a plain name ('${default}')"
  [[ "${default}" == "${origin_default}" ]] ||
    no_proof "GitHub's default branch '${default}' is not origin/HEAD's '${origin_default}'" \
      "run: git -C ${repo} remote set-head origin -a, then run the reap again"
  # Equivalent to git log <default>..<tip>: nothing ahead means the tip is reachable from the default branch.
  cmp=$(_app_curl "${token}" \
    "${PRE_MERGE_GITHUB_API}/repos/${WT_OWNER}/${WT_REPO}/compare/${default}...${tip}?per_page=1") || cmp=""
  [[ -n "${cmp}" ]] ||
    no_proof "GitHub cannot compare ${tip:0:12} with ${default} (the tip was never pushed, or the lookup failed)"
  # Prints "<status> <ahead_by> <total_commits> <merge base sha>", or fails on any other shape.
  row=$(jq -r 'if type == "object" and (.status | type) == "string" and (.ahead_by | type) == "number"
      and (.total_commits | type) == "number" and (.merge_base_commit.sha | type) == "string"
    then "\(.status) \(.ahead_by) \(.total_commits) \(.merge_base_commit.sha)" else error("bad shape") end' \
    <<<"${cmp}" 2>/dev/null) || row=""
  read -r cstatus ahead total mbase <<<"${row}" || true
  [[ -n "${row}" && "${mbase:-}" =~ ${sha_re} ]] ||
    no_proof "the compare of ${tip:0:12} with ${default} returned data this script cannot read"
  if [[ "${cstatus}" =~ ^(identical|behind)$ && "${ahead}" == 0 && "${total}" == 0 && "${mbase}" == "${tip}" ]]; then
    merged="tip ${tip:0:12} is already on ${WT_OWNER}/${WT_REPO} ${default}"
  else
    no_proof "tip ${tip:0:12} is not on ${WT_OWNER}/${WT_REPO} ${default} (compare: ${cstatus}, ${ahead} ahead)"
  fi
fi
token=""

# --- the writes: one worktree, then its branch, only if it has not moved ---
for d in "${repo}/.claude" "${repo}/.claude/worktrees" "${path}"; do
  [[ -d "${d}" && ! -L "${d}" ]] || die "${d} changed during the checks" "${reg_rule}" "${ask_fix}"
done
check_unchanged
"${qgit[@]}" -C "${repo}" worktree remove --force "${path}" >&2 ||
  die "git worktree remove failed for ${path} (git's error is above)" "git must remove the worktree" "${ask_fix}"
"${qgit[@]}" -C "${repo}" update-ref -d "${branch_ref}" "${tip}" >&2 ||
  die "removed ${path}, but branch ${branch} was kept: it moved or could not be deleted" \
    "the branch is deleted only at the tip that was checked" "check it with: git -C ${repo} log -1 ${branch}" "${ask_fix}"

printf 'Removed %s and branch %s (%s).\n' "${path}" "${branch}" "${merged}"
printf 'Not done here: git -C %s pull --ff-only (run it in a normal, sandboxed call).\n' "${repo}"
