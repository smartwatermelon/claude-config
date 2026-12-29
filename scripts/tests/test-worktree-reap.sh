#!/usr/bin/env bash
# Tests for worktree-reap.sh.

# Every git call goes through a default-deny stub: reads run real git
# inside this test's temp dir; writes are only logged.

# op, openssl and curl are stubs too, so nothing reaches 1Password or GitHub.
# HOME points into the temp dir; no test path leaves it.

set -euo pipefail
unset CDPATH

SCRIPT="${SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/worktree-reap.sh}"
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
fixture="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/wt-reap-test.XXXXXX")" && pwd -P)"
fakehome="${fixture}/home"
dev="${fakehome}/Developer"
mkdir -p "${dev}" "${fixture}/bin"
git_log="${fixture}/git.log"
curl_log="${fixture}/curl.log"
pulls="${fixture}/pulls.json"
# The repo and compare answers; STUB_REPO_FAIL=1 or STUB_COMPARE_FAIL=1 makes one an HTTP error.
repojson="${fixture}/repo.json"
compare="${fixture}/compare.json"

# --- the git stub: an allowlist of read-only forms runs real git; the rest is logged only ---
stub="${fixture}/bin/git"
cat >"${stub}" <<EOF
#!/usr/bin/env bash
fx="${fixture}"
log="${git_log}"
args=("\$@")
i=0
cdir=""
while [[ \${i} -lt \${#args[@]} ]]; do
  case "\${args[\${i}]}" in
    -c | -C)
      [[ "\${args[\${i}]}" == -C ]] && cdir="\${args[\$((i + 1))]}"
      i=\$((i + 2))
      ;;
    --attr-source=*) i=\$((i + 1)) ;;
    *) break ;;
  esac
done
sub="\${args[\${i}]:-}"
rest=("\${args[@]:\$((i + 1))}")
# Every path git would touch must be inside the fixture.
for p in "\${cdir}" "\${GIT_DIR:-}" "\${GIT_WORK_TREE:-}" "\${GIT_COMMON_DIR:-}"; do
  if [[ -n "\${p}" && "\${p}" != "\${fx}"/* ]]; then
    printf 'OUTSIDE %s\n' "\$*" >>"\${log}"
    exit 97
  fi
done
read_only=0
case "\${sub}" in
  rev-parse | status | ls-files | merge-base | check-ref-format | hash-object) read_only=1 ;;
  symbolic-ref) [[ " \${rest[*]} " == *" --quiet "* && \${#rest[@]} -eq 2 ]] && read_only=1 ;;
  worktree) [[ "\${rest[0]:-}" == list ]] && read_only=1 ;;
  config) [[ " \${rest[*]} " == *" --get "* || " \${rest[*]} " == *" --get-regexp "* ]] && read_only=1 ;;
  *) ;;
esac
if [[ " \${rest[*]} " == *" -w "* ]]; then read_only=0; fi
if [[ "\${read_only}" -eq 1 ]]; then
  if [[ "\${sub}" == config && -n "\${STUB_CONFIG_RC:-}" ]]; then exit "\${STUB_CONFIG_RC}"; fi
  exec "${REAL_GIT}" "\$@"
fi
printf 'WRITE %s\n' "\${sub} \${rest[*]}" >>"\${log}"
if [[ "\${STUB_FAIL:-}" == "\${sub}" ]]; then exit 1; fi
exit 0
EOF
chmod +x "${stub}"

# --- op, openssl and curl stubs for the App token reader ---
cat >"${fixture}/bin/op" <<'EOF'
#!/usr/bin/env bash
[[ "${STUB_OP_FAIL:-}" == 1 ]] && exit 1
case "${2}" in
  */client_id) echo "Iv1.test" ;;
  *) echo "FAKE KEY" ;;
esac
EOF
cat >"${fixture}/bin/openssl" <<'EOF'
#!/usr/bin/env bash
case "${1}" in
  base64) /usr/bin/base64 <"${4}" | tr -d '\n' ;;
  dgst) printf 'sig' ;;
  *) exit 1 ;;
