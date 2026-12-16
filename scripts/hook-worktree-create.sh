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
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY

# Shared with hook-block-enter-worktree.sh: keep the two in step.
NAME_RE='^[a-z0-9][a-z0-9._-]{0,63}$'

die() {
  printf '🛑 WorktreeCreate refused: %s\n' "${1}" >&2
  exit 1
}

# git with no repo hooks and no fsmonitor daemon, on every call.
qgit=("${GIT_BIN}" -c core.hooksPath=/dev/null -c core.fsmonitor=false)

input=$(cat) || die "could not read hook input"
name=$(jq -er '.name | strings' <<<"${input}" 2>/dev/null) || die "input has no string name"
sid=$(jq -er '.session_id | strings' <<<"${input}" 2>/dev/null) || die "input has no string session_id"
cwd=$(jq -er '.cwd | strings' <<<"${input}" 2>/dev/null) || die "input has no string cwd"

# The name becomes a path part and a branch part: a plain slug only.
[[ "${name}" =~ ${NAME_RE} ]] || die "name is not a slug matching ${NAME_RE}"
[[ "${name}" != *..* && "${name}" != *. && "${name}" != *.lock ]] ||
  die "name is not a valid branch part: ${name}"
[[ "${sid}" =~ ^[A-Za-z0-9-]{8,}$ ]] || die "session_id is not 8+ letters, digits or dashes"
[[ "${cwd}" == /* && -d "${cwd}" ]] || die "cwd is not an absolute directory: ${cwd}"

# --- the repo: a primary checkout directly under ~/Developer ---
dev=$(cd -P -- "${HOME}/Developer" 2>/dev/null && pwd -P) || die "no ${HOME}/Developer directory"
common=$("${qgit[@]}" -C "${cwd}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
  die "cwd is not in a git repo: ${cwd}"
[[ "${common}" == /*/.git ]] || die "git common dir is not <repo>/.git: ${common}"
repo=$(cd -P -- "${common%/.git}" 2>/dev/null && pwd -P) || die "cannot resolve repo of ${common}"
[[ "${repo%/*}" == "${dev}" ]] || die "repo is not directly under ${dev}: ${repo}"
[[ -d "${repo}/.git" && ! -L "${repo}/.git" ]] || die "${repo}/.git is not a real directory"
common_real=$(cd -P -- "${common}" 2>/dev/null && pwd -P) || die "cannot resolve ${common}"
[[ "${common_real}" == "${repo}/.git" ]] || die "git common dir is not ${repo}/.git"

# --- the owner, from the raw config value ---
# Agent sessions may see a rewritten URL (insteadOf); this reads the stored one.
origin=$("${qgit[@]}" -C "${repo}" config --get remote.origin.url 2>/dev/null) || die "repo has no origin URL"
url_tail='([A-Za-z0-9-]+)/[A-Za-z0-9._-]+$'
owner=""
if [[ "${origin}" =~ ^git@github\.com:${url_tail} || "${origin}" =~ ^https://github\.com/${url_tail} ]]; then
  owner="${BASH_REMATCH[1]}"
fi
case "${owner}" in
  smartwatermelon | nightowlstudiollc | twistedmelonman) prefix=claude ;;
  beacon-biosignals) prefix=arich ;;
  *) die "origin is not a GitHub repo of an allowed owner: ${origin}" ;;
esac

# --- the target: no symlinks on the way, nothing there yet ---
for d in "${repo}/.claude" "${repo}/.claude/worktrees"; do
  [[ ! -L "${d}" ]] || die "${d} is a symlink"
  [[ ! -e "${d}" || -d "${d}" ]] || die "${d} is not a directory"
done
path="${repo}/.claude/worktrees/${name}"
[[ ! -e "${path}" && ! -L "${path}" ]] || die "path exists: ${path}"

branch="${prefix}/${name}-${sid:0:8}"
if "${qgit[@]}" -C "${repo}" show-ref --verify --quiet "refs/heads/${branch}"; then
  die "branch exists: ${branch}"
fi

base=$("${qgit[@]}" -C "${repo}" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) ||
  die "refs/remotes/origin/HEAD is not set (git remote set-head origin --auto)"
[[ "${base}" =~ ^refs/remotes/origin/[A-Za-z0-9._/-]+$ ]] || die "origin/HEAD target is odd: ${base}"
"${qgit[@]}" -C "${repo}" rev-parse --verify --quiet "${base}^{commit}" >/dev/null ||
  die "origin/HEAD target ${base} is not a commit"

# The one write. LFS smudge off: it could fetch over the network.
GIT_LFS_SKIP_SMUDGE=1 "${qgit[@]}" -C "${repo}" worktree add --no-track -b "${branch}" "${path}" "${base}" >&2 ||
  die "git worktree add failed for ${path}"

printf '%s\n' "${path}"
