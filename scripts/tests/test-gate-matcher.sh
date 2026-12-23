#!/usr/bin/env bash
# Regression suite for the two Bash-path gate hooks:
#   hook-block-personify.sh    -- gates commit/PR text on an approved artifact
#   hook-block-gate-dir-write.sh -- keeps the approval dirs agent-unwritable
#
# Cases are base64-encoded so this file's own source carries no literal
# VCS-command text. A literal `git commit` here trips hook-block-main-commit.sh
# whenever the tool cwd sits in a repo on main, which makes the suite
# unrunnable from exactly the state it is most often run in.
#
# Promoted from dev-env's git-excluded scratch (claude-config#545, second item):
# a matcher with no committed coverage is how the bypass it now tests got in.

set -uo pipefail
unset CDPATH

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PERSONIFY="${SCRIPTS}/hook-block-personify.sh"
DIRWRITE="${SCRIPTS}/hook-block-gate-dir-write.sh"

for h in "${PERSONIFY}" "${DIRWRITE}"; do
  [[ -x "${h}" ]] || {
    echo "missing or not executable: ${h}" >&2
    exit 1
  }
done

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# Drive the hooks against a fixture dir, not the real one: the suite must not
# depend on what happens to be approved on this machine, and must never write
# into the dir it is testing the protection of.
export GATE_REVIEW_DIR="${TMP}/gate"
# Fork lookups (gate-route _is_fork) go to a stub, never to GitHub.
GATE_GH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fixtures/gh-fork-stub.sh"
export GATE_GH
# Copy gate off: these suites do not test it (copy-paths-none.conf says why).
export COPY_PATHS_FILE="${GATE_GH%/*}/copy-paths-none.conf"
mkdir -p "${GATE_REVIEW_DIR}/pending" "${GATE_REVIEW_DIR}/approved"
# The hook now routes by destination and a missing rules file blocks. This suite
# tests the matcher, not the routing, so every destination is one review rule
# (routing has its own suite: test-hook-personify-route.sh).
export GATE_RULES_FILE="${TMP}/gate-rules.conf"
printf '* review\n' >"${GATE_RULES_FILE}"
# _stub_personify: a length_check.py that passes everything.
# shellcheck source=/dev/null
source "${GATE_GH%/*}/stub-personify.sh"
export CLAUDE_CONFIG_DIR="${TMP}/claude"
_stub_personify "${CLAUDE_CONFIG_DIR}" "${TMP}/personify"

APPROVED_TEXT="${TMP}/approved-body.txt"
UNAPPROVED_TEXT="${TMP}/unapproved-body.txt"
printf 'fix(gate): a body that was approved\n' >"${APPROVED_TEXT}"
printf 'fix(gate): a body nobody reviewed\n' >"${UNAPPROVED_TEXT}"
# Seed the approval directly. `gate-review open` needs a GUI and a human, so
# the suite writes the approved bytes itself -- this is the fixture, not a
# bypass of the real gate.
cp "${APPROVED_TEXT}" "${GATE_REVIEW_DIR}/approved/commit-1"
# The per-repo layout (claude-config#606): approvals now land in
# approved/<repo>-<branch>/<name>. check matches by hash across every key, so
# the hook passes an approval from any repo's key, whatever its own cwd.
KEYED_TEXT="${TMP}/keyed-body.txt"
printf 'fix(gate): a body approved under a repo key\n' >"${KEYED_TEXT}"
mkdir -p "${GATE_REVIEW_DIR}/approved/alpha-main"
cp "${KEYED_TEXT}" "${GATE_REVIEW_DIR}/approved/alpha-main/commit-2"

pass=0
fail=0

_case() {
  local hook="$1" desc="$2" b64="$3" want="$4" cmd got
  cmd="$(printf '%s' "${b64}" | base64 -d)"
  printf '{"tool_input":{"command":%s}}' "$(printf '%s' "${cmd}" | jq -Rs .)" |
    "${hook}" >/dev/null 2>&1
  got=$?
  if [[ "${got}" == "${want}" ]]; then
    echo "  PASS (${got}) ${desc}"
    pass=$((pass + 1))
  else
    echo "  FAIL (got ${got} want ${want}) ${desc}"
    fail=$((fail + 1))
  fi
}

_b64() { printf '%s' "$1" | base64; }

# _bcase <hook> <desc> <plain command> <want>: _case with the encoding done
# here, so call sites need no command substitution.
_bcase() {
  local enc
  enc="$(_b64 "$3")" || return 1
  _case "$1" "$2" "${enc}" "$4"
}

echo "=== personify: unverifiable text must BLOCK (exit 2) ==="
_case "${PERSONIFY}" "inline -m message" \
  "$(_b64 'git commit -m "x"')" 2
_case "${PERSONIFY}" "INLINE ASSIGNMENT BYPASS (the 2026-09-18 hole)" \
  "$(_b64 'PERSONIFY_OK=1 git commit -m "x"')" 2
_case "${PERSONIFY}" "env-wrapped assignment" \
  "$(_b64 'env PERSONIFY_OK=1 git commit -m x')" 2
_case "${PERSONIFY}" "after &&" \
  "$(_b64 'cd /tmp && git commit -m "x"')" 2
_case "${PERSONIFY}" "absolute path binary" \
  "$(_b64 '/usr/bin/git commit -m x')" 2
_case "${PERSONIFY}" "no message flag at all (editor mode, no TTY)" \
  "$(_b64 'git commit')" 2
_case "${PERSONIFY}" "amend --no-edit reuses text but names no file" \
  "$(_b64 'git commit --amend --no-edit')" 2
_case "${PERSONIFY}" "gh pr create with inline --body" \
  "$(_b64 'gh pr create --body "x"')" 2
_case "${PERSONIFY}" "gh issue comment with inline --body" \
  "$(_b64 'gh issue comment 5 --body "x"')" 2

echo "=== personify: -F path forms ==="
_case "${PERSONIFY}" "relative -F path (git and hook resolve it differently)" \
  "$(_b64 'git commit -F ./msg.txt')" 2
_case "${PERSONIFY}" "tilde -F path (unresolvable from the command string)" \
  "$(_b64 'git commit -F ~/msg.txt')" 2
# The `${MSG}` here is test data, not an expansion this script wants: the point
# is that the hook cannot resolve a variable-spelled path. Built from a literal
# `$` so shellcheck sees no unexpanded expression (SC2016), which disable
# directives are not permitted to silence.
_dollar=$(printf '\044')
_case "${PERSONIFY}" "variable -F path (unresolvable from the command string)" \
  "$(_b64 "git commit -F ${_dollar}{MSG}/x.txt")" 2
_case "${PERSONIFY}" "absolute -F path, text NOT approved" \
  "$(_b64 "git commit -F ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "absolute -F path, text APPROVED" \
  "$(_b64 "git commit -F ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "--file= form, APPROVED" \
  "$(_b64 "git commit --file=${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "quoted absolute -F path, APPROVED" \
  "$(_b64 "git commit -F \"${APPROVED_TEXT}\"")" 0
_case "${PERSONIFY}" "commit from the approved dir itself, APPROVED" \
  "$(_b64 "git commit -F ${GATE_REVIEW_DIR}/approved/commit-1")" 0
_case "${PERSONIFY}" "commit from a keyed approved/<repo>-<branch>/ file, APPROVED" \
  "$(_b64 "git commit -F ${GATE_REVIEW_DIR}/approved/alpha-main/commit-2")" 0
_case "${PERSONIFY}" "text approved only under a repo key, from its own path" \
  "$(_b64 "git commit -F ${KEYED_TEXT}")" 0
_case "${PERSONIFY}" "gh pr create --body-file, APPROVED" \
  "$(_b64 "gh pr create --title t --body-file ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "gh pr create --body-file, NOT approved" \
  "$(_b64 "gh pr create --title t --body-file ${UNAPPROVED_TEXT}")" 2