esac
EOF
cat >"${fixture}/bin/curl" <<EOF
#!/usr/bin/env bash
printf 'CURL %s\n' "\$*" >>"${curl_log}"
url="\${*: -1}"
case "\${url}" in
  */app/installations\?*) printf '[{"id":7,"account":{"login":"%s"}}]' "\${STUB_INSTALL_OWNER:-smartwatermelon}" ;;
  */access_tokens) printf '{"token":"ghs_stubtoken"}' ;;
  */pulls\?*)
    [[ "\${STUB_PULLS_FAIL:-}" == 1 ]] && exit 22
    if [[ -n "\${STUB_PULLS_TOUCH:-}" ]]; then printf 'late\n' >"\${STUB_PULLS_TOUCH}"; fi
    cat "${pulls}"
    ;;
  */compare/*)
    [[ "\${STUB_COMPARE_FAIL:-}" == 1 ]] && exit 22
    cat "${compare}"
    ;;
  */repos/*/*/*) exit 22 ;;
  */repos/*/*)
    [[ "\${STUB_REPO_FAIL:-}" == 1 ]] && exit 22
    cat "${repojson}"
    ;;
  *) exit 22 ;;
esac
EOF
chmod +x "${fixture}/bin/op" "${fixture}/bin/openssl" "${fixture}/bin/curl"

# --- stub self-test: writes are logged, never run ---
fgit() { "${REAL_GIT}" -c core.hooksPath=/dev/null -c user.name=t -c user.email=t@example.invalid "$@"; }
selftest="${fixture}/selftest"
mkdir -p "${selftest}"
fgit -C "${selftest}" init -q --template= -b main
fgit -C "${selftest}" commit -q --allow-empty -m init
fgit -C "${selftest}" worktree add -q --no-track -b claude/st "${selftest}/wt" HEAD
: >"${git_log}"
"${stub}" -C "${selftest}" worktree remove --force "${selftest}/wt"
"${stub}" -C "${selftest}" update-ref -d refs/heads/claude/st
"${stub}" -C "${selftest}" pull --ff-only || true
outside_rc=0
"${stub}" -C / status >/dev/null 2>&1 || outside_rc=$?
if [[ -d "${selftest}/wt" ]] && fgit -C "${selftest}" show-ref --verify --quiet refs/heads/claude/st &&
  [[ "$(grep -c '^WRITE ' "${git_log}")" -eq 3 && "${outside_rc}" -eq 97 ]]; then
  ok "stub self-test: remove, update-ref -d and pull are logged, not run; a path outside the fixture is refused"
else
  bad "stub self-test failed: stopping before the script runs"
  exit 1
fi

# make_repo <dir> <origin-url>: a repo with origin/HEAD -> origin/main.
make_repo() {
  mkdir -p "${1}"
  fgit -C "${1}" init -q --template= -b main
  fgit -C "${1}" commit -q --allow-empty -m init
  fgit -C "${1}" remote add origin "${2}"
  fgit -C "${1}" update-ref refs/remotes/origin/main HEAD
  fgit -C "${1}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
}

# make_wt <repo> <name> [branch]: a real linked worktree, made by fixture git.
make_wt() {
  fgit -C "${1}" worktree add -q --no-track -b "${3:-claude/${2}-abcdef12}" "${1}/.claude/worktrees/${2}" refs/remotes/origin/main
}

# run <args...>: sets rc, out, err. Clears the logs first.
run() {
  : >"${git_log}"
  : >"${curl_log}"
  rc=0
  out="$(HOME="${fakehome}" GIT_BIN="${stub}" PRE_MERGE_OP_BIN="${fixture}/bin/op" \
    PRE_MERGE_OPENSSL_BIN="${fixture}/bin/openssl" PRE_MERGE_CURL_BIN="${fixture}/bin/curl" \
    PRE_MERGE_GITHUB_API="https://api.invalid" "${SCRIPT}" "$@" 2>"${fixture}/err")" || rc=$?
  err="$(cat "${fixture}/err")"
}

writes() { grep -c '^WRITE ' "${git_log}" || true; }

# refuse <desc> <arg1> <arg2|-> <text>...: non-zero, no stdout, no git write,
# a BLOCKED/Rule/Fix stderr holding every <text> verbatim.
refuse() {
  local desc="${1}" a1="${2}" a2="${3}" want
  shift 3
  if [[ "${a2}" == "-" ]]; then run "${a1}"; else run "${a1}" "${a2}"; fi
  if [[ "${rc}" -eq 0 ]]; then
    bad "${desc} (exit 0, want non-zero)"
    return
  elif [[ -n "${out}" ]]; then
    bad "${desc} (stdout not empty: ${out})"
    return
  elif [[ "$(writes)" -ne 0 ]] || grep -q '^OUTSIDE' "${git_log}"; then
    bad "${desc} (a git write or an outside path was attempted)"
    return
  elif [[ "$(head -1 <<<"${err}")" != "🛑 BLOCKED: worktree-reap refused: "* ]] ||
    ! grep -q '^  Rule: ' <<<"${err}" || ! grep -q '^  Fix: ' <<<"${err}"; then
    bad "${desc} (stderr is not BLOCKED / Rule / Fix: ${err})"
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

# expect_reap <desc> <repo> <name> <branch> <how>: exactly the two writes, in order.
expect_reap() {
  local desc="${1}" repo="${2}" name="${3}" branch="${4}" how="${5}" tip want got
  tip="$(fgit -C "${repo}" rev-parse "refs/heads/${branch}")"
  run "${repo}" "${name}"
  want="$(printf 'WRITE %s\n' \
    "worktree remove --force ${repo}/.claude/worktrees/${name}" \
    "update-ref -d refs/heads/${branch} ${tip}")"
  got="$(cat "${git_log}")"
  if [[ "${rc}" -ne 0 ]]; then
    bad "${desc} (exit ${rc}: ${err})"
  elif [[ "${got}" != "${want}" ]]; then
    bad "${desc} (git writes differ)"
    printf '        want: %s\n        got:  %s\n' "${want}" "${got}"
  elif [[ "${out}" != *"Removed ${repo}/.claude/worktrees/${name} and branch ${branch}"*"${how}"* ]]; then
    bad "${desc} (stdout: ${out})"
  elif grep -q 'ghs_stubtoken' "${curl_log}"; then
    bad "${desc} (the token was in curl's argv)"
  else
    ok "${desc}"
  fi
}

echo "=== worktree-reap tests ==="

r1="${dev}/r1"
make_repo "${r1}" "git@github.com:smartwatermelon/r1.git"

# --- happy paths ---
# merged_pr <repo> <name> <branch> <n> [owner/repo]: commit in the
# worktree; one merged PR with the new tip as head.
merged_pr() {
  local t
  fgit -C "${1}/.claude/worktrees/${2}" commit -q --allow-empty -m work
  t="$(fgit -C "${1}" rev-parse "refs/heads/${3}")"
  jq -n --arg t "${t}" --arg b "${3}" --argjson n "${4}" --arg r "${5:-smartwatermelon/${1##*/}}" \
    '[{number: $n, merged_at: "2026-12-16T00:00:00Z",
      head: {ref: $b, sha: $t, repo: {full_name: $r}}, base: {repo: {full_name: $r}}}]' >"${pulls}"
}

