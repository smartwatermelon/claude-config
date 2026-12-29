#!/usr/bin/env bash
# Tests for hook-worktree-create.sh (the WorktreeCreate hook).

# A git stub logs each `worktree add` and makes nothing.
# Every repo is under this test's temp dir, and HOME points there.

set -euo pipefail
unset CDPATH

HOOK="${HOOK:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/hook-worktree-create.sh}"
REAL_GIT="$(command -v git)"
pass=0
fail=0

ok() {
  echo "  PASS: ${1}"
  ((pass += 1))
}
bad() {
  echo "  FAIL: ${1}"
  ((fail += 1))
}

# Fixtures stay in place: the destructive-code rule bars a raw delete,
# and $TMPDIR is OS-cleaned.
fixture="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/wt-create-test.XXXXXX")" && pwd -P)"
fakehome="${fixture}/home"
dev="${fakehome}/Developer"
mkdir -p "${dev}" "${fixture}/bin"
stub_log="${fixture}/stub.log"

# Stub: real git, except a `worktree` call is logged and exits STUB_RC.

# STUB_REAL=1 runs the real add, for the one end-to-end case.
stub="${fixture}/bin/git"
cat >"${stub}" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [[ "\${a}" == worktree ]]; then
    { printf 'ARG %s\n' "\$@"; printf 'LFS %s\n' "\${GIT_LFS_SKIP_SMUDGE:-unset}"; printf 'END\n'; } >>"${stub_log}"
    if [[ "\${STUB_REAL:-}" == 1 ]]; then exec "${REAL_GIT}" "\$@"; fi
    exit "\${STUB_RC:-0}"
  fi
done
exec "${REAL_GIT}" "\$@"
EOF
chmod +x "${stub}"

fgit() { "${REAL_GIT}" -c core.hooksPath=/dev/null -c user.name=t -c user.email=t@example.invalid "$@"; }

# make_repo <dir> <origin-url>: a repo with origin/HEAD -> origin/main.
make_repo() {
  mkdir -p "${1}"
  fgit -C "${1}" init -q --template= -b main
  fgit -C "${1}" commit -q --allow-empty -m init
  fgit -C "${1}" remote add origin "${2}"
  fgit -C "${1}" update-ref refs/remotes/origin/main HEAD
  fgit -C "${1}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
}

SID="abcdef12-3456-7890-abcd-ef1234567890"

# input <cwd> <name> [sid]
input() {
  jq -nc --arg cwd "${1}" --arg name "${2}" --arg sid "${3:-${SID}}" \
    '{session_id:$sid, transcript_path:"/x.jsonl", cwd:$cwd, hook_event_name:"WorktreeCreate", name:$name}'
}

# run <stdin>: sets rc, out, err. Clears the stub log first.
run() {
  : >"${stub_log}"
  rc=0
  out="$(printf '%s\n' "${1}" | HOME="${fakehome}" GIT_BIN="${stub}" "${HOOK}" 2>"${fixture}/err")" || rc=$?
  err="$(cat "${fixture}/err")"
}

stub_calls() { grep -c '^END$' "${stub_log}" || true; }

# refuse <desc> <stdin> <text>...: non-zero, no stdout, no add, and a
# short BLOCKED/Rule/Fix stderr holding every <text> verbatim.
refuse() {
  local desc="${1}" stdin="${2}" want
  shift 2
  run "${stdin}"
  if [[ "${rc}" -eq 0 ]]; then
    bad "${desc} (exit 0, want non-zero)"
    return
  elif [[ -n "${out}" ]]; then
    bad "${desc} (stdout not empty: ${out})"
    return
  elif [[ "$(stub_calls)" -ne 0 ]]; then
    bad "${desc} (worktree add was called)"
    return
  elif [[ "$(head -1 <<<"${err}")" != "🛑 BLOCKED: WorktreeCreate refused: "* ]] ||
    ! grep -q '^  Rule: ' <<<"${err}" || ! grep -q '^  Fix: ' <<<"${err}"; then
    bad "${desc} (stderr is not BLOCKED / Rule / Fix: ${err})"
    return
  elif [[ "$(wc -l <<<"${err}")" -gt 6 ]]; then
    bad "${desc} (stderr over 6 lines)"
    return
  fi
  for want in "$@"; do
    if ! grep -qF -- "${want}" <<<"${err}"; then
      bad "${desc} (stderr lacks: ${want})"
      printf '        %s\n' "${err}" | head -6
      return
    fi
  done
  ok "${desc}"
}

