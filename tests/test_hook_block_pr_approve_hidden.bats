#!/usr/bin/env bats
# Tests for the PR-approve hook: writes hidden by quoting, here-strings, shells and GraphQL names.
# Run: bats tests/test_hook_block_pr_approve_hidden.bats
# The first test file (test_hook_block_pr_approve.bats) covers the main forms and the #858 reads.

HOOK="${BATS_TEST_DIRNAME}/../scripts/hook-block-pr-approve.sh"

setup() {
  TMP_HOME="$(mktemp -d)"
  readonly TMP_HOME
  export HOME="${TMP_HOME}"
  mkdir -p "${HOME}/.claude"
}

# A direct rm is acceptable here: TMP_HOME is always the fresh mktemp -d directory from setup,
# never a path a test input chooses, as in the sibling test file.
teardown() {
  rm -rf "${TMP_HOME}"
}

# Feed a command to the hook the way the harness does. Exit 2 means blocked.
run_hook() {
  printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$1" | jq -Rs .)" |
    bash "${HOOK}"
}

# Every command given must exit 2; the first that does not is named.
assert_all_blocked() {
  local c
  for c in "$@"; do
    run run_hook "${c}"
    if [ "${status}" -ne 2 ]; then
      printf 'not blocked (exit %s): %s\n' "${status}" "${c}" >&2
      return 1
    fi
  done
}

# Every command given must exit 0; the first that does not is named.
assert_all_allowed() {
  local c
  for c in "$@"; do
    run run_hook "${c}"
    if [ "${status}" -ne 0 ]; then
      printf 'blocked (exit %s): %s\n' "${status}" "${c}" >&2
      return 1
    fi
  done
}

R="gh api repos/o/r/pulls/7/reviews"
EV="repos/o/r/pulls/7/reviews/1/events"

@test "known-bad: a here-string payload beside a read blocks" {
  assert_all_blocked \
    "${R}; cat <<<'gh api -X POST repos/o/r/pulls/7/re\${E}views/1/events -f event=APP\${E}ROVE' | bash" \
    "${R}; grep '' <<<'gh api -X POST repos/o/r/pulls/7/re\${E}views/1/events -f event=APP\${E}ROVE' | bash" \
    "${R}; cat <<<'gh api repos/o/r/pulls/7/re\${E}views/1/events -f event=COMMENT'" \
    "${R}; tail -n1 <<<'x -f event=COMMENT'"
}

@test "known-bad: a shell, interpreter or xargs beside a reviews call blocks" {
  assert_all_blocked \
    "${R}; cat /x/p | bash" \
    "${R}; cat /x/p | sh" \
    "${R}; cat /x/p | zsh" \
    "${R}; cat /x/p.py | python3" \
    "${R}; cat /x/p | /bin/bash" \
    "${R}; cat /x/args | xargs gh api" \
    "${R}; cat /x/args | xargs -n2 sh -c" \
    "${R}; cat /x/p | source /dev/stdin" \
    "${R}; cat /x/p | . /dev/stdin" \
    "${R}; tail -n1 </x/p | bash" \
    "${R} && command bash /x/p.sh" \
    "${R}; env A=1 bash /x/p.sh" \
    "${R}; bash -c 'gh api repos/o/r/pulls/7/reviews --jq length'" \
    "${R}; if bash /x/p.sh; then :; fi" \
    "${R}; { bash /x/p.sh; }" \
    "${R}; ! bash /x/p.sh" \
    "${R}; if true; then :; else bash /x/p.sh; fi" \
    "${R}; while bash /x/p.sh; do :; done" \
    "${R}; until bash /x/p.sh; do :; done" \
    "${R}; timeout 5 bash /x/p.sh" \
    "${R}; nice -n 5 sh /x/p.sh" \
    "${R}; if xargs gh api </x/args; then :; fi" \
    "${R}; cat /x/args | timeout 5 xargs gh api" \
    "${R}; (bash /x/p.sh)" \
    "${R}; perl /x/p.pl" \
    "${R}; node /x/p.js" \
    "${R} --jq length; echo Z2ggYXBp | base64 --decode | xargs env" \
    "${R}; cat /x/args | xargs timeout 5" \
    "${R}; cat /x/args | xargs -n 2 -P 4 sudo" \
    "${R}; base64 -d </x/b | awk '{system(\$0)}'" \
    "${R}; find /x -name p -exec /x/run {} +" \
    "${R}; cat /x/cmds | parallel" \
    "${R}; watch -n1 /x/p" \
    "${R} --jq length; perl5.34 -e 'system(1)'" \
    "${R}; ruby3.3 -e 'x'" \
    "${R}; nodejs /x/p.js" \
    "${R}; php /x/p.php" \
    "${R}; if . /dev/stdin; then :; fi </x/p" \
    "${R}; { . /x/p.sh; }" \
    "${R}; ! . /x/p.sh" \
    "${R}; base64 -d </x/b | sed e" \
    "${R}; base64 -d </x/b | sed '1e'" \
    "${R}; base64 -d </x/b | sed 's/^/x/e'" \
    "${R}; base64 -d </x/b | sed '1!e'" \
    "${R}; base64 -d </x/b | sed '/x/{e}'" \
    "${R} --jq length; echo Z2g= | base64 --decode | tcsh" \
    "${R}; cat /x/p | csh" \
    "${R}; cat /x/p | ash" \
    "${R}; cat /x/p | mksh" \
    "${R}; cat /x/p | bash5" \
    "${R}; cat /x/p | zsh5" \
    "${R} --jq length; \$'\\x62ash' -c x" \
    "${R}; cat /x/p | some-new-runner" \
    "${R}; cat /x/p | 'tcsh'" \
    "${R}; cat /x/p | while read l; do \$l; done" \
    "${R}; c=/x/run; \$c /x/p"
}