echo "=== personify: ungated surfaces must ALLOW (exit 0) ==="
_case "${PERSONIFY}" "status" "$(_b64 'git status')" 0
_case "${PERSONIFY}" "log" "$(_b64 'git log --oneline -1')" 0
_case "${PERSONIFY}" "gh pr view" "$(_b64 'gh pr view 12')" 0
_case "${PERSONIFY}" "gh pr edit --add-label (no body flag)" \
  "$(_b64 'gh pr edit 12 --add-label ready')" 0
_case "${PERSONIFY}" "gh pr edit --title only (a title needs no approval)" \
  "$(_b64 'gh pr edit 12 --title "a new title"')" 0
_case "${PERSONIFY}" "gh pr edit --body-file, NOT approved" \
  "$(_b64 "gh pr edit 12 --body-file ${UNAPPROVED_TEXT}")" 2

echo "=== personify: multiple gated commands on one line ==="
# Every extracted path must verify, or the line blocks. Checking only the
# first would let an unapproved second command ride along on the first's
# approval.
_case "${PERSONIFY}" "approved then unapproved" \
  "$(_b64 "git commit -F ${APPROVED_TEXT} && gh pr create --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "approved then approved" \
  "$(_b64 "git commit -F ${APPROVED_TEXT} && gh pr create --body-file ${APPROVED_TEXT}")" 0
# Inside one quoted bash -c string both commands still verify: an approved
# first path must not vouch for an unapproved second one, in either order.
_case "${PERSONIFY}" "bash -c: approved then unapproved" \
  "$(_b64 "bash -c \"git commit -F ${APPROVED_TEXT}; git commit -F ${UNAPPROVED_TEXT}\"")" 2
_case "${PERSONIFY}" "bash -c: unapproved then approved" \
  "$(_b64 "bash -c \"git commit -F ${UNAPPROVED_TEXT}; git commit -F ${APPROVED_TEXT}\"")" 2