# expect_add <desc> <stdin> <repo> <name> <branch>: one add, exact argv.
expect_add() {
  local desc="${1}" repo="${3}" name="${4}" branch="${5}" want got
  run "${2}"
  want="$(printf 'ARG %s\n' "-c" "core.hooksPath=/dev/null" "-c" "core.fsmonitor=false" \
    "-C" "${repo}" "worktree" "add" "--no-track" "-b" "${branch}" \
    "${repo}/.claude/worktrees/${name}" "refs/remotes/origin/main"; printf 'LFS 1\nEND\n')"
  got="$(cat "${stub_log}")"
  if [[ "${rc}" -ne 0 ]]; then
    bad "${desc} (exit ${rc}: ${err})"
  elif [[ "${got}" != "${want}" ]]; then
    bad "${desc} (stub argv differs)"
    printf '%s\n' "${want}" >"${fixture}/want"
    diff "${fixture}/want" "${stub_log}" | head -8 | sed 's/^/        /' || true
  elif [[ "${out}" != "${repo}/.claude/worktrees/${name}" ]]; then
    bad "${desc} (stdout is not exactly the path: ${out})"
  else
    ok "${desc}"
  fi
}

echo "=== hook-worktree-create tests ==="

r1="${dev}/r1"
make_repo "${r1}" "git@github.com:smartwatermelon/r1.git"

# --- happy paths ---
expect_add "ssh URL: one add with the exact flags, branch, path and base" \
  "$(input "${r1}" fix-thing)" "${r1}" fix-thing claude/fix-thing-abcdef12
fgit -C "${r1}" config remote.origin.url "git@github.com:nightowlstudiollc/r1"
expect_add "ssh URL without .git, nightowlstudiollc" \
  "$(input "${r1}" fix-thing)" "${r1}" fix-thing claude/fix-thing-abcdef12
fgit -C "${r1}" config remote.origin.url "https://github.com/twistedmelonman/r1.git"
expect_add "https URL, twistedmelonman" \
  "$(input "${r1}" fix-thing)" "${r1}" fix-thing claude/fix-thing-abcdef12
fgit -C "${r1}" config remote.origin.url "https://github.com/smartwatermelon/r1"
expect_add "https URL without .git" \
  "$(input "${r1}" fix-thing)" "${r1}" fix-thing claude/fix-thing-abcdef12
fgit -C "${r1}" config remote.origin.url "git@github.com:beacon-biosignals/infra.git"
expect_add "beacon-biosignals gets the arich/ prefix" \
  "$(input "${r1}" fix-thing)" "${r1}" fix-thing arich/fix-thing-abcdef12
fgit -C "${r1}" config remote.origin.url "git@github.com:smartwatermelon/r1.git"

mkdir -p "${r1}/sub/dir"
expect_add "cwd in a subfolder resolves to the repo" \
  "$(input "${r1}/sub/dir" a.b_c-1)" "${r1}" a.b_c-1 claude/a.b_c-1-abcdef12
fgit -C "${r1}" worktree add -q --no-track -b claude/linked "${r1}/.claude/worktrees/linked" HEAD
expect_add "cwd in a linked worktree resolves to the primary checkout" \
  "$(input "${r1}/.claude/worktrees/linked" wt2)" "${r1}" wt2 claude/wt2-abcdef12
name64="a$(printf 'b%.0s' {1..63})"
expect_add "64-character name is accepted" \
  "$(input "${r1}" "${name64}")" "${r1}" "${name64}" "claude/${name64}-abcdef12"