@test "common read pipelines beside a reviews read still pass" {
  assert_all_allowed \
    "${R} | jq ." \
    "${R} --jq '.[] | .id'" \
    "${R} --jq '.[] | select(.state == \"APPROVED\") | .user.login' | sort | uniq -c" \
    "${R} 2>&1 | head -5" \
    "${R} | jq -r '.[].id' | while read -r id; do echo \"\${id}\"; done"
}

@test "a . flag value and sed without e beside a read still pass" {
  assert_all_allowed \
    "${R} --jq ." \
    "${R} -q ." \
    "${R} | sed -e 's/a/b/g'" \
    "${R} | sed -n '/review/p'"
}

@test "a reads pipeline with xargs running a printer still passes" {
  assert_all_allowed \
    "${R} --jq '.[].id' | xargs -n1 echo" \
    "${R} --jq '.[].id' | xargs" \
    "${R} --jq '.[].id' | xargs -I{} printf 'id %s\n' {}" \
    "${R} | awk '{print \$1}'"
}

@test "a reads pipeline with xargs but no gh or shell still passes" {
  assert_all_allowed \
    "${R} --paginate | jq -r '.[] | .id' | xargs -n1 printf '%s\n' | sort -u"
}

@test "known-bad: a flag stored in a variable blocks" {
  assert_all_blocked \
    "A='-f event=COMMENT'; ${R} \$A" \
    "A=-f; B=event=COMMENT; ${R} \$A \$B" \
    "A=\$'-f'; ${R} \$A event=COMMENT" \
    "A=-X; ${R}/1/dismissals \$A PUT"
}

@test "known-bad: a quoted or escaped write flag blocks" {
  assert_all_blocked \
    "gh api ${EV} \"-f\" event=APP''ROVE" \
    "gh api ${EV} '-f' event=COMMENT" \
    "gh api ${EV} \\-f event=COMMENT" \
    "gh api ''-X POST ${EV}" \
    "gh api \"-X\" PUT repos/o/r/pulls/7/reviews/1/dismissals" \
    "${R} \"--input\" /x/a.json" \
    "${R} '--field' event=COMMENT" \
    "${R} -\"F\" event=COMMENT"
}

@test "known-bad: a quoted or split gh pr review approve flag blocks" {
  assert_all_blocked \
    "gh pr review 7 \"--approve\"" \
    "gh pr review 7 --app''rove" \
    "gh pr review 7 -''a" \
    "gh p''r review 7 --approve" \
    "gh pr rev\"\"iew 7 -a"
}

@test "dequoting does not block reads or prose" {
  assert_all_allowed \
    "${R} --jq '.[] | \"a -f b\"'" \
    "tail -f /x/log; ${R}" \
    "git commit -m 'docs: say who can approve'" \
    "${R} | jq -r '.[].id' | sort -u" \
    "gh pr review 7 --comment --body-file /x/b.md"
}

@test "known-bad: GraphQL review mutations block, even quote-split" {
  assert_all_blocked \
    "gh api graphql -f query='mutation { dismissPullRequestReview(input:{pullRequestReviewId:\"X\", message:\"m\"}) { clientMutationId } }'" \
    "gh api graphql -f query='mutation { updatePullRequestReview(input:{pullRequestReviewId:\"X\", body:\"b\"}) { clientMutationId } }'" \
    "gh api graphql -f query='mutation { deletePullRequestReview(input:{pullRequestReviewId:\"X\"}) { clientMutationId } }'" \
    "gh api graphql -f query='mutation { submitPull'\"\"'RequestReview(input:{pullRequestReviewId:\"X\", event:APPROVE}) { clientMutationId } }'" \
    "gh api graphql -f query='mutation { addPull''RequestReview(input:{pullRequestId:\"X\"}) { clientMutationId } }'" \
    "gh api graphql -f 'query'=@/x/q.graphql"
}

@test "known-bad: a GraphQL query built by substitution blocks" {
  assert_all_blocked \
    "gh api graphql -f query=\"\$(cat /x/q.graphql)\"" \
    "gh api graphql -f query=\"\`cat /x/q.graphql\`\"" \
    "q=\$(cat /x/q); gh api graphql -f query=\"\${q}\""
}

@test "GraphQL reads and thread comment edits still pass" {
  assert_all_allowed \
    "gh api graphql -f query='{ repository(owner:\"o\", name:\"r\") { pullRequest(number:7) { reviewDecision } } }'" \
    "gh api graphql -f query='mutation { updatePullRequestReviewComment(input:{pullRequestReviewCommentId:\"X\", body:\"b\"}) { clientMutationId } }'" \
    "gh api graphql -f query='mutation { addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:\"X\", body:\"b\"}) { clientMutationId } }'"
}

@test "a pending review field with its key quoted before = passes" {
  assert_all_allowed \
    "gh api -X POST repos/o/r/pulls/7/reviews -f commit_id=abc -F 'comments[][body]'=@/x/c.txt"
}