make_wt "${r1}" merged
merged_pr "${r1}" merged claude/merged-abcdef12 5
expect_reap "merged PR whose head is the local tip: removed" \
  "${r1}" merged claude/merged-abcdef12 "PR #5 merged"
if grep -qF 'https://api.invalid/repos/smartwatermelon/r1/pulls?state=closed&per_page=100&head=smartwatermelon:claude%2Fmerged-abcdef12' \
  "${curl_log}"; then
  ok "PR lookup asks for this repo's closed PRs with head owner:branch"
else
  bad "PR lookup URL: $(cat "${curl_log}")"
fi
if [[ "$(grep -c '^CURL ' "${curl_log}")" -eq 3 ]] && ! grep -qE '/compare/|/repos/smartwatermelon/r1$' "${curl_log}"; then
  ok "a merged PR is enough: no repo or compare lookup"
else
  bad "merged-PR path made extra calls: $(cat "${curl_log}")"
fi
make_wt "${r1}" slashy claude/fix/slashy
merged_pr "${r1}" slashy claude/fix/slashy 11
expect_reap "a branch with slashes is looked up URL-encoded" "${r1}" slashy claude/fix/slashy "PR #11 merged"
if grep -qF 'head=smartwatermelon:claude%2Ffix%2Fslashy' "${curl_log}"; then
  ok "slashes in the branch are sent as %2F"
else
  bad "slash encoding: $(cat "${curl_log}")"
fi

rb="${dev}/rb"
make_repo "${rb}" "git@github.com:beacon-biosignals/infra.git"
make_wt "${rb}" bwt arich/bwt
merged_pr "${rb}" bwt arich/bwt 3 beacon-biosignals/infra
STUB_INSTALL_OWNER=beacon-biosignals expect_reap "beacon-biosignals repo with an arich/ branch: removed" \
  "${rb}" bwt arich/bwt "PR #3 merged"

# The script is run through a symlink, as from ~/.claude/scripts.
ln -s "${SCRIPT}" "${fixture}/bin/worktree-reap.sh"
make_wt "${r1}" vialink claude/vialink
merged_pr "${r1}" vialink claude/vialink 12
saved="${SCRIPT}"
SCRIPT="${fixture}/bin/worktree-reap.sh"
expect_reap "run through a symlink: the libs are found by the real path" \
  "${r1}" vialink claude/vialink "PR #12 merged"
SCRIPT="${saved}"

# --- proof 2: no merged PR, but the tip is already on GitHub's default branch ---

# compare_says <status> <ahead_by> <total_commits> <merge base sha>: the compare answer.
compare_says() {
  jq -n --arg s "${1}" --argjson a "${2}" --argjson t "${3}" --arg m "${4}" \
    '{status: $s, ahead_by: $a, behind_by: 0, total_commits: $t, merge_base_commit: {sha: $m}, commits: [], files: []}' >"${compare}"
}
printf '{"full_name":"smartwatermelon/r1","default_branch":"main"}\n' >"${repojson}"

# An unused worktree (as Agent isolation leaves it): the tip is origin/main.
make_wt "${r1}" fresh
ftip="$(fgit -C "${r1}" rev-parse refs/heads/claude/fresh-abcdef12)"
printf '[]\n' >"${pulls}"
compare_says identical 0 0 "${ftip}"
expect_reap "an unused worktree whose tip is on the default branch: removed" \
  "${r1}" fresh claude/fresh-abcdef12 "tip ${ftip:0:12} is already on smartwatermelon/r1 main"
