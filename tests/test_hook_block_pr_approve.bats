#!/usr/bin/env bats
# Tests for the PreToolUse hook that keeps PR approval human-only.
# Run: bats tests/test_hook_block_pr_approve.bats
#
# Andrew's approving review is the merge lock under the "review" policy
# outcome, so an agent-posted approval would be a forged lock.

HOOK="${BATS_TEST_DIRNAME}/../scripts/hook-block-pr-approve.sh"

setup() {
  TMP_HOME="$(mktemp -d)"
  readonly TMP_HOME
  export HOME="${TMP_HOME}"
  mkdir -p "${HOME}/.claude"
}

teardown() {
  rm -rf "${TMP_HOME}"
}

# Feed a command to the hook the way the harness does. Exit 2 means blocked.
run_hook() {
  printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$1" | jq -Rs .)" |
    bash "${HOOK}"
}

# --- blocked: gh pr review ---------------------------------------------------

@test "blocks gh pr review --approve" {
  run run_hook 'gh pr review 145 --approve'
  [ "${status}" -eq 2 ]
}

@test "blocks gh pr review -a with a repo flag" {
  run run_hook 'gh pr review 145 -R smartwatermelon/claude-wrapper -a'
  [ "${status}" -eq 2 ]
}

@test "blocks a short-flag cluster holding a" {
  run run_hook 'gh pr review 145 -ab "lgtm"'
  [ "${status}" -eq 2 ]
}

@test "blocks command gh pr review --approve after a cd" {
  run run_hook 'cd /x && command gh pr review --approve 145'
  [ "${status}" -eq 2 ]
}

@test "the block message names the merge, not a way around" {
  run run_hook 'gh pr review 145 --approve'
  [[ "${output}" == *"approving a pull request is a human-only action"* ]]
  [[ "${output}" == *"gh pr merge <N> --squash --delete-branch"* ]]
}

@test "a block is logged" {
  run run_hook 'gh pr review 145 --approve'
  grep -q 'BLOCKED PR APPROVE: gh pr review 145 --approve' "${HOME}/.claude/blocked-commands.log"
}

# --- blocked: REST -----------------------------------------------------------

@test "blocks gh api POST reviews with event=APPROVE" {
  run run_hook 'gh api repos/o/r/pulls/7/reviews -f event=APPROVE'
  [ "${status}" -eq 2 ]
}

@test "blocks a reviews write whose event comes from a file" {
  run run_hook 'gh api repos/o/r/pulls/7/reviews --input body.json'
  [ "${status}" -eq 2 ]
}

@test "blocks submitting a pending review" {
  run run_hook 'gh api -X POST repos/o/r/pulls/7/reviews/99/events -f event=approve'
  [ "${status}" -eq 2 ]
}

@test "blocks a reviews write with -F and no APPROVE word" {
  run run_hook 'gh api repos/o/r/pulls/7/reviews -F event=@ev.txt'
  [ "${status}" -eq 2 ]
}

@test "blocks curl to the reviews endpoint" {
  run run_hook 'curl -s -H "Authorization: token t0k" -d @b.json https://api.github.com/repos/o/r/pulls/7/reviews'
  [ "${status}" -eq 2 ]
}

# --- pending reviews ----------------------------------------------------------

# Feed a command with a cwd, the way the harness does for a relative --input path.
run_hook_cwd() {
  printf '{"cwd":%s,"tool_input":{"command":%s}}' \
    "$(printf '%s' "$1" | jq -Rs .)" "$(printf '%s' "$2" | jq -Rs .)" |
    bash "${HOOK}"
}

@test "allows a pending review from a JSON file with no event" {
  printf '{"commit_id":"abc","body":"","comments":[{"path":"a","line":1,"body":"x"}]}' >"${TMP_HOME}/r.json"
  run run_hook "gh api --method POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json --jq .html_url"
  [ "${status}" -eq 0 ]
}

@test "allows a pending review through the real gh binary" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "/opt/homebrew/bin/gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 0 ]
}