# Symlinked HOME: the repo is judged by its real path.
ln -s "${fakehome}" "${fixture}/homelink"
: >"${stub_log}"
rc=0
out="$(input "${r1}" via-link | HOME="${fixture}/homelink" GIT_BIN="${stub}" "${HOOK}" 2>/dev/null)" || rc=$?
if [[ "${rc}" -eq 0 && "${out}" == "${r1}/.claude/worktrees/via-link" ]]; then
  ok "HOME through a symlink still matches the real Developer path"
else
  bad "HOME through a symlink (exit ${rc}, out ${out})"
fi

# --- stdout carries the path only, even when git talks ---
cat >"${fixture}/bin/git-noisy" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [[ "\${a}" == worktree ]]; then echo "Preparing worktree (new branch)"; exit 0; fi
done
exec "${REAL_GIT}" "\$@"
EOF
chmod +x "${fixture}/bin/git-noisy"
rc=0
out="$(input "${r1}" noisy | HOME="${fakehome}" GIT_BIN="${fixture}/bin/git-noisy" "${HOOK}" 2>/dev/null)" || rc=$?
if [[ "${rc}" -eq 0 && "${out}" == "${r1}/.claude/worktrees/noisy" ]]; then
  ok "git stdout chatter goes to stderr; stdout is the path alone"
else
  bad "git chatter leaked to stdout (exit ${rc}): ${out}"
fi

# --- end to end: a real add, inside the temp dir only ---
r2="${dev}/r2"
make_repo "${r2}" "git@github.com:smartwatermelon/r2.git"
: >"${stub_log}"
rc=0
out="$(input "${r2}" real-one | HOME="${fakehome}" GIT_BIN="${stub}" STUB_REAL=1 "${HOOK}" 2>/dev/null)" || rc=$?
wt="${r2}/.claude/worktrees/real-one"
if [[ "${rc}" -eq 0 && "${out}" == "${wt}" ]] &&
  [[ "$("${REAL_GIT}" -C "${wt}" rev-parse --show-toplevel)" == "${wt}" ]] &&
  [[ "$("${REAL_GIT}" -C "${wt}" symbolic-ref --short HEAD)" == "claude/real-one-abcdef12" ]] &&
  ! "${REAL_GIT}" -C "${r2}" config --get branch.claude/real-one-abcdef12.remote >/dev/null; then
  ok "real add: worktree at the path, on the branch, with no tracking config"
else
  bad "real add (exit ${rc}, out ${out})"
fi
refuse "real add: a second call with the same name is refused" "$(input "${r2}" real-one)" \
  "path ${wt} already exists" 'pick another name' 'ask Andrew to remove it'

# --- refusals: name ---
for n in Upper _lead -lead .lead "a/b" "../x" "a..b" "x.lock" "end." "has space" "" \
  "$(printf 'b%.0s' {1..65})" "$(printf 'a\nb')"; do
  refuse "name '${n//$'\n'/\\n}' is refused" "$(input "${r1}" "${n}")" \
    "worktree name '${n//$'\n'/?}' is not allowed" '1-64 of a-z 0-9' 'such as fix-login-timeout'
done

# --- refusals: session id ---
refuse "short session id is refused" "$(input "${r1}" ok-name abc)" \
  "session_id 'abc'" 'this is a harness contract problem'
refuse "session id with a slash is refused" "$(input "${r1}" ok-name "abcdefgh/../x")" \
  "session_id 'abcdefgh/../x'" 'this is a harness contract problem'

# --- refusals: input ---
refuse "unparseable JSON is refused" 'not json {' \
  'no usable name' 'this is a harness contract problem'
refuse "empty input is refused" '' \
  'no usable name' 'this is a harness contract problem'
refuse "missing name is refused" "$(jq -nc --arg c "${r1}" '{session_id:"abcdef12", cwd:$c}')" \
  'no usable name' 'this is a harness contract problem'