if grep -qF "https://api.invalid/repos/smartwatermelon/r1/compare/main...${ftip}?per_page=1" "${curl_log}" &&
  grep -qE ' https://api\.invalid/repos/smartwatermelon/r1$' "${curl_log}"; then
  ok "proof 2 reads the default branch from GitHub, then compares it with the full tip sha"
else
  bad "proof 2 URLs: $(cat "${curl_log}")"
fi

# The default branch moved on after the worktree was made: behind is still contained.
make_wt "${r1}" behind
btip="$(fgit -C "${r1}" rev-parse refs/heads/claude/behind-abcdef12)"
compare_says behind 0 0 "${btip}"
expect_reap "a tip behind the default branch: removed" "${r1}" behind claude/behind-abcdef12 "is already on smartwatermelon/r1 main"

# A worktree with a commit that never merged: each wrong compare answer is refused.
make_wt "${r1}" ahead
fgit -C "${r1}/.claude/worktrees/ahead" commit -q --allow-empty -m work
atip="$(fgit -C "${r1}" rev-parse refs/heads/claude/ahead-abcdef12)"
mtip="$(fgit -C "${r1}" rev-parse refs/remotes/origin/main)"
compare_says ahead 1 1 "${mtip}"
refuse "a tip ahead of the default branch" "${r1}" ahead "no merged PR has head ${atip:0:12}" "closed PRs: none" \
  "tip ${atip:0:12} is not on smartwatermelon/r1 main (compare: ahead, 1 ahead)" "or GitHub shows that tip already on"
compare_says diverged 1 1 "${mtip}"
refuse "a tip diverged from the default branch" "${r1}" ahead "(compare: diverged, 1 ahead)"
compare_says behind 1 0 "${atip}"
refuse "behind, but ahead_by is not 0" "${r1}" ahead "(compare: behind, 1 ahead)"
compare_says identical 0 1 "${atip}"
refuse "identical, but total_commits is not 0" "${r1}" ahead "(compare: identical, 0 ahead)"
compare_says identical 0 0 "${mtip}"
refuse "identical, but the merge base is another commit" "${r1}" ahead "(compare: identical, 0 ahead)"
compare_says identical "0" 0 "short"
refuse "a merge base that is not a sha" "${r1}" ahead "the compare of ${atip:0:12} with main returned data"
printf '{"status":"identical","ahead_by":"0","total_commits":0,"merge_base_commit":{"sha":"%s"}}\n' "${atip}" >"${compare}"
refuse "ahead_by as a string" "${r1}" ahead "returned data this script cannot read"
printf 'not json\n' >"${compare}"
refuse "unparseable compare data" "${r1}" ahead "the compare of ${atip:0:12} with main returned data this script cannot read"
printf '[]\n' >"${compare}"
refuse "a compare answer that is not an object" "${r1}" ahead "returned data this script cannot read"
STUB_COMPARE_FAIL=1 refuse "a tip GitHub does not know (404)" "${r1}" ahead "GitHub cannot compare ${atip:0:12} with main"

# The default branch must come from GitHub and match origin/HEAD.
compare_says identical 0 0 "${atip}"
printf '{"default_branch":"trunk"}\n' >"${repojson}"
refuse "GitHub's default branch differs from origin/HEAD" "${r1}" ahead \
  "GitHub's default branch 'trunk' is not origin/HEAD's 'main'" "remote set-head origin -a"
printf '{"message":"Moved Permanently","url":"https://api.invalid/repositories/1"}\n' >"${repojson}"
refuse "a repo answer with no default_branch (renamed repo)" "${r1}" ahead "default branch for smartwatermelon/r1 is unreadable"
printf '{"default_branch":"feat/x"}\n' >"${repojson}"
refuse "a default branch with a slash" "${r1}" ahead "is unreadable or not a plain name ('feat/x')"
printf 'not json\n' >"${repojson}"
refuse "unparseable repo data" "${r1}" ahead "is unreadable or not a plain name"
STUB_REPO_FAIL=1 refuse "the repo lookup fails" "${r1}" ahead "the lookup of smartwatermelon/r1's default branch failed"
printf '{"full_name":"smartwatermelon/r1","default_branch":"main"}\n' >"${repojson}"
if ! grep -qE '/compare/' "${curl_log}"; then ok "no compare runs when the repo lookup fails"; else bad "compare ran after a failed repo lookup"; fi
# From here on, proof 2 says "ahead" unless a case sets it.
compare_says ahead 1 1 "${mtip}"