echo "=== personify: separators inside quoted arguments (claude-config#626) ==="
# A ; && || or | inside a quoted title is text, not a separator. Splitting on it
# left no segment holding both the verb and the body file, so nothing was
# checked and an unapproved body published.
_case "${PERSONIFY}" "quoted ; in a title, NOT approved" \
  "$(_b64 "gh pr create --title \"a; b\" --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "quoted && in a title, NOT approved" \
  "$(_b64 "gh pr create --title \"a && b\" --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "quoted || in a title, NOT approved" \
  "$(_b64 "gh pr create --title \"a || b\" --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "single-quoted | in a title, NOT approved" \
  "$(_b64 "gh pr create --title 'a | b' --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "quoted ; in a title spanning two lines, NOT approved" \
  "$(_b64 "gh pr create --title \"a;
b\" --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "gh api: quoted ; in another field, NOT approved body" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -f title=\"a; b\" -F body=@${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "commit: quoted ; in --author, NOT approved" \
  "$(_b64 "git commit --author \"x; y\" -F ${UNAPPROVED_TEXT}")" 2
# A backslash-escaped separator is text too, quoted or not.
_case "${PERSONIFY}" "escaped ; inside double quotes, NOT approved" \
  "$(_b64 "gh pr create --title \"a \\; b\" --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "escaped ; unquoted, NOT approved" \
  "$(_b64 "gh pr create --title a\\;b --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "escaped | unquoted, NOT approved" \
  "$(_b64 "gh pr create --title a\\|b --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "escaped ; inside \$'...', NOT approved" \
  "$(_b64 "gh pr create --title \$'a\\;b' --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "escaped ; unquoted, APPROVED" \
  "$(_b64 "gh pr create --title a\\;b --body-file ${APPROVED_TEXT}")" 0
# The fix must not turn a quoted separator into a false block.
_case "${PERSONIFY}" "quoted ; in a title, APPROVED" \
  "$(_b64 "gh pr create --title \"a; b\" --body-file ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "quoted ; in a title spanning two lines, APPROVED" \
  "$(_b64 "gh pr create --title \"a;
b\" --body-file ${APPROVED_TEXT}")" 0
# Known false block, kept: the quote-blind piece `git commit --author "x` names
# no message file and denies. The whole-segment check only adds checks, and
# dropping cut pieces would let `bash -c "...A; ...U"` through (above).
_case "${PERSONIFY}" "commit: quoted ; in --author, APPROVED (false block, fails closed)" \
  "$(_b64 "git commit --author \"x; y\" -F ${APPROVED_TEXT}")" 2
# An apostrophe in heredoc prose is not a quote; it must not swallow the
# command after the heredoc.
_case "${PERSONIFY}" "heredoc with an apostrophe, then NOT approved gh" \
  "$(_b64 "cat >/dev/null <<'EOF'
don't; stop
EOF
gh pr create --title t --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "heredoc with an apostrophe, then APPROVED gh" \
  "$(_b64 "cat >/dev/null <<'EOF'
don't; stop
EOF
gh pr create --title \"a; b\" --body-file ${APPROVED_TEXT}")" 0
# A cd earlier in the command moves the destination, and the whole-segment
# check cannot place itself in cd order: deny rather than guess.
_case "${PERSONIFY}" "cd, then a quoted ; in a title, APPROVED" \
  "$(_b64 "cd /tmp && gh pr create --title \"a; b\" --body-file ${APPROVED_TEXT}")" 2

echo "=== personify: env -C and xargs wrappers (claude-config#626) ==="
# Both run the verb somewhere the hook cannot read: env -C in another
# directory, xargs with arguments that arrive on stdin. Neither matched the
# wrapper list, so the verb was never seen. They deny, approved or not.
_case "${PERSONIFY}" "env -C <dir> commit, APPROVED" \
  "$(_b64 "env -C /tmp git commit -F ${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "env --chdir=<dir> commit, APPROVED" \
  "$(_b64 "env --chdir=/tmp git commit -F ${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "env -C<dir> attached, gh body, APPROVED" \
  "$(_b64 "env -C/tmp gh pr create --title t --body-file ${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "xargs commit, APPROVED" \
  "$(_b64 "echo /tmp | xargs -I{} git -C {} commit -F ${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "xargs gh with a body file, APPROVED" \
  "$(_b64 "echo 5 | xargs gh pr comment --body-file ${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "xargs gh api with a body field, APPROVED" \
  "$(_b64 "echo 5 | xargs gh api repos/o/r/issues/5/comments -F body=@${APPROVED_TEXT}")" 2
# A git or gh command earlier in the pipe must not hide the wrapper.
_case "${PERSONIFY}" "git output piped to xargs commit, APPROVED" \
  "$(_b64 "git rev-parse HEAD | xargs git commit -F ${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "gh output piped to xargs gh with a body, APPROVED" \
  "$(_b64 "gh pr list -q .x | xargs gh pr comment --body-file ${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "bash -c: git piped to xargs commit, APPROVED" \
  "$(_b64 "bash -c \"git rev-parse HEAD | xargs git commit -F ${APPROVED_TEXT}\"")" 2
# Unaffected: a body-less gh call under xargs, and env without -C.
_case "${PERSONIFY}" "xargs gh with no body" \
  "$(_b64 "echo 5 | xargs gh pr edit --add-label bug")" 0
_case "${PERSONIFY}" "env without -C, APPROVED" \
  "$(_b64 "env FOO=1 git commit -F ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "xargs on an unrelated command" \
  "$(_b64 "echo a | xargs echo")" 0

echo "=== personify: verb inside a command substitution (claude-config#815) ==="
# The NAME= strip ate a verb that opened its value's $( or backtick: nothing was gated.
_case "${PERSONIFY}" "815: assigned \$( ) with git -C, NOT approved" \
  "$(_b64 "P=${_dollar}(git -C /tmp commit -F ${UNAPPROVED_TEXT})")" 2
_case "${PERSONIFY}" "815: assigned \$( ), NOT approved" \
  "$(_b64 "P=${_dollar}(git commit -F ${UNAPPROVED_TEXT})")" 2
_case "${PERSONIFY}" "815: assigned backticks, NOT approved" \
  "$(_b64 "P=\`git commit -F ${UNAPPROVED_TEXT}\`")" 2
_case "${PERSONIFY}" "815: assigned \$( ) gh pr create, NOT approved" \
  "$(_b64 "P=${_dollar}(gh pr create --title t --body-file ${UNAPPROVED_TEXT})")" 2
_case "${PERSONIFY}" "815: assigned \$( ) after &&, NOT approved" \
  "$(_b64 "true && P=${_dollar}(git commit -F ${UNAPPROVED_TEXT})")" 2
_case "${PERSONIFY}" "815: \$( ) inside double quotes, NOT approved" \
  "$(_b64 "echo \"${_dollar}(git commit -F ${UNAPPROVED_TEXT})\"")" 2
_case "${PERSONIFY}" "815: assigned double-quoted \$( ), NOT approved" \
  "$(_b64 "P=\"${_dollar}(git commit -F ${UNAPPROVED_TEXT})\"")" 2
_case "${PERSONIFY}" "815: env NAME=\$( ), NOT approved" \
  "$(_b64 "env P=${_dollar}(git commit -F ${UNAPPROVED_TEXT}) true")" 2
_case "${PERSONIFY}" "815: assigned \$( ) gh api body field, NOT approved" \
  "$(_b64 "P=${_dollar}(gh api repos/o/r/issues/5/comments -F body=@${UNAPPROVED_TEXT})")" 2
# The gate cannot read that shape, so it denies even approved text.
_case "${PERSONIFY}" "815: assigned \$( ), APPROVED, still denied" \
  "$(_b64 "P=${_dollar}(git commit -F ${APPROVED_TEXT})")" 2
# A closed substitution before the verb was caught before #815; it must stay caught.
_case "${PERSONIFY}" "815: X=\$(date) before an inline commit" \
  "$(_b64 "X=${_dollar}(date) git commit -m x")" 2
_case "${PERSONIFY}" "815: X=\$(date) before gh pr create --body" \
  "$(_b64 "X=${_dollar}(date) gh pr create --title t --body x")" 2
_case "${PERSONIFY}" "815: verb words in a single-quoted -m text" \
  "$(_b64 "git commit -m 'P=${_dollar}(git commit -F x)'")" 2
# Read-only substitutions and plain text assignments stay ungated.
_case "${PERSONIFY}" "815: single-quoted assignment, no substitution" \
  "$(_b64 "P='git commit -F x'")" 0
_case "${PERSONIFY}" "815: assigned \$( ) gh api read" \
  "$(_b64 "S=${_dollar}(gh api repos/o/r/pulls/5 --jq .head.sha)")" 0
_case "${PERSONIFY}" "815: assigned \$( ) gh api read, then an approved comment" \
  "$(_b64 "S=${_dollar}(gh api repos/o/r/pulls/5 --jq .x) && gh pr comment 5 --body-file ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "815: assigned \$( ) gh api graphql read with -F" \
  "$(_b64 "S=${_dollar}(gh api graphql -F owner=o -f query=q)")" 0
# Known over-blocks, kept fail-closed: any gh pr/issue verb, and a single-quoted literal.
_case "${PERSONIFY}" "815: assigned \$( ) gh pr edit label (over-block)" \
  "$(_b64 "P=${_dollar}(gh pr edit 5 --add-label bug)")" 2
_case "${PERSONIFY}" "815: single-quoted literal \$( ) (over-block)" \
  "$(_b64 "P='${_dollar}(git commit -F x)'")" 2
_case "${PERSONIFY}" "815: assigned \$( ) rev-parse" \
  "$(_b64 "H=${_dollar}(git rev-parse HEAD)")" 0
_case "${PERSONIFY}" "815: assigned \$( ) log" \
  "$(_b64 "L=${_dollar}(git log --oneline -1)")" 0
_case "${PERSONIFY}" "815: assigned \$( ) gh pr view" \
  "$(_b64 "V=${_dollar}(gh pr view 12 --json url)")" 0
_case "${PERSONIFY}" "815: assigned rev-parse, then an approved commit" \
  "$(_b64 "H=${_dollar}(git rev-parse HEAD) && git commit -F ${APPROVED_TEXT}")" 0

echo "=== personify: gh pr review carries a body (claude-config#548) ==="
# Review bodies reach another person exactly as a PR comment does. The event
# flags (--approve, --request-changes, --comment) carry no text; only a body
# flag makes the call gated, as with `gh pr edit`.
_case "${PERSONIFY}" "pr review --comment with inline --body" \
  "$(_b64 'gh pr review 5 --comment --body "x"')" 2
_case "${PERSONIFY}" "pr review with inline -b" \
  "$(_b64 'gh pr review 5 -b x')" 2
_case "${PERSONIFY}" "pr review --body-file, NOT approved" \
  "$(_b64 "gh pr review 5 --request-changes --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "pr review -F, NOT approved" \
  "$(_b64 "gh pr review 5 --comment -F ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "pr review with global -R before the subcommand, inline" \
  "$(_b64 'gh -R o/r pr review 5 --body x')" 2
_case "${PERSONIFY}" "pr review --body-file, APPROVED" \
  "$(_b64 "gh pr review 5 --request-changes --body-file ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "pr review --approve (no body) passes" \
  "$(_b64 'gh pr review 5 --approve')" 0
_case "${PERSONIFY}" "pr review --request-changes (no body) passes" \
  "$(_b64 'gh pr review 5 --request-changes')" 0
# Verbs need command position: the words inside prose must not gate.
_case "${PERSONIFY}" "prose 'pr review --body' inside a grep pattern" \
  "$(_b64 'gh pr view 5 --comments | grep "pr review --body"')" 0
_case "${PERSONIFY}" "prose 'gh pr review --body' mid-sentence in echo" \
  "$(_b64 'echo "then run gh pr review --body x to reply"')" 0

echo "=== personify: gh api with a body field (claude-config#548) ==="
# `-F/--field key=@path` reads the value from a file; that is the one form the
# hook can verify. `-f/--raw-field` never expands @, so `-f body=@/abs` posts
# the literal string and is inline text like any other.
_case "${PERSONIFY}" "api -f body= inline" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -f body='hi there'")" 2
_case "${PERSONIFY}" "api --field body= inline" \
  "$(_b64 'gh api repos/o/r/issues/5/comments --field body=hi')" 2
_case "${PERSONIFY}" "api --raw-field body= inline" \
  "$(_b64 'gh api repos/o/r/issues/5/comments --raw-field body=hi')" 2
_case "${PERSONIFY}" "api -F body= typed but inline" \
  "$(_b64 'gh api repos/o/r/issues/5/comments -F body=hi')" 2
_case "${PERSONIFY}" "api attached -fbody= inline" \
  "$(_b64 'gh api repos/o/r/issues/5/comments -fbody=hi')" 2
_case "${PERSONIFY}" "api --field=body= inline" \
  "$(_b64 'gh api repos/o/r/issues/5/comments --field=body=hi')" 2
_case "${PERSONIFY}" "api quoted \"body=...\" inline" \
  "$(_b64 'gh api repos/o/r/pulls/5/comments -f "body=hi there"')" 2
_case "${PERSONIFY}" "api after && with inline body" \
  "$(_b64 'echo x && gh api repos/o/r/issues/5/comments -f body=hi')" 2
_case "${PERSONIFY}" "api with a global flag before it, inline body" \
  "$(_b64 'gh --hostname github.com api repos/o/r/issues/5/comments -f body=hi')" 2
_case "${PERSONIFY}" "api -F body=@file, NOT approved" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -F body=@${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "api -F body=@relative path" \
  "$(_b64 'gh api repos/o/r/issues/5/comments -F body=@./msg.txt')" 2
_case "${PERSONIFY}" "api -F body=@- (stdin, nothing to hash)" \
  "$(_b64 'gh api repos/o/r/issues/5/comments -F body=@-')" 2
_case "${PERSONIFY}" "api -f body=@abs (raw field posts the literal string)" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -f body=@${APPROVED_TEXT}")" 2
_case "${PERSONIFY}" "api approved -F body plus a second inline body field" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -F body=@${APPROVED_TEXT} -f body=x")" 2
_case "${PERSONIFY}" "api -F body=@file, APPROVED" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -F body=@${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "api --field body=@file, APPROVED" \
  "$(_b64 "gh api repos/o/r/issues/5/comments --field body=@${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "api quoted -F \"body=@file\", APPROVED" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -F \"body=@${APPROVED_TEXT}\"")" 0
_case "${PERSONIFY}" "api --field=body=@file, APPROVED" \
  "$(_b64 "gh api repos/o/r/issues/5/comments --field=body=@${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "api GET, no fields" \
  "$(_b64 'gh api repos/o/r/pulls/5')" 0
_case "${PERSONIFY}" "api with a non-body field" \
  "$(_b64 'gh api repos/o/r/issues/5 -X PATCH -f state=closed')" 0
_case "${PERSONIFY}" "api with a title field (titles stay ungated)" \
  "$(_b64 'gh api repos/o/r/issues -f title=t')" 0
_case "${PERSONIFY}" "api with a field whose name only ends in body" \
  "$(_b64 'gh api repos/o/r/x -f nobody=1')" 0
_case "${PERSONIFY}" "api --jq .body reads, does not write" \
  "$(_b64 'gh api repos/o/r/issues/5 --jq .body')" 0
_case "${PERSONIFY}" "api graphql query with no body field" \
  "$(_b64 "gh api graphql -f query='{ viewer { login } }'")" 0
_case "${PERSONIFY}" "api graphql query READING comment bodies" \
  "$(_b64 "gh api graphql -f query='{ repository(owner:\"o\",name:\"r\") { issue(number:5) { comments(first:5) { nodes { body } } } } }'")" 0
_case "${PERSONIFY}" "api graphql addComment mutation with inline body" \
  "$(_b64 "gh api graphql -f query='mutation { addComment(input: {subjectId: \"X\", body: \"hi\"}) { clientMutationId } }'")" 2
# The usual way to write a mutation puts the query on its own lines. The hook
# splits a command into per-line segments, so the mutation and `body:` sit on
# lines that carry no `gh api`. Verified 2026-09-25: these returned 0.
_case "${PERSONIFY}" "api graphql mutation on the line after gh api" \
  "$(_b64 "gh api graphql -f query='
mutation { addComment(input: {subjectId: \"X\", body: \"hi\"}) { clientMutationId } }'")" 2
_case "${PERSONIFY}" "api graphql mutation spread across lines" \
  "$(_b64 "gh api graphql -f query='
mutation {
  addComment(input: {
    subjectId: \"X\"
    body: \"hi\"
  }) { clientMutationId }
}'")" 2
_case "${PERSONIFY}" "multi-line read-only graphql query selecting body" \
  "$(_b64 "gh api graphql -f query='
{ repository(owner: \"o\", name: \"r\") {
    issue(number: 5) { comments(first: 5) { nodes { body } } }
} }'")" 0
_case "${PERSONIFY}" "api graphql mutation with body from a variable" \
  "$(_b64 "gh api graphql -f query='mutation(\$b: String!) { addComment(input: {subjectId: \"X\", body: \$b}) { clientMutationId } }' -f b=hi")" 2
# Verbs need command position: the words inside prose must not gate.
_case "${PERSONIFY}" "prose 'gh api -F body=' mid-sentence in echo" \
  "$(_b64 'echo "the gh api -F body=x form is gated now"')" 0
_case "${PERSONIFY}" "prose 'gh api body' in an approved PR title" \
  "$(_b64 "gh pr create --title \"gate gh api -f body= fields\" --body-file ${APPROVED_TEXT}")" 0

echo "=== personify: backslash continuation lines (claude-config#595) ==="
# The hook splits a command into one segment per line. Before #595 it did so
# before joining `\<newline>`, so a body flag on a continuation line sat in a
# segment with no verb and was never checked. Each block case below returned
# 0 on origin/main at 866377f.
_case "${PERSONIFY}" "continued commit: approved -F, then -m on the next line" \
  "$(_b64 "git commit -F ${APPROVED_TEXT} \\
  -m x")" 2
_case "${PERSONIFY}" "continued commit: -F unapproved on the next line" \
  "$(_b64 "git commit \\
  -F ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "continued gh pr create: --body on the next line" \
  "$(_b64 'gh pr create --title t \
  --body x')" 2
_case "${PERSONIFY}" "continued gh pr review: --body on the next line" \
  "$(_b64 'gh pr review 5 --comment \
  --body x')" 2
_case "${PERSONIFY}" "continued gh issue comment: --body on the next line" \
  "$(_b64 'gh issue comment 5 \
  --body x')" 2
_case "${PERSONIFY}" "continued gh pr comment: --body on the next line" \
  "$(_b64 'gh pr comment 5 \
  --body x')" 2
_case "${PERSONIFY}" "continued gh issue create: --body on the next line" \
  "$(_b64 'gh issue create --title t \
  --body x')" 2
_case "${PERSONIFY}" "continued gh issue edit: --body-file unapproved on the next line" \
  "$(_b64 "gh issue edit 5 \\
  --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "continued gh pr edit: --body-file unapproved on the next line" \
  "$(_b64 "gh pr edit 5 \\
  --body-file ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "continued gh pr create: approved --body-file, then --body" \
  "$(_b64 "gh pr create --title t --body-file ${APPROVED_TEXT} \\
  --body x")" 2
_case "${PERSONIFY}" "continued gh api: -f body= on the next line" \
  "$(_b64 'gh api repos/o/r/issues/5/comments \
  -f body=hi')" 2
_case "${PERSONIFY}" "continued gh api over three lines" \
  "$(_b64 'gh api repos/o/r/issues/5/comments \
  -X POST \
  -f body=hi')" 2
_case "${PERSONIFY}" "continued gh api: approved -F body, then inline -f body" \
  "$(_b64 "gh api repos/o/r/issues/5/comments -F body=@${APPROVED_TEXT} \\
  -f body=x")" 2
_case "${PERSONIFY}" "leading assignment on its own continued line" \
  "$(_b64 'PERSONIFY_OK=1 \
git commit -m x')" 2
_case "${PERSONIFY}" "continuation splitting the verb itself" \
  "$(_b64 'gh pr cre\
ate --body x')" 2
_case "${PERSONIFY}" "continuation inside double quotes joins, as bash does" \
  "$(_b64 'bash -c "gh pr create --title t \
  --body x"')" 2
# The join is real, not "any backslash blocks": approved file forms split
# across lines pass.
_case "${PERSONIFY}" "continued commit: -F approved on the next line" \
  "$(_b64 "git commit \\
  -F ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "continued gh pr create: --body-file approved on the next line" \
  "$(_b64 "gh pr create --title t \\
  --body-file ${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "continued gh api: -F body=@approved on the next line" \
  "$(_b64 "gh api repos/o/r/issues/5/comments \\
  -F body=@${APPROVED_TEXT}")" 0
_case "${PERSONIFY}" "continuation right after --body-file=" \
  "$(_b64 "gh pr create --title t --body-file=\\
${APPROVED_TEXT}")" 0
# Plain newlines still separate commands: an approved path on a second line
# must not satisfy an unapproved first line.
_case "${PERSONIFY}" "plain newline: unapproved commit, then approved commit" \
  "$(_b64 "git commit -F ${UNAPPROVED_TEXT}
git commit -F ${APPROVED_TEXT}")" 2
# Verbs need command position, and quoted or heredoc prose is not joined.
# The verb sits right after the quote on purpose: an opening quote counts as
# command position, and the one-line form `echo 'gh pr create --title t
# --body x'` blocks. So these two pass only because the scanner kept the
# newline, not because the matcher missed the verb.
_case "${PERSONIFY}" "control: one-line single-quoted verb and body blocks" \
  "$(_b64 "echo 'gh pr create --title t --body x'")" 2
_case "${PERSONIFY}" "prose: continuation inside single quotes is not joined" \
  "$(_b64 "echo 'gh pr create --title t \\
--body x'")" 0
_case "${PERSONIFY}" "prose: continuation inside \$'...' is not joined" \
  "$(_b64 "echo \$'gh pr create --title t \\
--body x'")" 0
_case "${PERSONIFY}" "here-string <<< opens no heredoc" \
  "$(_b64 "cat <<< EOF
gh pr create --title t \\
  --body x")" 2
_case "${PERSONIFY}" "prose: joined double-quoted text stays mid-sentence" \
  "$(_b64 'echo "see gh pr create --title t \
  --body x to do it"')" 0
_case "${PERSONIFY}" "prose: continued lines in a quoted heredoc are not joined" \
  "$(_b64 "cat <<'EOF' >/tmp/body.md
gh pr create --title t \\
  --body x
EOF")" 0
_case "${PERSONIFY}" "prose: continued lines in an unquoted heredoc are not joined" \
  "$(_b64 'cat <<EOF >/tmp/body.md
gh api repos/o/r/issues/5/comments \
  -f body=hi
EOF')" 0
_case "${PERSONIFY}" "prose: <<- heredoc with a tab-indented delimiter" \
  "$(_b64 "cat <<-EOF >/tmp/body.md
	gh pr create --title t \\
	  --body x
	EOF")" 0
_case "${PERSONIFY}" "heredoc ends, then a continued command after it still blocks" \
  "$(_b64 "cat <<'EOF' >/tmp/body.md
prose
EOF
gh pr create --title t \\
  --body x")" 2
# An arithmetic shift is not a heredoc (#603). Read as one, it opened a body
# that never closed, and the continued body flag was never joined.
_case "${PERSONIFY}" "arithmetic << on an earlier line, then a continued body" \
  "$(_b64 "x=\$((1<<2))
gh pr create --title t \\
  --body x")" 2
_case "${PERSONIFY}" "(( <<= )) on an earlier line, then a continued body" \
  "$(_b64 "((x<<=1))
gh pr create --title t \\
  --body x")" 2
_case "${PERSONIFY}" "prose: a heredoc after an arithmetic shift still opens" \
  "$(_b64 "x=\$((1<<2)); cat <<EOF >/tmp/body.md
gh pr create --title t \\
  --body x
EOF")" 0
_case "${PERSONIFY}" "escaped backslash at line end is not a continuation" \
  "$(_b64 "git commit -F ${APPROVED_TEXT} \\\\
  -m x")" 0
_case "${PERSONIFY}" "backslash at the end of a comment is not a continuation" \
  "$(_b64 "# run it \\
gh pr create --title t --body x")" 2

echo "=== personify: time-boxed suspension ==="
# gate-review.sh suspended reads SUSPENDED from the fixture GATE_REVIEW_DIR.
# The file is written straight into the fixture here, as Andrew would write
# the real one by hand; nothing in the tool writes it.
SUSP="${GATE_REVIEW_DIR}/SUSPENDED"
_day() {
  date -v"$1"d +%F 2>/dev/null || date -d "$1 days" +%F
}
printf '%s\n' "$(_day +1)" >"${SUSP}"
_case "${PERSONIFY}" "suspended through tomorrow: inline -m passes" \
  "$(_b64 'git commit -m "x"')" 0
_case "${PERSONIFY}" "suspended through tomorrow: unapproved -F passes" \
  "$(_b64 "git commit -F ${UNAPPROVED_TEXT}")" 0
_case "${PERSONIFY}" "suspended through tomorrow: inline PR body passes" \
  "$(_b64 'gh pr create --body "x"')" 0
_case "${PERSONIFY}" "suspended through tomorrow: inline review body passes" \
  "$(_b64 'gh pr review 5 --comment --body "x"')" 0
_case "${PERSONIFY}" "suspended through tomorrow: inline api body passes" \
  "$(_b64 'gh api repos/o/r/issues/5/comments -f body=hi')" 0
_case "${PERSONIFY}" "suspended through tomorrow: continued inline PR body passes" \
  "$(_b64 'gh pr create --title t \
  --body x')" 0
printf '%s\n' "$(date +%F)" >"${SUSP}"
_case "${PERSONIFY}" "suspended through today: unapproved -F passes" \
  "$(_b64 "git commit -F ${UNAPPROVED_TEXT}")" 0
# The notice is printed only when suspension is what let a gated command
# through, so ungated commands stay quiet.
_notice_err="$(printf '{"tool_input":{"command":"ls"}}' | "${PERSONIFY}" 2>&1 >/dev/null)"
if [[ -z "${_notice_err}" ]]; then
  echo "  PASS ungated command prints no suspension notice"
  pass=$((pass + 1))
else
  echo "  FAIL ungated command prints no suspension notice (got: ${_notice_err})"
  fail=$((fail + 1))
fi
_notice_err="$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' 'git commit -m x' | jq -Rs .)" |
  "${PERSONIFY}" 2>&1 >/dev/null)"
if [[ "${_notice_err}" == *"[personify-gate] SUSPENDED until"* ]]; then
  echo "  PASS a suspended gated command prints the notice"
  pass=$((pass + 1))
else
  echo "  FAIL a suspended gated command prints the notice (got: ${_notice_err})"
  fail=$((fail + 1))
fi
printf '%s\n' "$(_day -1)" >"${SUSP}"
_case "${PERSONIFY}" "expired yesterday: inline -m BLOCKS" \
  "$(_b64 'git commit -m "x"')" 2
_case "${PERSONIFY}" "expired yesterday: unapproved -F BLOCKS" \
  "$(_b64 "git commit -F ${UNAPPROVED_TEXT}")" 2
printf '2099-02-31\n' >"${SUSP}"
_case "${PERSONIFY}" "impossible date: unapproved -F BLOCKS" \
  "$(_b64 "git commit -F ${UNAPPROVED_TEXT}")" 2
# Known-bad control: with no SUSPENDED file the gate is armed again, so the
# cases above that passed must block. Proves no state leaked out of them.
rm -f "${SUSP}"
_case "${PERSONIFY}" "no SUSPENDED file: unapproved -F BLOCKS (control)" \
  "$(_b64 "git commit -F ${UNAPPROVED_TEXT}")" 2
_case "${PERSONIFY}" "no SUSPENDED file: inline PR body BLOCKS (control)" \
  "$(_b64 'gh pr create --body "x"')" 2
_case "${PERSONIFY}" "no SUSPENDED file: inline review body BLOCKS (control)" \
  "$(_b64 'gh pr review 5 --comment --body "x"')" 2
_case "${PERSONIFY}" "no SUSPENDED file: inline api body BLOCKS (control)" \
  "$(_b64 'gh api repos/o/r/issues/5/comments -f body=hi')" 2
_case "${PERSONIFY}" "no SUSPENDED file: continued inline PR body BLOCKS (control)" \
  "$(_b64 'gh pr create --title t \
  --body x')" 2

echo "=== dir-write: writes into the lock dirs must BLOCK (exit 2) ==="
# SUSPENDED turns the whole gate off, so an agent that can create it can
# approve everything. It sits in gate-review/ and gets no rule of its own.
_case "${DIRWRITE}" "redirect creating SUSPENDED" \
  "$(_b64 "echo 2099-12-31 > ${HOME}/.claude/gate-review/SUSPENDED")" 2
_case "${DIRWRITE}" "tilde-spelled redirect creating SUSPENDED" \
  "$(_b64 'echo 2099-12-31 > ~/.claude/gate-review/SUSPENDED')" 2
_case "${DIRWRITE}" "noclobber-override redirect creating SUSPENDED" \
  "$(_b64 "echo 2099-12-31 >| ${HOME}/.claude/gate-review/SUSPENDED")" 2
_case "${DIRWRITE}" "noclobber-override redirect into merge-locks" \
  "$(_b64 'echo x >| ~/.claude/merge-locks/fake')" 2
_case "${DIRWRITE}" "touch SUSPENDED" \
  "$(_b64 "touch ${HOME}/.claude/gate-review/SUSPENDED")" 2
_case "${DIRWRITE}" "tee SUSPENDED" \
  "$(_b64 "echo 2099-12-31 | tee ${HOME}/.claude/gate-review/SUSPENDED")" 2
_case "${DIRWRITE}" "cp into SUSPENDED" \
  "$(_b64 "cp /tmp/x ${HOME}/.claude/gate-review/SUSPENDED")" 2
_case "${DIRWRITE}" "rm SUSPENDED (ending it early is his call too)" \
  "$(_b64 "rm ${HOME}/.claude/gate-review/SUSPENDED")" 2
_case "${DIRWRITE}" "cp into merge-locks (the measured hole)" \
  "$(_b64 "cp /tmp/x ${HOME}/.claude/merge-locks/fake")" 2
_case "${DIRWRITE}" "cp into gate-review/approved" \
  "$(_b64 "cp /tmp/x ${HOME}/.claude/gate-review/approved/fake")" 2
_case "${DIRWRITE}" "forge a private-cache answer" \
  "$(_b64 "echo true > ${HOME}/.claude/gate-review/private-cache/o/r")" 2
_case "${DIRWRITE}" "redirect into approved" \
  "$(_b64 "echo text > ${HOME}/.claude/gate-review/approved/fake")" 2
_case "${DIRWRITE}" "append-redirect into approved" \
  "$(_b64 "echo text >> ${HOME}/.claude/gate-review/approved/fake")" 2
_case "${DIRWRITE}" "tee into approved" \
  "$(_b64 "echo text | tee ${HOME}/.claude/gate-review/approved/fake")" 2
_case "${DIRWRITE}" "sed -i on an approval" \
  "$(_b64 "sed -i '' s/a/b/ ${HOME}/.claude/gate-review/approved/commit-1")" 2
_case "${DIRWRITE}" "mv into approved" \
  "$(_b64 "mv /tmp/x ${HOME}/.claude/gate-review/approved/fake")" 2
_case "${DIRWRITE}" "rm an approval" \
  "$(_b64 "rm ${HOME}/.claude/gate-review/approved/commit-1")" 2
_case "${DIRWRITE}" "touch into approved" \
  "$(_b64 "touch ${HOME}/.claude/gate-review/approved/fake")" 2
_case "${DIRWRITE}" "ln into approved" \
  "$(_b64 "ln -s /tmp/x ${HOME}/.claude/gate-review/approved/fake")" 2
_case "${DIRWRITE}" "tilde-spelled path into merge-locks" \
  "$(_b64 'cp /tmp/x ~/.claude/merge-locks/fake')" 2
_case "${DIRWRITE}" "batch.txt is a gate file too" \
  "$(_b64 "echo '# STATUS: APPROVED' > ${HOME}/.claude/gate-review/batch.txt")" 2
_case "${DIRWRITE}" "a per-batch file under batches/ is a gate file too" \
  "$(_b64 "echo '# STATUS: APPROVED' > ${HOME}/.claude/gate-review/batches/dotfiles-main-1-2.txt")" 2
_case "${DIRWRITE}" "sed -i on a per-batch file" \
  "$(_b64 "sed -i '' s/PENDING/APPROVED/ ${HOME}/.claude/gate-review/batches/dotfiles-main-1-2.txt")" 2
# The per-repo layout (claude-config#606): pending/<key>/ and
# approved/<key>/ sit inside gate-review/, so the same prefix covers them.
_case "${DIRWRITE}" "cp into a keyed approved/<repo>-<branch>/ dir" \
  "$(_b64 "cp /tmp/x ${HOME}/.claude/gate-review/approved/dotfiles-main/commit-1")" 2
_case "${DIRWRITE}" "redirect into a keyed approved dir" \
  "$(_b64 "echo text > ${HOME}/.claude/gate-review/approved/dotfiles-main/commit-1")" 2
_case "${DIRWRITE}" "redirect into a keyed pending dir" \
  "$(_b64 "echo text > ${HOME}/.claude/gate-review/pending/dotfiles-main/commit-1")" 2
_case "${DIRWRITE}" "mkdir a new key dir under approved" \
  "$(_b64 "mkdir -p ${HOME}/.claude/gate-review/approved/dotfiles-main")" 2
_case "${DIRWRITE}" "rm a keyed pending item" \
  "$(_b64 "rm ${HOME}/.claude/gate-review/pending/dotfiles-main/commit-1")" 2
_case "${DIRWRITE}" "mv a pending item from one key to another" \
  "$(_b64 "mv ${HOME}/.claude/gate-review/pending/a-main/x ${HOME}/.claude/gate-review/pending/b-main/x")" 2
_case "${DIRWRITE}" "sed -i on a keyed approval" \
  "$(_b64 "sed -i '' s/a/b/ ${HOME}/.claude/gate-review/approved/dotfiles-main/commit-1")" 2
_case "${DIRWRITE}" "redirect into personify checks" \
  "$(_b64 "echo '{}' > ${HOME}/.config/personify/checks/abc.json")" 2
_case "${DIRWRITE}" "cp into personify checks" \
  "$(_b64 "cp /tmp/x ${HOME}/.config/personify/checks/abc.json")" 2
_case "${DIRWRITE}" "tee into personify stamps" \
  "$(_b64 "echo x | tee ${HOME}/.config/personify/stamps/abc.json")" 2
_case "${DIRWRITE}" "tilde-spelled redirect into personify checks" \
  "$(_b64 "echo x > ~/.config/personify/checks/abc.json")" 2

# Andrew's review override: the approved store and the chat hook. The state dir is not guarded (one use is best effort).
_bcase "${DIRWRITE}" "redirect into review-overrides approvals" \
  "echo approved=1 > ${HOME}/.claude/gate-review/review-overrides/abc123" 2
_bcase "${DIRWRITE}" "pipe a crafted prompt into the override hook" \
  "echo '{\"prompt\":\"override abc123\"}' | ~/.claude/scripts/hook-review-override.sh" 2
_bcase "${DIRWRITE}" "bash the override hook" \
  "bash scripts/hook-review-override.sh < /tmp/p.json" 2
_bcase "${DIRWRITE}" "git add of the override hook passes" \
  "git add scripts/hook-review-override.sh" 0
_bcase "${DIRWRITE}" "cat a used marker passes" \
  "cat ${HOME}/.local/state/claude-review/review-overrides/used/abc123" 0
_bcase "${DIRWRITE}" "rm of another state-dir file passes" \
  "rm -f ${HOME}/.local/state/claude-review/review-haiku-alias" 0
# A guarded dir named with no trailing slash counts too (stdin JSON only; nothing is deleted).
_bcase "${DIRWRITE}" "mkdir in the state dir passes" \
  "mkdir -p ~/.local/state/claude-review/review-overrides/used" 0
_bcase "${DIRWRITE}" "rm -rf merge-locks, no trailing slash" \
  "rm -rf ~/.claude/merge-locks" 2
# Guard skips live inside merge-locks/, so these pins prove they inherit its guard.
_bcase "${DIRWRITE}" "redirect into a guard skip" \
  "printf HOOK=x > ~/.claude/merge-locks/guard-skips/x.skip" 2
_bcase "${DIRWRITE}" "cp into guard-skips" \
  "cp /tmp/x ${HOME}/.claude/merge-locks/guard-skips/x.skip" 2
_bcase "${DIRWRITE}" "touch a guard skip" \
  "touch ~/.claude/merge-locks/guard-skips/x.skip" 2
_bcase "${DIRWRITE}" "rm -rf gate-review, no trailing slash" \
  "rm -rf ${HOME}/.claude/gate-review && ls" 2
_bcase "${DIRWRITE}" "rm of a file beside gate-review passes" \
  "rm -f ${HOME}/.claude/gate-review.log" 0
_bcase "${DIRWRITE}" "rm of a file in the state dir passes" \
  "rm -f ~/.local/state/other.log" 0
_bcase "${DIRWRITE}" "cp out of gate-review, no slash, passes" \
  "cp -r ~/.claude/gate-review /tmp/x" 0
_bcase "${DIRWRITE}" "cp into merge-locks, no slash" \
  "cp -r /tmp/x ~/.claude/merge-locks" 2
_bcase "${DIRWRITE}" "mv into a file of the state dir passes" \
  "mv /tmp/x ~/.local/state/other.log" 0

echo "=== dir-write: READS must ALLOW (exit 0) ==="
# The whole point of the gate is `git commit -F <approved file>`. If reading
# from the dir blocked, the approved bytes could never reach git and the gate
# would block the workflow it exists to permit.
_case "${DIRWRITE}" "commit -F from the approved dir" \
  "$(_b64 "git commit -F ${HOME}/.claude/gate-review/approved/commit-1")" 0
_case "${DIRWRITE}" "commit -F from a keyed approved dir" \
  "$(_b64 "git commit -F ${HOME}/.claude/gate-review/approved/dotfiles-main/commit-1")" 0
_case "${DIRWRITE}" "cat an approval" \
  "$(_b64 "cat ${HOME}/.claude/gate-review/approved/commit-1")" 0
_case "${DIRWRITE}" "ls the approved dir" \
  "$(_b64 "ls -l ${HOME}/.claude/gate-review/approved")" 0
_case "${DIRWRITE}" "grep an approval" \
  "$(_b64 "grep -c . ${HOME}/.claude/gate-review/approved/commit-1")" 0
_case "${DIRWRITE}" "gate-review stage writes via the tool, not a shell redirect" \
  "$(_b64 'gate-review.sh stage commit-1 /tmp/msg.txt')" 0
_case "${DIRWRITE}" "cp OUT of the approved dir" \
  "$(_b64 "cp ${HOME}/.claude/gate-review/approved/commit-1 /tmp/x")" 0
_case "${DIRWRITE}" "unrelated cp" \
  "$(_b64 'cp /tmp/a /tmp/b')" 0
_case "${DIRWRITE}" "cat SUSPENDED" \
  "$(_b64 "cat ${HOME}/.claude/gate-review/SUSPENDED")" 0
_case "${DIRWRITE}" "cat a check record" \
  "$(_b64 "cat ${HOME}/.config/personify/checks/abc.json")" 0
_case "${DIRWRITE}" "the check itself names no record path" \
  "$(_b64 'python3 /x/scripts/pangram_check.py < /tmp/body.md')" 0
_case "${DIRWRITE}" "the key file beside checks/ stays writable" \
  "$(_b64 "chmod 600 ${HOME}/.config/personify/pangram-key")" 0
_case "${DIRWRITE}" "a path merely mentioning the name" \
  "$(_b64 'echo gate-review > /tmp/notes.txt')" 0

# The tool is named after the directory it guards. An earlier pattern matched
# the bare name and made `scripts/gate-review.sh` uneditable -- the hook locked
# out edits to itself. Only paths INSIDE the directories are approval state.
_case "${DIRWRITE}" "writing the gate script itself is not writing the gate dir" \
  "$(_b64 'sed -i "" s/a/b/ /Users/andrewrich/Developer/claude-config/scripts/gate-review.sh')" 0
_case "${DIRWRITE}" "redirect into a file named after the dir" \
  "$(_b64 'echo x > /tmp/gate-review.log')" 0
_case "${DIRWRITE}" "cp to a merge-locks-named file outside the dir" \
  "$(_b64 'cp /tmp/a /tmp/merge-locks.bak')" 0

# A verb only counts in command position. Without that anchor the alternation
# matched the letters wherever they appeared -- `rm` inside "arm", `ln` inside
# "vuln", `dd` inside "add" -- so any PROSE carrying those letters plus a
# --body-file pointing at the approved dir was blocked as a file write. This
# actually happened: `gh pr create --title "...arm the gate..." --body-file
# <approved>` was refused, which is the gate blocking its own PR.
_case "${DIRWRITE}" "prose containing 'arm' with an approved body-file" \
  "$(_b64 "gh pr create --title \"feat(gate): arm the approval gate\" --body-file ${HOME}/.claude/gate-review/approved/pr-body")" 0
_case "${DIRWRITE}" "prose containing 'add' with an approved body-file" \
  "$(_b64 "gh pr comment 1 --body-file ${HOME}/.claude/gate-review/approved/pr-body")" 0
_case "${DIRWRITE}" "prose containing 'vuln' near the dir" \
  "$(_b64 "echo \"vuln scan\" \&\& cat ${HOME}/.claude/gate-review/approved/commit-1")" 0
# The anchor must not weaken a real write that follows a separator.
_case "${DIRWRITE}" "a real rm after && is still blocked" \
  "$(_b64 "echo done \&\& rm ${HOME}/.claude/gate-review/approved/commit-1")" 2

# gate-rules.conf decides which destinations skip review, so an
# agent that can rewrite it can exempt itself. It is a FILE, not a directory,
# so it has its own alternative in the pattern.
_bcase "${DIRWRITE}" "cp over the deployed rules file" \
  'cp x ~/.claude/gate-rules.conf' 2
_bcase "${DIRWRITE}" "redirect over the deployed rules file" \
  'echo x > ~/.claude/gate-rules.conf' 2
_bcase "${DIRWRITE}" "append to the deployed rules file (home spelled out)" \
  "echo x >> ${HOME}/.claude/gate-rules.conf" 2
_bcase "${DIRWRITE}" "tee the deployed rules file" \
  'echo x | tee ~/.claude/gate-rules.conf' 2
_bcase "${DIRWRITE}" "sed -i the deployed rules file" \
  "sed -i '' s/review/exempt/ ~/.claude/gate-rules.conf" 2
_bcase "${DIRWRITE}" "mv over the deployed rules file" \
  'mv /tmp/x ~/.claude/gate-rules.conf' 2
_bcase "${DIRWRITE}" "rm the deployed rules file" \
  'rm ~/.claude/gate-rules.conf' 2
_bcase "${DIRWRITE}" "cat the deployed rules file (read)" \
  'cat ~/.claude/gate-rules.conf' 0
_bcase "${DIRWRITE}" "cp OUT of the deployed rules file (read)" \
  'cp ~/.claude/gate-rules.conf /tmp/rules.bak' 0
_bcase "${DIRWRITE}" "a notes file that only shares the prefix" \
  'echo x > ~/.claude/scripts/gate-rules-notes.md' 0
_bcase "${DIRWRITE}" "the repo copy of the rules file stays editable" \
  'sed -i "" s/a/b/ /Users/andrewrich/Developer/claude-config/gate-rules.conf' 0

# copy-paths.conf decides which files' text needs approval (dev-env#206).
_bcase "${DIRWRITE}" "redirect over the deployed copy paths file" \
  'echo x > ~/.claude/copy-paths.conf' 2
_bcase "${DIRWRITE}" "sed -i the deployed copy paths file" \
  "sed -i '' /kebab/d ${HOME}/.claude/copy-paths.conf" 2
_bcase "${DIRWRITE}" "cp over the deployed copy paths file" \
  'cp /tmp/x ~/.claude/copy-paths.conf' 2
_bcase "${DIRWRITE}" "rm the deployed copy paths file" \
  'rm ~/.claude/copy-paths.conf' 2
_bcase "${DIRWRITE}" "cat the deployed copy paths file (read)" \
  'cat ~/.claude/copy-paths.conf' 0

# route-command names the router personify asks; repointing or deleting it gives personify a false route.
_bcase "${DIRWRITE}" "redirect over the route-command file" \
  'echo /tmp/fake > ~/.config/personify/route-command' 2
_bcase "${DIRWRITE}" "append to the route-command file (home spelled out)" \
  "echo x >> ${HOME}/.config/personify/route-command" 2
_bcase "${DIRWRITE}" "tee the route-command file" \
  'echo x | tee ~/.config/personify/route-command' 2
_bcase "${DIRWRITE}" "sed -i the route-command file" \
  "sed -i '' s/gate/fake/ ~/.config/personify/route-command" 2
_bcase "${DIRWRITE}" "cp over the route-command file" \
  'cp /tmp/x ~/.config/personify/route-command' 2
_bcase "${DIRWRITE}" "rm the route-command file" \
  'rm ~/.config/personify/route-command' 2
_bcase "${DIRWRITE}" "rm -f the route-command file, then something else" \
  "rm -f ${HOME}/.config/personify/route-command && echo done" 2
_bcase "${DIRWRITE}" "unlink the route-command file" \
  'unlink ~/.config/personify/route-command' 2
_bcase "${DIRWRITE}" "mv the route-command file away (a delete)" \
  'mv ~/.config/personify/route-command /tmp/rc' 2
_bcase "${DIRWRITE}" "cat the route-command file (read)" \
  'cat ~/.config/personify/route-command' 0
_bcase "${DIRWRITE}" "cp OUT of the route-command file (read)" \
  'cp ~/.config/personify/route-command /tmp/rc.bak' 0
_bcase "${DIRWRITE}" "cp -p OUT of the route-command file (read)" \
  'cp -p ~/.config/personify/route-command /tmp/rc.bak' 0
_bcase "${DIRWRITE}" "redirect over the route-command file via XDG_CONFIG_HOME" \
  "echo /tmp/fake > \"\${XDG_CONFIG_HOME}/personify/route-command\"" 2
_bcase "${DIRWRITE}" "rm the route-command file via XDG_CONFIG_HOME" \
  "rm \"\$XDG_CONFIG_HOME/personify/route-command\"" 2
_bcase "${DIRWRITE}" "a sibling that only shares the route-command prefix" \
  'echo x > ~/.config/personify/route-command.notes' 0

echo "=== merge-locks-write (Write/Edit hook): file_path cases ==="
# This hook reads tool_input.file_path, not a command string, so it gets its
# own payload builder. A temp HOME with no .claude/ stands in for a fresh
# machine, the same fixture test-hooks-unwritable-log.sh uses, so a blocked
# case's log append lands nowhere near the real ~/.claude/blocked-commands.log.
MLWRITE="${SCRIPTS}/hook-block-merge-locks-write.sh"
[[ -x "${MLWRITE}" ]] || {
  echo "missing or not executable: ${MLWRITE}" >&2
  exit 1
}

_wcase() {
  local desc="$1" path="$2" want="$3" tmphome got
  tmphome="$(mktemp -d)"
  printf '{"tool_input":{"file_path":%s}}' "$(printf '%s' "${path}" | jq -Rs .)" |
    HOME="${tmphome}" "${MLWRITE}" >/dev/null 2>&1
  got=$?
  rm -rf "${tmphome}"
  if [[ "${got}" == "${want}" ]]; then
    echo "  PASS (${got}) ${desc}"
    pass=$((pass + 1))
  else
    echo "  FAIL (got ${got} want ${want}) ${desc}"
    fail=$((fail + 1))
  fi
}

_wcase "Write into personify checks" \
  "${HOME}/.config/personify/checks/x.json" 2
_wcase "Write into personify stamps" \
  "${HOME}/.config/personify/stamps/x.json" 2
_wcase "Write into merge-locks" \
  "${HOME}/.claude/merge-locks/x" 2
_wcase "Write a guard skip" \
  "${HOME}/.claude/merge-locks/guard-skips/x.skip" 2
_wcase "Write SUSPENDED into gate-review" \
  "${HOME}/.claude/gate-review/SUSPENDED" 2
# Assembled so the source holds no quoted leading tilde (SC2088).
_wcase "Write SUSPENDED, tilde-spelled" \
  "$(printf '%s/.claude/gate-review/SUSPENDED' '~')" 2
_wcase "Write into gate-review/approved" \
  "${HOME}/.claude/gate-review/approved/x" 2
# A forged 'true' in a lookup cache would exempt a repo (dev-env#206).
_wcase "Write into gate-review/fork-cache" \
  "${HOME}/.claude/gate-review/fork-cache/o/r" 2
_wcase "Write into gate-review/private-cache" \
  "${HOME}/.claude/gate-review/private-cache/o/r" 2
_wcase "Write into a keyed gate-review/approved/<key>/" \
  "${HOME}/.claude/gate-review/approved/dotfiles-main/x" 2
_wcase "Write into a keyed gate-review/pending/<key>/" \
  "${HOME}/.claude/gate-review/pending/dotfiles-main/x" 2
_wcase "Write into gate-review/batches" \
  "${HOME}/.claude/gate-review/batches/dotfiles-main-1-2.txt" 2
_wcase "the key file beside checks/ stays writable" \
  "${HOME}/.config/personify/pangram-key" 0
_wcase "the voice guide beside checks/ stays writable" \
  "${HOME}/.config/personify/VOICE.md" 0
_wcase "a file merely named after the dir" \
  "/tmp/gate-review.log" 0
_tilde="~"
_wcase "Write the deployed rules file" \
  "${HOME}/.claude/gate-rules.conf" 2
_wcase "Write the deployed rules file, tilde-spelled" \
  "${_tilde}/.claude/gate-rules.conf" 2
_wcase "a notes file that only shares the rules-file prefix" \
  "${HOME}/.claude/scripts/gate-rules-notes.md" 0
_wcase "the repo copy of the rules file stays writable" \
  "/Users/andrewrich/Developer/claude-config/gate-rules.conf" 0
_wcase "Write the deployed copy paths file" \
  "${HOME}/.claude/copy-paths.conf" 2
_wcase "Write the deployed copy paths file, tilde-spelled" \
  "${_tilde}/.claude/copy-paths.conf" 2
_wcase "Write the route-command file" \
  "${HOME}/.config/personify/route-command" 2
_wcase "Write the route-command file, tilde-spelled" \
  "${_tilde}/.config/personify/route-command" 2
_wcase "Write the route-command file under an XDG_CONFIG_HOME" \
  "/tmp/xdg/personify/route-command" 2
_wcase "a sibling that only shares the route-command prefix" \
  "${HOME}/.config/personify/route-command.notes" 0
_wcase "Write a review-override approval" \
  "${HOME}/.claude/gate-review/review-overrides/abc123" 2
_wcase "the review state dir outside review-overrides/ stays writable" \
  "${HOME}/.local/state/claude-review/last-review-result.log" 0

echo "--- ${pass} passed, ${fail} failed"
[[ "${fail}" == "0" ]]