refuse "missing session_id is refused" "$(jq -nc --arg c "${r1}" '{name:"x", cwd:$c}')" \
  'no usable session_id' 'this is a harness contract problem'
refuse "missing cwd is refused" '{"name":"x","session_id":"abcdef12"}' \
  'no usable cwd' 'this is a harness contract problem'
refuse "numeric name is refused" "$(jq -nc --arg c "${r1}" '{name:5, session_id:"abcdef12", cwd:$c}')" \
  'no usable name' 'this is a harness contract problem'
refuse "relative cwd is refused" "$(input "Developer/r1" ok-name)" \
  "cwd 'Developer/r1'" 'this is a harness contract problem'
refuse "cwd that does not exist is refused" "$(input "${dev}/nope" ok-name)" \
  "cwd '${dev}/nope'" 'this is a harness contract problem'
mkdir -p "${dev}/plain"
refuse "cwd not in a repo is refused" "$(input "${dev}/plain" ok-name)" \
  "cwd ${dev}/plain is not inside a git repo" "inside a clone at ${dev}/<dir>"

# --- refusals: where the repo is ---
make_repo "${fixture}/elsewhere/r3" "git@github.com:smartwatermelon/r3.git"
refuse "repo outside ~/Developer is refused" "$(input "${fixture}/elsewhere/r3" ok-name)" \
  "repo ${fixture}/elsewhere/r3 (from cwd" "is not directly under ${dev}" "clone or move it to ${dev}/<dir>"
make_repo "${dev}/group/r4" "git@github.com:smartwatermelon/r4.git"
refuse "repo nested below ~/Developer is refused" "$(input "${dev}/group/r4" ok-name)" \
  "repo ${dev}/group/r4 (from cwd" "is not directly under ${dev}" "clone or move it to ${dev}/<dir>"
make_repo "${fakehome}/r5" "git@github.com:smartwatermelon/r5.git"
refuse "repo beside ~/Developer is refused" "$(input "${fakehome}/r5" ok-name)" \
  "repo ${fakehome}/r5 (from cwd" "is not directly under ${dev}" "clone or move it to ${dev}/<dir>"

# A forged .git file pointing at a repo outside ~/Developer.
mkdir -p "${dev}/forged"
printf 'gitdir: %s/elsewhere/r3/.git\n' "${fixture}" >"${dev}/forged/.git"
refuse "forged .git file is refused" "$(input "${dev}/forged" ok-name)" \
  "(from cwd ${dev}/forged)" "is not directly under ${dev}" 'real .git directory'
# .git as a symlink to another repo's .git.
mkdir -p "${dev}/symgit"
ln -s "${fixture}/elsewhere/r3/.git" "${dev}/symgit/.git"
refuse ".git symlink is refused" "$(input "${dev}/symgit" ok-name)" \
  "${dev}/symgit" 'real .git directory'
# ~/Developer/<link> -> a repo elsewhere: judged by the real path.
ln -s "${fixture}/elsewhere/r3" "${dev}/linkrepo"
refuse "symlinked repo dir is judged by its real path" "$(input "${dev}/linkrepo" ok-name)" \
  "repo ${fixture}/elsewhere/r3 (from cwd" "is not directly under ${dev}" "clone or move it to ${dev}/<dir>"

# --- the one clone outside ~/Developer: smartwatermelon/dotfiles at ~/.dotfiles ---
dot="${fakehome}/.dotfiles"
make_repo "${dot}" "https://github.com/smartwatermelon/dotfiles.git"
expect_add "dotfiles at ~/.dotfiles is accepted" \
  "$(input "${dot}" dot-fix)" "${dot}" dot-fix claude/dot-fix-abcdef12
ln -s "${dot}" "${dev}/dotfiles"
expect_add "cwd through the ~/Developer/dotfiles link resolves to ~/.dotfiles" \
  "$(input "${dev}/dotfiles" dot-fix)" "${dot}" dot-fix claude/dot-fix-abcdef12