# --- refusals: arguments ---
refuse "no arguments" "" - "1 arguments" "exactly two"
run
if [[ "${rc}" -ne 0 && "${err}" == *"0 arguments"* && "$(writes)" -eq 0 ]]; then ok "zero arguments refused"; else bad "zero arguments"; fi
run "${r1}" a b
if [[ "${rc}" -ne 0 && "${err}" == *"3 arguments"* && "$(writes)" -eq 0 ]]; then ok "three arguments refused"; else bad "three arguments"; fi
for n in Upper "../x" ".." "a/b" "a..b" "x.lock" "end." "" "-rf" "$(printf 'a\nb')"; do
  refuse "name '${n//$'\n'/\\n}' is refused" "${r1}" "${n}" "worktree name '${n//$'\n'/?}' is not allowed" '1-64 of a-z 0-9'
done
refuse "relative repo path" "Developer/r1" fresh "repo path 'Developer/r1' is not absolute"
refuse "repo / is refused" "/" fresh "repo / (real path /) is not directly under ${dev}"
refuse "the Developer folder itself is refused" "${dev}" fresh "is not directly under ${dev}"
refuse "missing repo" "${dev}/nope" fresh "repo ${dev}/nope is not a directory"
refuse "worktree folder passed as the repo" "${r1}/.claude/worktrees/merged2" x "is not a directory"
make_wt "${r1}" asrepo
refuse "a linked worktree passed as the repo" "${r1}/.claude/worktrees/asrepo" asrepo "is not directly under ${dev}"
make_repo "${fixture}/elsewhere/r3" "git@github.com:smartwatermelon/r3.git"
refuse "repo outside ~/Developer" "${fixture}/elsewhere/r3" x "is not directly under ${dev}"
ln -s "${fixture}/elsewhere/r3" "${dev}/linkrepo"
refuse "symlinked repo is judged by its real path" "${dev}/linkrepo" x "real path ${fixture}/elsewhere/r3"

# The one clone outside ~/Developer: smartwatermelon/dotfiles at ~/.dotfiles.
dot="${fakehome}/.dotfiles"
make_repo "${dot}" "https://github.com/smartwatermelon/dotfiles.git"
make_wt "${dot}" dotwt
merged_pr "${dot}" dotwt claude/dotwt-abcdef12 9 smartwatermelon/dotfiles
expect_reap "dotfiles at ~/.dotfiles: removed" "${dot}" dotwt claude/dotwt-abcdef12 "PR #9 merged"
ln -s "${dot}" "${dev}/dotfiles"
run "${dev}/dotfiles" dotwt
if [[ "${rc}" -eq 0 ]] && grep -qxF "WRITE worktree remove --force ${dot}/.claude/worktrees/dotwt" "${git_log}"; then
  ok "dotfiles through the ~/Developer/dotfiles link: removed at its real path"
else
  bad "dotfiles through the ~/Developer/dotfiles link (exit ${rc}: ${err})"
fi
refuse "a worktree of ~/.dotfiles passed as the repo" "${dot}/.claude/worktrees/dotwt" dotwt "is not directly under ${dev}"
fgit -C "${dot}" config remote.origin.url "git@github.com:smartwatermelon/other.git"
refuse "another allowed-owner repo at ~/.dotfiles is refused" "${dot}" dotwt \
  "repo ${dot} has origin smartwatermelon/other" "only smartwatermelon/dotfiles at ~/.dotfiles is allowed"
fgit -C "${dot}" config remote.origin.url "https://github.com/smartwatermelon/dotfiles.git"
mkdir -p "${dev}/symgit"
ln -s "${r1}/.git" "${dev}/symgit/.git"
refuse ".git symlink" "${dev}/symgit" x "${dev}/symgit/.git is not a real directory"
mkdir -p "${dev}/filegit"
printf 'gitdir: %s/.git\n' "${r1}" >"${dev}/filegit/.git"
refuse ".git file" "${dev}/filegit" x "${dev}/filegit/.git is not a real directory"

# --- refusals: the repo's own config ---
rc1="${dev}/rc1"
make_repo "${rc1}" "git@github.com:smartwatermelon/rc1.git"
make_wt "${rc1}" w
fgit -C "${rc1}" config filter.evil.clean "touch ${fixture}/pwned"
refuse "a filter in the repo config" "${rc1}" w "has config 'filter.evil.clean" "no filter.* or include"
fgit -C "${rc1}" config --unset filter.evil.clean
fgit -C "${rc1}" config include.path "${fixture}/inc"
refuse "an include in the repo config" "${rc1}" w "has config 'include.path" "no filter.* or include"
fgit -C "${rc1}" config --unset include.path
fgit -C "${rc1}" config extensions.worktreeConfig true
fgit -C "${rc1}/.claude/worktrees/w" config --worktree filter.evil.clean "touch ${fixture}/pwned"
refuse "a filter in the worktree's config.worktree" "${rc1}" w "worktree ${rc1}/.claude/worktrees/w has config 'filter.evil.clean"
fgit -C "${rc1}" config --unset extensions.worktreeConfig
STUB_CONFIG_RC=128 refuse "a config read failure" "${rc1}" w "cannot read the git config of ${rc1}"
if [[ ! -e "${fixture}/pwned" ]]; then ok "no filter ran"; else bad "a filter ran"; fi