@test "known-bad: a relative path blocks, even with a cwd" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook_cwd "${TMP_HOME}" "gh api -X POST repos/o/r/pulls/7/reviews --input r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: a second JSON document with an event blocks" {
  printf '{"body":"x"}\n{"event":"COMMENT"}\n' >"${TMP_HOME}/r.json"
  run run_hook "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: glob, quote, backslash or tilde in the command blocks" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  for p in "${TMP_HOME}/r?json" "${TMP_HOME}/r*" "\"${TMP_HOME}/r.json\"" "${TMP_HOME}/r\\.json" "${TMP_HOME}/r[.]json"; do
    run run_hook "gh api repos/o/r/pulls/7/reviews --input ${p}"
    [ "${status}" -eq 2 ]
  done
  run run_hook "gh api repos/o/r/pulls/7/reviews --input ~/r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: a gh at another path blocks" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "/tmp/x/gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: a review file with event APPROVE still blocks" {
  printf '{"event":"APPROVE","body":""}' >"${TMP_HOME}/r.json"
  run run_hook "gh api --method POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: a review file with any event blocks" {
  printf '{"event":"COMMENT","body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: a pending review file chained to another command blocks" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json; echo done"
  [ "${status}" -eq 2 ]
  run run_hook "printf '{}' >${TMP_HOME}/r.json && gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: a pending review file with an extra field blocks" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json -f event=APPROVE"
  [ "${status}" -eq 2 ]
  run run_hook "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json -F event=COMMENT"
  [ "${status}" -eq 2 ]
}

@test "known-bad: stdin, a variable path, or a non-object file blocks" {
  run run_hook 'gh api repos/o/r/pulls/7/reviews --input -'
  [ "${status}" -eq 2 ]
  run run_hook "gh api repos/o/r/pulls/7/reviews --input \"\${F}\""
  [ "${status}" -eq 2 ]
  printf '[]' >"${TMP_HOME}/r.json"
  run run_hook "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
}

@test "known-bad: a pending review file sent to a review's own path blocks" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews/99/events --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
  run run_hook "gh api -X PUT repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
}

# Agents write a quoted --jq and check identity first; 0 of 9 such calls passed before.
@test "allows a pending review with a single-quoted --jq filter" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json --jq '{id,state,html_url}'"
  [ "${status}" -eq 0 ]
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json --jq='.id | tostring'"
  [ "${status}" -eq 0 ]
}

@test "allows an identity check chained before a pending review" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "gh api user --jq .login && gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 0 ]
  run run_hook "/opt/homebrew/bin/gh api user --jq '.login' && gh api -X POST repos/o/r/pulls/49/reviews --input ${TMP_HOME}/r.json --jq '{id,state,html_url}'"
  [ "${status}" -eq 0 ]
}

@test "known-bad: a quote anywhere but a --jq value still blocks" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews --input '${TMP_HOME}/r.json'"
  [ "${status}" -eq 2 ]
  run run_hook "gh api -X POST 'repos/o/r/pulls/7/reviews' --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 2 ]
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json --jq \"{id}\""
  [ "${status}" -eq 2 ]
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json --jq '.id"
  [ "${status}" -eq 2 ]
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json&& gh api user"
  [ "${status}" -eq 2 ]
}

@test "known-bad: only gh api user may be chained before a pending review" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  local pending="gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews/9/events && ${pending}"
  [ "${status}" -eq 2 ]
  run run_hook "gh api user --jq .login || ${pending}"
  [ "${status}" -eq 2 ]
  run run_hook "gh api user | ${pending}"
  [ "${status}" -eq 2 ]
  run run_hook "${pending} && gh api -X POST repos/o/r/pulls/7/reviews/9/events"
  [ "${status}" -eq 2 ]
  run run_hook "${pending} && ${pending}"
  [ "${status}" -eq 2 ]
  run run_hook "gh api user -X POST && ${pending}"
  [ "${status}" -eq 2 ]
  run run_hook "gh api user"
  [ "${status}" -eq 0 ]
}

# --- pending review in field form (#930) ----------------------------------------

@test "allows a pending review in field form with inline comments" {
  printf 'see line 98\n' >"${TMP_HOME}/c.txt"
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews -f commit_id=abc -F 'comments[][path]=a.sh' -F 'comments[][line]=98' -F 'comments[][body]=@${TMP_HOME}/c.txt'"
  [ "${status}" -eq 0 ]
  run run_hook "gh api repos/o/r/pulls/7/reviews -f body='overall note' -f commit_id=abc --jq .id"
  [ "${status}" -eq 0 ]
}

@test "allows a pending review file with commit_id, body and comments only" {
  printf '{"commit_id":"abc","body":"x","comments":[{"path":"a","line":1,"side":"RIGHT","body":"y"}]}' >"${TMP_HOME}/r.json"
  run run_hook "gh api -X POST repos/o/r/pulls/7/reviews --input ${TMP_HOME}/r.json"
  [ "${status}" -eq 0 ]
}