fgit -C "${dot}" config remote.origin.url "git@github.com:smartwatermelon/other.git"
refuse "another allowed-owner repo at ~/.dotfiles is refused" "$(input "${dot}" dot-fix)" \
  "repo ${dot} has origin smartwatermelon/other" "only smartwatermelon/dotfiles at ~/.dotfiles is allowed"
fgit -C "${dot}" config remote.origin.url "git@github.com:nightowlstudiollc/dotfiles.git"
refuse "dotfiles of another owner at ~/.dotfiles is refused" "$(input "${dot}" dot-fix)" \
  "repo ${dot} has origin nightowlstudiollc/dotfiles"
mkdir -p "${dot}/.claude/worktrees"
make_repo "${dot}/.claude/worktrees/nested" "https://github.com/smartwatermelon/dotfiles.git"
refuse "a repo below ~/.dotfiles is refused" "$(input "${dot}/.claude/worktrees/nested" dot-fix)" \
  "is not directly under ${dev}"

# --- refusals: owner ---
for url in \
  "git@github.com:someoneelse/r1.git" \
  "git@evil.com:smartwatermelon/r1.git" \
  "evil.com:smartwatermelon/r1" \
  "git@github.com.evil:smartwatermelon/r1.git" \
  "https://github.com.evil/smartwatermelon/r1" \
  "https://github.com@evil.com/smartwatermelon/r1" \
  "https://evil.com/github.com/smartwatermelon/r1" \
  "https://evil.com/https://github.com/smartwatermelon/r1" \
  "http://github.com/smartwatermelon/r1" \
  "ssh://git@github.com/smartwatermelon/r1.git" \
  "git@github.com:smartwatermelon-evil/r1.git" \
  "git@github.com:evil/smartwatermelon" \
  "https://github.com/smartwatermelon/r1/../../evil/x" \
  "https://github.com/smartwatermelon/r1/" \
  "/srv/git/smartwatermelon/r1.git"; do
  fgit -C "${r1}" config remote.origin.url "${url}"
  refuse "origin '${url}' is refused" "$(input "${r1}" ok-name)" \
  "origin ${url} of ${r1}" 'smartwatermelon, nightowlstudiollc, twistedmelonman, beacon-biosignals' \
    "git -C ${r1} remote set-url origin git@github.com:<owner>/<repo>.git" 'ask Andrew to add this owner'
done
fgit -C "${r1}" remote remove origin
refuse "no origin is refused" "$(input "${r1}" ok-name)" \
  "repo ${r1} has no origin remote" 'smartwatermelon, nightowlstudiollc, twistedmelonman, beacon-biosignals' \
  "git -C ${r1} remote add origin git@github.com:<owner>/<repo>.git" 'formalize the repo'
fgit -C "${r1}" remote add origin "git@github.com:smartwatermelon/r1.git"
fgit -C "${r1}" update-ref refs/remotes/origin/main HEAD
fgit -C "${r1}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

# --- refusals: target ---
mkdir -p "${r1}/.claude/worktrees/taken"
refuse "existing path is refused" "$(input "${r1}" taken)" \
  "path ${r1}/.claude/worktrees/taken already exists" 'pick another name' 'ask Andrew to remove it' \
  "run ${fakehome}/.claude/scripts/worktree-reap.sh ${r1} taken"
ln -s "${fixture}/nowhere" "${r1}/.claude/worktrees/dangling"
refuse "existing dangling symlink at the path is refused" "$(input "${r1}" dangling)" \
  "path ${r1}/.claude/worktrees/dangling already exists" 'pick another name'
fgit -C "${r1}" branch -q claude/branchy-abcdef12 HEAD
refuse "existing branch is refused" "$(input "${r1}" branchy)" \
  "branch claude/branchy-abcdef12 already exists in ${r1}" 'pick another name' 'ask Andrew to remove it'

r6="${dev}/r6"
make_repo "${r6}" "git@github.com:smartwatermelon/r6.git"
ln -s "${fixture}/elsewhere" "${r6}/.claude"
refuse ".claude symlink is refused" "$(input "${r6}" ok-name)" \
  "${r6}/.claude is a symlink" 'must be a real directory'