# --- the one allowed filter: claude-config's iterm-home trio, exact names and values ---
rc2="${dev}/rc2"
make_repo "${rc2}" "git@github.com:smartwatermelon/rc2.git"
make_wt "${rc2}" w claude/rc2-w
# set_trio [clean] [smudge]: the three keys, with the real values unless overridden.
set_trio() {
  fgit -C "${rc2}" config filter.iterm-home.clean "${1:-${rc2}/scripts/normalize-iterm-home.sh}"
  fgit -C "${rc2}" config filter.iterm-home.smudge "${2:-cat}"
  fgit -C "${rc2}" config filter.iterm-home.required true
}
set_trio "${fixture}/evil.sh"
refuse "iterm-home trio with a wrong clean value" "${rc2}" w \
  "has config 'filter.iterm-home.clean' = '${fixture}/evil.sh'" "except claude-config's iterm-home trio"
set_trio "${dev}/r1/scripts/normalize-iterm-home.sh"
refuse "iterm-home clean pointing at another repo's script" "${rc2}" w "has config 'filter.iterm-home.clean'"
set_trio "" "sh -c evil"
refuse "iterm-home trio with a wrong smudge value" "${rc2}" w "has config 'filter.iterm-home.smudge' = 'sh -c evil'"
set_trio
fgit -C "${rc2}" config filter.iterm-home.process "evil"
refuse "an extra iterm-home key beside the trio" "${rc2}" w "has config 'filter.iterm-home.process' = 'evil'"
fgit -C "${rc2}" config --unset filter.iterm-home.process
fgit -C "${rc2}" config filter.other.clean "evil"
refuse "another filter beside the trio" "${rc2}" w "has config 'filter.other.clean' = 'evil'"
fgit -C "${rc2}" config --unset filter.other.clean
fgit -C "${rc2}" config include.path "${fixture}/inc"
refuse "an include beside the trio" "${rc2}" w "has config 'include.path'"
fgit -C "${rc2}" config --unset include.path
fgit -C "${rc2}" config --unset filter.iterm-home.clean
refuse "part of the trio only" "${rc2}" w "has only part of the iterm-home filter (2 of 3 keys)"
set_trio
merged_pr "${rc2}" w claude/rc2-w 21
expect_reap "the exact iterm-home trio is allowed" "${rc2}" w claude/rc2-w "PR #21 merged"

# --- refusals: owner ---
for url in "git@github.com:someoneelse/r1.git" "git@evil.com:smartwatermelon/r1.git" \
  "https://github.com.evil/smartwatermelon/r1" "git@github.com:smartwatermelon/..git" \
  "/srv/git/smartwatermelon/r1.git"; do
  fgit -C "${r1}" config remote.origin.url "${url}"
  refuse "origin '${url}' is refused" "${r1}" merged "origin ${url} of ${r1}" 'smartwatermelon, nightowlstudiollc'
done
fgit -C "${r1}" config remote.origin.url "git@github.com:smartwatermelon/r1.git"
make_wt "${r1}" wrongpfx
fgit -C "${r1}" config remote.origin.url "git@github.com:beacon-biosignals/r1.git"
refuse "claude/ branch in a beacon-biosignals repo" "${r1}" wrongpfx "is on refs/heads/claude/wrongpfx-abcdef12" "arich/<...>"
fgit -C "${r1}" config remote.origin.url "git@github.com:smartwatermelon/r1.git"

# --- refusals: target and registration ---
refuse "no such worktree" "${r1}" nothere "${r1}/.claude/worktrees/nothere is missing"
mkdir -p "${r1}/.claude/worktrees/plain"
refuse "a plain folder that is not a worktree" "${r1}" plain "is not a registered worktree of ${r1}"
ln -s "${fixture}/elsewhere" "${r1}/.claude/worktrees/lnk"
refuse "a symlink at the worktree path" "${r1}" lnk "${r1}/.claude/worktrees/lnk is missing, a symlink"
r6="${dev}/r6"
make_repo "${r6}" "git@github.com:smartwatermelon/r6.git"
ln -s "${fixture}/elsewhere" "${r6}/.claude"
refuse ".claude symlink" "${r6}" x "${r6}/.claude is missing, a symlink"

make_wt "${r1}" locked
fgit -C "${r1}" worktree lock --reason "keep me" "${r1}/.claude/worktrees/locked"
refuse "a locked worktree" "${r1}" locked "is locked" "kept on purpose"
make_wt "${r1}" detached
fgit -C "${r1}/.claude/worktrees/detached" checkout -q --detach
refuse "a detached worktree" "${r1}" detached "is detached"
make_wt "${r1}" otherbr feature/otherbr
refuse "a branch outside claude/" "${r1}" otherbr "is on refs/heads/feature/otherbr"

