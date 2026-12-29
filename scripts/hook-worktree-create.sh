#!/usr/bin/env bash
# Hook: WorktreeCreate. Makes worktrees for EnterWorktree name=,
# isolation: "worktree" and --worktree.

# Runs outside the sandbox, so it can write .git/worktrees.
# Keep it small: no fetch, no network, no credentials.

# stdin: JSON with session_id, cwd, name. stdout: the path only.
# Any refusal exits 1, which fails the creation.

# Makes <repo>/.claude/worktrees/<name> on <prefix>/<name>-<sid8>
# from origin/HEAD. Prefix: claude/, or arich/ for beacon-biosignals.

# Called by: machine-settings/base.json hooks.WorktreeCreate

set -euo pipefail

# Injected so tests can stub the one `worktree add` call.
GIT_BIN="${GIT_BIN:-git}"

# Keep the caller's git environment out of every call below.
# As worktree-reap.sh; without GIT_CONFIG_COUNT, KEY_n/VALUE_n are unread.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_NAMESPACE

# Name and owner rules: lib-worktree.sh, shared with worktree-reap.sh.

# Found by this file's real path: ~/.claude/scripts holds per-file links.
self=$(realpath -- "${BASH_SOURCE[0]}" 2>/dev/null) || self=""
if [[ -z "${self}" || ! -r "${self%/*}/lib-worktree.sh" ]]; then
  printf '🛑 BLOCKED: WorktreeCreate refused: lib-worktree.sh is missing beside %s\n' "${self:-this script}" >&2
  printf '  Rule: the hook needs its shared rules file\n  Fix: run claude-config-deploy, or ask Andrew\n' >&2
  exit 1
fi
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-worktree.sh
source "${self%/*}/lib-worktree.sh"
NAME_RULE="${WT_NAME_RULE}"
OWNERS="${WT_OWNERS}"

# die <what was refused> <the rule> <fix line>...: stderr only, exit 1.
die() {
  printf '🛑 BLOCKED: WorktreeCreate refused: %s\n' "${1//[[:cntrl:]]/?}" >&2
  printf '  Rule: %s\n' "${2}" >&2
  shift 2
  local line
  for line in "$@"; do printf '  Fix: %s\n' "${line//[[:cntrl:]]/?}" >&2; done
  exit 1
}

# die_input <field>: the harness sent input this hook cannot use.
die_input() {
  die "hook input has no usable ${1}" \
    "the harness sends JSON with string fields session_id, cwd and name" \
    "this is a harness contract problem, not a user error; report it with the Claude Code version"
}

# die_owner <what> <remote verb>: the repo is not a clone of an allowed owner.
die_owner() {
  die "${1}" \
    "harness worktrees work only in a clone under ~/Developer whose origin owner is one of: ${OWNERS}" \
    "formalize the repo: push it to one of those owners and run: git -C ${repo} remote ${2} origin git@github.com:<owner>/<repo>.git" \
    "or ask Andrew to add this owner to scripts/hook-worktree-create.sh"
}

# git with no repo hooks and no fsmonitor daemon, on every call.
qgit=("${GIT_BIN}" -c core.hooksPath=/dev/null -c core.fsmonitor=false)

input=$(cat) || die_input "stdin"
name=$(jq -er '.name | strings' <<<"${input}" 2>/dev/null) || die_input "name"
sid=$(jq -er '.session_id | strings' <<<"${input}" 2>/dev/null) || die_input "session_id"
cwd=$(jq -er '.cwd | strings' <<<"${input}" 2>/dev/null) || die_input "cwd"

# The name becomes a path part and a branch part: a plain slug only.
if ! wt_name_ok "${name}"; then
  die "worktree name '${name}' is not allowed" "name: ${NAME_RULE}" \
    "use a name such as fix-login-timeout"
fi
[[ "${sid}" =~ ^[A-Za-z0-9-]{8,}$ ]] ||
  die "session_id '${sid}' is not usable" "session_id: 8 or more letters, digits or dashes" \
    "this is a harness contract problem, not a user error; report it with the Claude Code version"
[[ "${cwd}" == /* && -d "${cwd}" ]] ||
  die "cwd '${cwd}' is not an existing absolute directory" "cwd: an absolute path to a directory inside the repo" \
    "this is a harness contract problem, not a user error; report it with the Claude Code version"

# --- the repo: a primary checkout directly under ~/Developer, or ~/.dotfiles ---
dev=$(cd -P -- "${HOME}/Developer" 2>/dev/null && pwd -P) ||
  die "${HOME}/Developer does not exist" "harness worktrees work only in a clone directly under ~/Developer/<dir>" \
    "clone the repo to ~/Developer/<dir> and start the session there"
repo_rule="the repo must be a clone directly under ${dev}/<dir> (${WT_PLACE_ALSO}), with a real .git directory"
common=$("${qgit[@]}" -C "${cwd}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
  die "cwd ${cwd} is not inside a git repo" "${repo_rule}" \
    "start the session (or cd) inside a clone at ${dev}/<dir>"
[[ "${common}" == /*/.git ]] ||
  die "git dir ${common} of ${cwd} is not <repo>/.git" "${repo_rule}" \
    "use a normal clone at ${dev}/<dir>; .git must be a real directory, not a file or a symlink"