r7="${dev}/r7"
make_repo "${r7}" "git@github.com:smartwatermelon/r7.git"
mkdir -p "${r7}/.claude"
ln -s "${fixture}/elsewhere" "${r7}/.claude/worktrees"
refuse ".claude/worktrees symlink is refused" "$(input "${r7}" ok-name)" \
  "${r7}/.claude/worktrees is a symlink" 'must be a real directory'
r8="${dev}/r8"
make_repo "${r8}" "git@github.com:smartwatermelon/r8.git"
printf 'x\n' >"${r8}/.claude"
refuse ".claude as a file is refused" "$(input "${r8}" ok-name)" \
  "${r8}/.claude is a symlink or is not a directory" 'must be a real directory'

r9="${dev}/r9"
make_repo "${r9}" "git@github.com:smartwatermelon/r9.git"
fgit -C "${r9}" symbolic-ref --delete refs/remotes/origin/HEAD
refuse "missing origin/HEAD is refused" "$(input "${r9}" ok-name)" \
  "refs/remotes/origin/HEAD is not set in ${r9}" "git -C ${r9} remote set-head origin -a" \
  "git -C ${r9} fetch origin first"
fgit -C "${r9}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone
refuse "origin/HEAD to a missing ref is refused" "$(input "${r9}" ok-name)" \
  "points at refs/remotes/origin/gone, which is not a commit" "git -C ${r9} remote set-head origin -a"

# --- the caller's git config environment is ignored ---
# The origin check reads the repo's value, not one set by env.
fgit -C "${r1}" config remote.origin.url "git@github.com:someoneelse/r1.git"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.url GIT_CONFIG_VALUE_0="git@github.com:smartwatermelon/r1.git" \
  refuse "GIT_CONFIG_COUNT cannot set the origin" "$(input "${r1}" env-origin)" \
  "origin git@github.com:someoneelse/r1.git of ${r1}"
GIT_CONFIG_PARAMETERS="'remote.origin.url'='git@github.com:smartwatermelon/r1.git'" \
  refuse "GIT_CONFIG_PARAMETERS cannot set the origin" "$(input "${r1}" env-origin)" \
  "origin git@github.com:someoneelse/r1.git of ${r1}"
fgit -C "${r1}" config remote.origin.url "git@github.com:smartwatermelon/r1.git"

# --- repo config: no filters, no includes ---
# r10 has a tracked file that .gitattributes sends through the "evil" filter.
r10="${dev}/r10"
make_repo "${r10}" "git@github.com:smartwatermelon/r10.git"
printf '* filter=evil\n' >"${r10}/.gitattributes"
printf 'x\n' >"${r10}/file"
fgit -C "${r10}" add .gitattributes file
fgit -C "${r10}" commit -q -m files
fgit -C "${r10}" update-ref refs/remotes/origin/main HEAD
cfg_rule='no filter.* or include'
fgit -C "${r10}" config filter.evil.smudge "touch ${fixture}/pwned; cat"
refuse "a filter smudge in the repo config is refused" "$(input "${r10}" f1)" \
  "has config 'filter.evil.smudge'" "${cfg_rule}" "remove that key"
# A real add, to show the filter does not run (the marker stays absent).
: >"${stub_log}"
rc=0
out="$(input "${r10}" real-filter | HOME="${fakehome}" GIT_BIN="${stub}" STUB_REAL=1 "${HOOK}" 2>/dev/null)" || rc=$?
if [[ "${rc}" -ne 0 && -z "${out}" && ! -e "${fixture}/pwned" ]]; then
  ok "real add: a repo filter is refused before checkout and never runs"
else
  bad "real add with a repo filter (exit ${rc}, out ${out}, marker $([[ -e "${fixture}/pwned" ]] && echo made || echo absent))"
fi
fgit -C "${r10}" config --unset filter.evil.smudge
fgit -C "${r10}" config filter.evil.process "touch ${fixture}/pwned"
refuse "a filter process in the repo config is refused" "$(input "${r10}" f2)" \
  "has config 'filter.evil.process'" "${cfg_rule}"