# --- deleting a pending review (#930) --------------------------------------------

@test "allows deleting a pending review by its numeric id" {
  run run_hook 'gh api -X DELETE repos/o/r/pulls/7/reviews/123'
  [ "${status}" -eq 0 ]
  run run_hook 'gh api --method DELETE repos/o/r/pulls/7/reviews/123'
  [ "${status}" -eq 0 ]
  run run_hook 'gh api user --jq .login && gh api -X DELETE /repos/o/r/pulls/7/reviews/123'
  [ "${status}" -eq 0 ]
}

@test "known-bad: a DELETE that is not the exact pending-review shape blocks" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  local e="repos/o/r/pulls/7/reviews"
  assert_all_blocked \
    "gh api -X DELETE ${e}/123/dismissals" \
    "gh api -X PUT ${e}/123/dismissals -f message=x" \
    "gh api ${e}/123/dismissals -f message=x" \
    "gh api -X POST ${e}/123/dismissals" \
    "gh api -X DELETE ${e}/123/events" \
    "gh api -X DELETE ${e}/abc" \
    "gh api -X DELETE ${e}/\$ID" \
    "gh api -X DELETE \"${e}/\${ID}\"" \
    "gh api -X DELETE ${e}/123?x=1" \
    "gh api -X DELETE ${e}/123/" \
    "gh api -X DELETE ${e}" \
    "gh api -X DELETE -X POST ${e}/123" \
    "gh api -X DELETE --method POST ${e}/123" \
    "gh api -X DELETE -X DELETE ${e}/123" \
    "gh api -X DELETE ${e}/123 -f event=APPROVE" \
    "gh api -X DELETE ${e}/123 -F body=@/x/b.txt" \
    "gh api -X DELETE ${e}/123 --input ${TMP_HOME}/r.json" \
    "gh api -X DELETE ${e}/123 -H 'X-HTTP-Method-Override: POST'" \
    "gh api -X DELETE ${e}/123 ${e}/124" \
    "gh api -X DELETE ${e}/123 && gh api -X POST ${e}/123/events -f event=APPROVE" \
    "gh api -X DELETE ${e}/123; gh api ${e} -f event=APPROVE" \
    "gh api -X DELETE ${e}/123 && gh api -X DELETE ${e}/124" \
    "gh api -X DELETE ${e}/123 && gh api -X POST ${e} --input ${TMP_HOME}/r.json" \
    "gh api -X DELETE ${e}/123 && gh api ${e}" \
    "curl -X DELETE https://api.github.com/${e}/123"
}

# --- reads beside other commands (#858) -----------------------------------------

@test "allows a reviews read beside another command's write-like flags" {
  run run_hook 'tail -f /x/log; gh api repos/o/r/pulls/7/reviews'
  [ "${status}" -eq 0 ]
  run run_hook "grep -F x /x/f && gh api repos/o/r/pulls/7/reviews --jq '.[].state'"
  [ "${status}" -eq 0 ]
  run run_hook "gh api repos/o/r/pulls/7/reviews --paginate | jq -r '.[] | .id' | xargs -n1 printf '%s\n' | sort -u"
  [ "${status}" -eq 0 ]
  run run_hook 'head -n 5 /x/log; gh api -X GET repos/o/r/pulls/7/reviews 2>/dev/null'
  [ "${status}" -eq 0 ]
}

# Another segment may build the endpoint without naming it; a read beside it must not hide its write.
@test "known-bad: a read does not hide a write whose endpoint is built elsewhere" {
  local r="gh api repos/o/r/pulls/7/reviews"
  assert_all_blocked \
    "X=reviews; ${r}; gh api repos/o/r/pulls/7/\$X -f event=APPROVE" \
    "X=reviews; ${r}; gh api \"repos/o/r/pulls/7/\$X\" -F event=@/x/ev" \
    "${r}; printf 'repos/o/r/pulls/7/re%s' views | xargs gh api --input /x/a.json" \
    "${r} | xargs -I{} gh api -X POST {}/1/events -f event=APPROVE" \
    "${r}; printf 'gh api repos/o/r/pulls/7/re%sviews -f event=APPR%sOVE' '' '' | bash" \
    "${r}; jq -rn '\"gh api repos/o/r/pulls/7/re\" + \"views -X POST\"' | bash" \
    "${r}; curl -d @/x/b.json https://api.github.com/repos/o/r/pulls/7/re\$V" \
    "${r}; sort --compress-program=/x/p /x/f; gh api -X POST repos/o/r/pulls/7/\$X"
}