repo=$(cd -P -- "${common%/.git}" 2>/dev/null && pwd -P) ||
  die "cannot resolve the repo that owns ${common}" "${repo_rule}" "use a normal clone at ${dev}/<dir>"
place=0
wt_place "${repo}" "${dev}" || place=$?
[[ "${place}" -ne 1 ]] ||
  die "repo ${repo} (from cwd ${cwd}) is not directly under ${dev}" "${repo_rule}" \
    "clone or move it to ${dev}/<dir>, then start the session there"
[[ -d "${repo}/.git" && ! -L "${repo}/.git" ]] ||
  die "${repo}/.git is not a real directory" "${repo_rule}" \
    "replace it with a normal clone at ${dev}/<dir>"
common_real=$(cd -P -- "${common}" 2>/dev/null && pwd -P) || common_real=""
[[ "${common_real}" == "${repo}/.git" ]] ||
  die "git dir ${common} resolves to ${common_real:-nothing}, not ${repo}/.git" "${repo_rule}" \
    "replace it with a normal clone at ${dev}/<dir>"

# --- repo config: the checkout below must run no filter the agent could set ---
cfg_rc=0
wt_check_config "${repo}" "${qgit[@]}" -C "${repo}" || cfg_rc=$?
case "${cfg_rc}" in
  0) ;;
  2) die "cannot read the git config of ${repo}" "${WT_CFG_RULE}" "ask Andrew" ;;
  3) die "${repo} ${WT_CFG_BAD}" "${WT_CFG_RULE}" "${WT_CFG_PART_FIX}" ;;
  *) die "${repo} ${WT_CFG_BAD}" "${WT_CFG_RULE}" \
    "remove that key from ${repo}/.git/config (or config.worktree), or ask Andrew" ;;
esac

# --- the owner, from the raw config value ---
# Agent sessions may see a rewritten URL (insteadOf); this reads the stored one.
origin=$("${qgit[@]}" -C "${repo}" config --get remote.origin.url 2>/dev/null) ||
  die_owner "repo ${repo} has no origin remote" add
wt_parse_origin "${origin}" ||
  die_owner "origin ${origin} of ${repo} is not a GitHub repo of an allowed owner" set-url
wt_place_origin_ok "${place}" ||
  die "repo ${repo} has origin ${WT_OWNER}/${WT_REPO}" "outside ${dev}, only ${WT_HOME_CLONE} at ~/.dotfiles is allowed" \
    "clone or move it to ${dev}/<dir>, then start the session there"
prefix="${WT_PREFIX}"

# --- the target: no symlinks on the way, nothing there yet ---
for d in "${repo}/.claude" "${repo}/.claude/worktrees"; do
  if [[ -L "${d}" || (-e "${d}" && ! -d "${d}") ]]; then
    die "${d} is a symlink or is not a directory" "${d} must be a real directory (or not exist yet)" \
      "replace ${d} with a real directory; ask Andrew if you did not make it"
  fi
done
path="${repo}/.claude/worktrees/${name}"
taken_fix="pick another name; if it is left over from merged work, run ${HOME}/.claude/scripts/worktree-reap.sh ${repo} ${name}, or ask Andrew to remove it"
[[ ! -e "${path}" && ! -L "${path}" ]] ||
  die "path ${path} already exists" "the worktree path must not exist yet" "${taken_fix}"

branch="${prefix}/${name}-${sid:0:8}"
if "${qgit[@]}" -C "${repo}" show-ref --verify --quiet "refs/heads/${branch}"; then
  die "branch ${branch} already exists in ${repo}" "the new branch must not exist yet" "${taken_fix}"
fi

head_rule="refs/remotes/origin/HEAD must point at a fetched origin branch; it is the worktree's base"
head_fix="run: git -C ${repo} remote set-head origin -a (if origin was never fetched, run git -C ${repo} fetch origin first)"
base=$("${qgit[@]}" -C "${repo}" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) ||
  die "refs/remotes/origin/HEAD is not set in ${repo}" "${head_rule}" "${head_fix}"
[[ "${base}" =~ ^refs/remotes/origin/[A-Za-z0-9._/-]+$ ]] ||
  die "origin/HEAD in ${repo} points at ${base}" "${head_rule}" "${head_fix}"
"${qgit[@]}" -C "${repo}" rev-parse --verify --quiet "${base}^{commit}" >/dev/null ||
  die "origin/HEAD in ${repo} points at ${base}, which is not a commit" "${head_rule}" "${head_fix}"

# The one write. LFS smudge off: it could fetch over the network.
GIT_LFS_SKIP_SMUDGE=1 "${qgit[@]}" -C "${repo}" worktree add --no-track -b "${branch}" "${path}" "${base}" >&2 ||
  die "git worktree add failed for ${path} (git's error is above)" "git must make the worktree" \
    "read git's error above; if a stale worktree entry blocks it, ask Andrew to clean it up"

printf '%s\n' "${path}"