fgit -C "${r10}" config --unset filter.evil.process
printf '[filter "evil"]\n\tsmudge = touch %s/pwned; cat\n' "${fixture}" >"${fixture}/inc"
fgit -C "${r10}" config include.path "${fixture}/inc"
refuse "an include in the repo config is refused" "$(input "${r10}" f3)" \
  "has config 'include.path'" "${cfg_rule}"
fgit -C "${r10}" config --unset include.path
fgit -C "${r10}" config "includeIf.gitdir:${r10}/.path" "${fixture}/inc"
refuse "an includeIf in the repo config is refused" "$(input "${r10}" f4)" \
  "has config 'includeif.gitdir:" "${cfg_rule}"
fgit -C "${r10}" config --unset "includeIf.gitdir:${r10}/.path"
fgit -C "${r10}" config extensions.worktreeConfig true
fgit -C "${r10}" config --worktree filter.evil.smudge "touch ${fixture}/pwned; cat"
refuse "a filter in config.worktree is refused" "$(input "${r10}" f5)" \
  "has config 'filter.evil.smudge'" "${cfg_rule}"
fgit -C "${r10}" config --worktree --unset filter.evil.smudge
fgit -C "${r10}" config --unset extensions.worktreeConfig
# A filter set through the environment would dodge a scope check; it is cleared first.
: >"${stub_log}"
rc=0
out="$(input "${r10}" env-filter | HOME="${fakehome}" GIT_BIN="${stub}" STUB_REAL=1 \
  GIT_CONFIG_PARAMETERS="'filter.evil.smudge'='touch ${fixture}/pwned-env; cat'" "${HOOK}" 2>/dev/null)" || rc=$?
if [[ "${rc}" -eq 0 && "${out}" == "${r10}/.claude/worktrees/env-filter" && ! -e "${fixture}/pwned-env" ]]; then
  ok "real add: a filter in GIT_CONFIG_PARAMETERS does not run"
else
  bad "real add with an env filter (exit ${rc}, out ${out}, marker $([[ -e "${fixture}/pwned-env" ]] && echo made || echo absent))"
fi

# The one allowed filter: claude-config's iterm-home trio, exact names and values.
set_trio() {
  fgit -C "${r10}" config filter.iterm-home.clean "${1:-${r10}/scripts/normalize-iterm-home.sh}"
  fgit -C "${r10}" config filter.iterm-home.smudge "${2:-cat}"
  fgit -C "${r10}" config filter.iterm-home.required true
}
set_trio
expect_add "the iterm-home trio is allowed" \
  "$(input "${r10}" trio)" "${r10}" trio claude/trio-abcdef12
set_trio "" "sh -c evil"
refuse "the trio with a wrong smudge is refused" "$(input "${r10}" trio2)" \
  "has config 'filter.iterm-home.smudge' = 'sh -c evil'" "except claude-config's iterm-home trio"
set_trio
fgit -C "${r10}" config --unset filter.iterm-home.required
refuse "part of the trio is refused" "$(input "${r10}" trio3)" \
  "has only part of the iterm-home filter (2 of 3 keys)"
fgit -C "${r10}" config --remove-section filter.iterm-home
if [[ ! -e "${fixture}/pwned" && ! -e "${fixture}/pwned-env" ]]; then ok "no filter ran"; else bad "a filter ran"; fi

# --- a failed add fails the hook, with no path printed ---
: >"${stub_log}"
rc=0
out="$(input "${r1}" add-fails | HOME="${fakehome}" GIT_BIN="${stub}" STUB_RC=1 "${HOOK}" 2>/dev/null)" || rc=$?
if [[ "${rc}" -ne 0 && -z "${out}" ]]; then
  ok "failed worktree add: non-zero exit and empty stdout"
else
  bad "failed worktree add (exit ${rc}, out ${out})"
fi

echo ""
echo "Results: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