@test "allows a reviews read beside a path that contains approve" {
  run run_hook 'cat /x/scripts/hook-block-pr-approve.sh; gh api repos/o/r/pulls/7/reviews'
  [ "${status}" -eq 0 ]
  run run_hook "grep -n approve /x/tests/test_hook_block_pr_approve.bats || gh api repos/o/r/pulls/7/reviews --jq length"
  [ "${status}" -eq 0 ]
}

@test "allows a reviews read with a double-quoted variable in the endpoint" {
  run run_hook "gh pr view 6905 --json files -q '.files[].path'; gh api \"repos/o/r/pulls/\${n}/reviews?per_page=100\" -q '.[].user.login'; tail -f /x/log"
  [ "${status}" -eq 0 ]
}

@test "allows writing a repro file from a quoted heredoc" {
  run run_hook "cat > /x/repro.sh <<'EOF'
gh api \"repos/o/r/pulls/\$n/reviews?per_page=100\" --jq length
EOF
grep -F -c reviews /x/repro.sh"
  [ "${status}" -eq 0 ]
}

# --- APPROVE is denied in every form (#858, #930) -------------------------------

# Every command given must exit 2; the first that does not is named. A case with event=APPROVE also
# runs as event=COMMENT and as a quote-split APP''ROVE, so the word APPROVE alone cannot block it.
assert_all_blocked() {
  local c v split="event=APP''ROVE"
  for c in "$@"; do
    for v in "${c}" "${c//event=APPROVE/event=COMMENT}" "${c//event=APPROVE/${split}}"; do
      run run_hook "${v}"
      if [ "${status}" -ne 2 ]; then
        printf 'not blocked (exit %s): %s\n' "${status}" "${v}" >&2
        return 1
      fi
    done
  done
}

@test "known-bad: an APPROVE field in every flag spelling blocks" {
  local e="repos/o/r/pulls/7/reviews"
  assert_all_blocked \
    "gh api ${e} -f event=APPROVE" \
    "gh api ${e} -F event=APPROVE" \
    "gh api ${e} --field event=APPROVE" \
    "gh api ${e} --raw-field event=APPROVE" \
    "gh api ${e} --field=event=APPROVE" \
    "gh api ${e} --raw-field=event=APPROVE" \
    "gh api ${e} -fevent=APPROVE" \
    "gh api ${e} -Fevent=APPROVE" \
    "gh api -X POST ${e} -f event=APPROVE" \
    "gh api --method=POST ${e} -f event=APPROVE" \
    "gh api -X GET ${e} -f event=APPROVE"
}

@test "known-bad: an APPROVE event in any case or quoting blocks" {
  local e="repos/o/r/pulls/7/reviews"
  assert_all_blocked \
    "gh api ${e} -f event=approve" \
    "gh api ${e} -f event=Approve" \
    "gh api ${e} -f 'event=APPROVE'" \
    "gh api ${e} -f \"event=APPROVE\"" \
    "gh api ${e} -f event='APPROVE'" \
    "gh api ${e} -f event=APP''ROVE" \
    "gh api ${e} -f ev''ent=APPROVE" \
    "gh api ${e} -f event=\"APP\"ROVE" \
    "gh api ${e} -f 'Event=APPROVE'" \
    "gh api ${e} -F 'comments[][body]=@/x/c.txt' -f event=APPROVE" \
    "gh api ${e} -F 'comments[][body]=@/x/c.txt' -f 'event=APPROVE'" \
    "gh api '${e}' -f commit_id=abc -f event=APPROVE"
}

@test "known-bad: an event read from a file in field form blocks" {
  printf 'APPROVE' >"${TMP_HOME}/ev.txt"
  assert_all_blocked \
    "gh api repos/o/r/pulls/7/reviews -F event=@${TMP_HOME}/ev.txt" \
    "gh api repos/o/r/pulls/7/reviews -f commit_id=abc -F 'event=@${TMP_HOME}/ev.txt'"
}