make_wt "${r1}" gitdirbad
printf '%s\n' "${fixture}/elsewhere/.git" >"${r1}/.git/worktrees/gitdirbad/gitdir"
refuse "admin gitdir pointing elsewhere unregisters it" "${r1}" gitdirbad "is not a registered worktree of ${r1}"
make_wt "${r1}" commonbad
printf '%s\n' "${fixture}/elsewhere/r3/.git" >"${r1}/.git/worktrees/commonbad/commondir"
refuse "admin commondir redirected" "${r1}" commonbad "commondir is not ../.."
make_wt "${r1}" dotgitbad
printf 'gitdir: %s/elsewhere/r3/.git\n' "${fixture}" >"${r1}/.claude/worktrees/dotgitbad/.git"
refuse "the worktree's .git file redirected" "${r1}" dotgitbad "does not point at ${r1}/.git/worktrees/dotgitbad"

# Branch is origin's default branch.
make_wt "${r1}" isdefault claude/isdefault
fgit -C "${r1}" update-ref refs/remotes/origin/claude/isdefault refs/heads/claude/isdefault
fgit -C "${r1}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/claude/isdefault
refuse "the default branch" "${r1}" isdefault "branch claude/isdefault is origin's default branch"
fgit -C "${r1}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

# origin/HEAD must be set, so the default branch is known.
r9="${dev}/r9"
make_repo "${r9}" "git@github.com:smartwatermelon/r9.git"
make_wt "${r9}" w
fgit -C "${r9}" symbolic-ref --delete refs/remotes/origin/HEAD
refuse "origin/HEAD not set" "${r9}" w "refs/remotes/origin/HEAD is not set in ${r9}" "git -C ${r9} remote set-head origin -a"
fgit -C "${r9}" symbolic-ref refs/remotes/origin/HEAD refs/heads/main
refuse "origin/HEAD pointing outside refs/remotes/origin" "${r9}" w \
  "origin/HEAD in ${r9} points at refs/heads/main" "git -C ${r9} remote set-head origin -a"

# --- refusals: not clean ---
make_wt "${r1}" dirty
printf 'x\n' >"${r1}/.claude/worktrees/dirty/new.txt"
refuse "an untracked file" "${r1}" dirty "is not clean" "?? new.txt" "commit and push the work"
make_wt "${r1}" deep
mkdir -p "${r1}/.claude/worktrees/deep/a/b"
printf 'x\n' >"${r1}/.claude/worktrees/deep/a/b/c.txt"
refuse "an untracked file in a new folder" "${r1}" deep "?? a/b/c.txt"
make_wt "${r1}" staged
fgit -C "${r1}/.claude/worktrees/staged" commit -q --allow-empty -m base
printf 'x\n' >"${r1}/.claude/worktrees/staged/f.txt"
fgit -C "${r1}/.claude/worktrees/staged" add f.txt
refuse "a staged file" "${r1}" staged "A  f.txt"
make_wt "${r1}" modified
printf 'a\n' >"${r1}/.claude/worktrees/modified/f.txt"
fgit -C "${r1}/.claude/worktrees/modified" add f.txt
fgit -C "${r1}/.claude/worktrees/modified" commit -q -m f
printf 'b\n' >"${r1}/.claude/worktrees/modified/f.txt"
refuse "a modified tracked file" "${r1}" modified " M f.txt"
fgit -C "${r1}" config status.showUntrackedFiles no
refuse "status.showUntrackedFiles=no does not hide untracked files" "${r1}" dirty "?? new.txt"
fgit -C "${r1}" config --unset status.showUntrackedFiles

# A .gitattributes filter in the worktree selects nothing: attributes come from the empty tree.
make_wt "${r1}" attrs
printf '* filter=lfs\n' >"${r1}/.claude/worktrees/attrs/.gitattributes"
refuse "an untracked .gitattributes is still an untracked file" "${r1}" attrs "?? .gitattributes"

# Submodule: populated is refused.
make_wt "${r1}" withsub
sub_sha="$(fgit -C "${r1}" rev-parse HEAD)"
fgit -C "${r1}/.claude/worktrees/withsub" update-index --add --cacheinfo "160000,${sub_sha},mod"
fgit -C "${r1}/.claude/worktrees/withsub" commit -q -m sub
mkdir -p "${r1}/.claude/worktrees/withsub/mod"
printf 'x\n' >"${r1}/.claude/worktrees/withsub/mod/inner.txt"
refuse "a populated submodule folder" "${r1}" withsub "submodule mod in ${r1}/.claude/worktrees/withsub is populated"