@test "known-bad: an APPROVE in a JSON file blocks, in any key case" {
  printf '{"event":"APPROVE"}' >"${TMP_HOME}/a.json"
  printf '{"Event":"APPROVE","body":"x"}' >"${TMP_HOME}/b.json"
  printf '{"EVENT":"approve"}' >"${TMP_HOME}/c.json"
  printf '{"body":"x","comments":[],"event":"APPROVE"}' >"${TMP_HOME}/d.json"
  assert_all_blocked \
    "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/a.json" \
    "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/b.json" \
    "gh api repos/o/r/pulls/7/reviews --input ${TMP_HOME}/c.json" \
    "gh api -X POST repos/o/r/pulls/7/reviews --input=${TMP_HOME}/d.json"
}

@test "known-bad: an APPROVE fed through a heredoc blocks" {
  assert_all_blocked \
    "gh api repos/o/r/pulls/7/reviews --input - <<'EOF'
{\"event\":\"APPROVE\"}
EOF" \
    "gh api repos/o/r/pulls/7/reviews --input - <<EOF
{\"body\":\"x\"}
EOF" \
    "bash <<'EOF'
gh api repos/o/r/pulls/7/reviews -f event=APPROVE
EOF" \
    "cat <<'EOF' | bash
gh api repos/o/r/pulls/7/reviews -f event=APPROVE
EOF" \
    "cat > /x/a.sh <<'EOF'
gh api repos/o/r/pulls/7/reviews -f event=APPROVE
EOF
bash /x/a.sh"
}

@test "known-bad: an APPROVE split across segments blocks" {
  local r="gh api repos/o/r/pulls/7/reviews" w="gh api repos/o/r/pulls/7/reviews -f event=APPROVE"
  assert_all_blocked \
    "${r}; ${w}" \
    "${r} && ${w}" \
    "${r} || ${w}" \
    "${r} | ${w}" \
    "${r} & ${w}" \
    "${r}
${w}" \
    "${w}; ${r}" \
    "tail -f /x/log; ${w}" \
    "${r} |& ${w}"
}

@test "known-bad: an APPROVE in a substitution, eval or other shell blocks" {
  local w="gh api repos/o/r/pulls/7/reviews -f event=APPROVE"
  assert_all_blocked \
    "x=\$(${w})" \
    "echo \$(${w})" \
    "x=\`${w}\`" \
    "gh api repos/o/r/pulls/7/reviews --jq \"\$(${w})\"" \
    "bash -c '${w}'" \
    "sh -c \"${w}\"" \
    "eval '${w}'" \
    "echo '${w}' | bash" \
    "env ${w}" \
    "(${w})" \
    "{ ${w}; }" \
    "if true; then ${w}; fi"
}

@test "known-bad: splitter traps around a read still block" {
  local e="repos/o/r/pulls/7/reviews"
  assert_all_blocked \
    "gh api ${e} \\
-f event=APPROVE" \
    "gh api ${e} --jq '.[]; ' -f event=APPROVE" \
    "gh api ${e} --jq '.[]; -f event=APPROVE" \
    "gh api ${e} --jq \".[]; \" -f event=APPROVE" \
    "A='-f event=APPROVE'; gh api ${e} \$A" \
    "n='7/reviews -f event=APPROVE x'; gh api repos/o/r/pulls/\$n/reviews" \
    "u=${e}; gh api \$u -f event=APPROVE" \
    "gh api ${e} \$'-f' event=APPROVE" \
    "gh api ${e} # '
-f event=APPROVE'" \
    "gh api ${e} --input /x/a.json" \
    "gh api ${e} 2>&1 -f event=APPROVE" \
    "gh api \"repos/o/r/pulls/7/rev\"\"iews\" -f event=APPROVE" \
    "gh api repos/o/r/pulls/7/rev''iews -F event=@/x/ev" \
    "gh api repos/o/r/pulls/7/rev\\iews -f body=x -f event=COMMENT" \
    "gh api repos/o/r/pulls/7/rev\$'i'ews -f event=APPROVE"
}

@test "known-bad: a command too long to split still gets the whole-command checks" {
  local pad
  pad="$(printf '%17000s' '' | tr ' ' x)"
  assert_all_blocked \
    "echo ${pad}; gh api repos/o/r/pulls/7/reviews -f event=APPROVE" \
    "echo ${pad}; tail -f /x/log; gh api repos/o/r/pulls/7/reviews"
}

@test "known-bad: submitting a pending review blocks in any form" {
  printf '{"body":"x"}' >"${TMP_HOME}/r.json"
  assert_all_blocked \
    "gh api -X POST repos/o/r/pulls/7/reviews/99/events -f event=APPROVE" \
    "gh api repos/o/r/pulls/7/reviews/99/events -f event=COMMENT" \
    "gh api repos/o/r/pulls/7/reviews/99/events --input ${TMP_HOME}/r.json" \
    "gh api repos/o/r/pulls/7/reviews/99/events -F 'comments[][body]=@/x/c.txt'" \
    "gh api -X PUT repos/o/r/pulls/7/reviews/99 -f body=x" \
    "gh api -X PUT repos/o/r/pulls/7/reviews -f commit_id=abc"
}

@test "known-bad: gh pr review --approve blocks in a chain" {
  assert_all_blocked \
    "gh api repos/o/r/pulls/7/reviews; gh pr review 7 --approve" \
    "gh pr review 7 --approve && gh api repos/o/r/pulls/7/reviews" \
    "gh pr review 7 -a" \
    "gh pr review 7 --approve=true"
}

@test "known-bad: curl to the reviews endpoint with an APPROVE body blocks" {
  assert_all_blocked \
    "curl -X POST -d '{\"event\":\"APPROVE\"}' https://api.github.com/repos/o/r/pulls/7/reviews" \
    "curl --json '{\"event\":\"APPROVE\"}' https://api.github.com/repos/o/r/pulls/7/reviews"
}

# --- blocked: GraphQL --------------------------------------------------------

@test "blocks addPullRequestReview" {
  run run_hook 'gh api graphql -f query="mutation { addPullRequestReview(input:{pullRequestId:\"X\", event:APPROVE}) { clientMutationId } }"'
  [ "${status}" -eq 2 ]
}

@test "blocks submitPullRequestReview" {
  run run_hook 'gh api graphql -f query="mutation { submitPullRequestReview(input:{pullRequestReviewId:\"X\", event:APPROVE}) { clientMutationId } }"'
  [ "${status}" -eq 2 ]
}

@test "blocks a GraphQL query read from a file" {
  run run_hook 'gh api graphql -F query=@q.graphql'
  [ "${status}" -eq 2 ]
}

# --- allowed -----------------------------------------------------------------

@test "allows gh pr review --comment" {
  run run_hook 'gh pr review 145 --comment -b "see the note"'
  [ "${status}" -eq 0 ]
}

@test "allows gh pr review --request-changes" {
  run run_hook 'gh pr review 145 --request-changes --body "fix"'
  [ "${status}" -eq 0 ]
}

@test "allows reading reviews" {
  run run_hook "gh api --paginate repos/o/r/pulls/7/reviews?per_page=100 --jq '.[].state'"
  [ "${status}" -eq 0 ]
}

@test "allows reading reviews with -X GET" {
  run run_hook 'gh api -X GET repos/o/r/pulls/7/reviews'
  [ "${status}" -eq 0 ]
  run run_hook 'gh api --method=GET repos/o/r/pulls/7/reviews'
  [ "${status}" -eq 0 ]
}

@test "known-bad: -X GET does not hide a field write" {
  run run_hook 'gh api -X GET repos/o/r/pulls/7/reviews -f body=x'
  [ "${status}" -eq 2 ]
}

@test "known-bad: -X PUT on a review still blocks" {
  run run_hook 'gh api -X PUT repos/o/r/pulls/7/reviews/99'
  [ "${status}" -eq 2 ]
}

@test "allows gh pr view and gh pr merge" {
  run run_hook 'gh pr view 145 --json reviewDecision && gh pr merge 145 --squash --delete-branch'
  [ "${status}" -eq 0 ]
}

@test "allows an inline GraphQL read" {
  run run_hook 'gh api graphql -f query="{ repository(owner:\"o\", name:\"r\") { pullRequest(number:7) { reviewDecision } } }"'
  [ "${status}" -eq 0 ]
}

@test "allows addPullRequestReviewThread-free text that mentions approve" {
  run run_hook 'git commit -m "docs: say who can approve"'
  [ "${status}" -eq 0 ]
}

@test "known-bad: unparseable hook input blocks, it does not fail open" {
  run bash -c 'printf "not json" | bash "$1"' _ "${HOOK}"
  [ "${status}" -eq 2 ]
}

@test "allows an empty command" {
  run run_hook ''
  [ "${status}" -eq 0 ]
}