# --- refusals: nothing proven merged ---
make_wt "${r1}" unmerged
fgit -C "${r1}/.claude/worktrees/unmerged" commit -q --allow-empty -m work
utip="$(fgit -C "${r1}" rev-parse refs/heads/claude/unmerged-abcdef12)"
printf '[]\n' >"${pulls}"
refuse "no PR at all" "${r1}" unmerged "no merged PR has head ${utip:0:12}" "closed PRs: none" "wait until it merges"
jq -n '[{number: 6, merged_at: "2026-12-16T00:00:00Z",
  head: {ref: "claude/unmerged-abcdef12", sha: "1111111111111111111111111111111111111111", repo: {full_name: "smartwatermelon/r1"}},
  base: {repo: {full_name: "smartwatermelon/r1"}}}]' >"${pulls}"
refuse "merged PR at an older head (local commits after the merge)" "${r1}" unmerged \
  "#6 merged at 111111111111" "push them in a new PR"
jq -n --arg t "${utip}" '[{number: 7, merged_at: null,
  head: {ref: "claude/unmerged-abcdef12", sha: $t, repo: {full_name: "smartwatermelon/r1"}},
  base: {repo: {full_name: "smartwatermelon/r1"}}}]' >"${pulls}"
refuse "closed, unmerged PR at the tip" "${r1}" unmerged "#7 unmerged at ${utip:0:12}"
jq -n --arg t "${utip}" '[{number: 8, merged_at: "2026-12-16T00:00:00Z",
  head: {ref: "claude/unmerged-abcdef12", sha: $t, repo: {full_name: "someone/r1"}},
  base: {repo: {full_name: "smartwatermelon/r1"}}}]' >"${pulls}"
refuse "merged PR from a fork with the same branch name" "${r1}" unmerged "closed PRs: none"
jq -n --arg t "${utip}" '[{number: 9, merged_at: "2026-12-16T00:00:00Z",
  head: {ref: "claude/other", sha: $t, repo: {full_name: "smartwatermelon/r1"}},
  base: {repo: {full_name: "smartwatermelon/r1"}}}]' >"${pulls}"
refuse "merged PR at the tip but for another branch" "${r1}" unmerged "closed PRs: none"
printf '{"message":"Not Found"}\n' >"${pulls}"
refuse "an error object instead of a PR list" "${r1}" unmerged "returned data this script cannot read"
printf 'not json\n' >"${pulls}"
refuse "unparseable PR data" "${r1}" unmerged "returned data this script cannot read"
STUB_PULLS_FAIL=1 refuse "the PR lookup fails" "${r1}" unmerged "the PR lookup for claude/unmerged-abcdef12"
STUB_OP_FAIL=1 refuse "no App token (1Password unavailable)" "${r1}" unmerged \
  "no read-only App token (cannot read the App client ID from 1Password"
STUB_INSTALL_OWNER=other refuse "App not installed on the owner" "${r1}" unmerged \
  "no read-only App token (the App is not installed on smartwatermelon)" "is installed on smartwatermelon"

# A file written while the PR lookup runs is caught by the second check.
make_wt "${r1}" late
fgit -C "${r1}/.claude/worktrees/late" commit -q --allow-empty -m work
ltip="$(fgit -C "${r1}" rev-parse refs/heads/claude/late-abcdef12)"
jq -n --arg t "${ltip}" '[{number: 10, merged_at: "2026-12-16T00:00:00Z",
  head: {ref: "claude/late-abcdef12", sha: $t, repo: {full_name: "smartwatermelon/r1"}},
  base: {repo: {full_name: "smartwatermelon/r1"}}}]' >"${pulls}"
STUB_PULLS_TOUCH="${r1}/.claude/worktrees/late/late.txt" refuse "a file written during the PR lookup" \
  "${r1}" late "is not clean" "?? late.txt"

# --- the writes fail ---
make_wt "${r1}" rmfails claude/rmfails
merged_pr "${r1}" rmfails claude/rmfails 13
STUB_FAIL=worktree run "${r1}" rmfails
if [[ "${rc}" -ne 0 && "${err}" == *"git worktree remove failed"* ]] && ! grep -q 'update-ref' "${git_log}"; then
  ok "a failed worktree remove stops before the branch delete"
else
  bad "failed worktree remove (exit ${rc}): $(cat "${git_log}")"
fi
make_wt "${r1}" refmoved claude/refmoved
merged_pr "${r1}" refmoved claude/refmoved 14
STUB_FAIL=update-ref run "${r1}" refmoved
if [[ "${rc}" -ne 0 && "${err}" == *"branch claude/refmoved was kept"* && -z "${out}" ]]; then
  ok "a failed branch delete says the worktree went and the branch stayed"
else
  bad "failed update-ref (exit ${rc}): ${err}"
fi

# --- no test touched anything outside the fixture, and no write ran ---
if [[ -d "${r1}/.claude/worktrees/merged" ]] && fgit -C "${r1}" show-ref --verify --quiet refs/heads/claude/merged-abcdef12; then
  ok "after every case, the reaped fixtures are still on disk: no write reached real git"
else
  bad "a fixture worktree or branch is gone: a write reached real git"
fi

echo ""
echo "Results: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
