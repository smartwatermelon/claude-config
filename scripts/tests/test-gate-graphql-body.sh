#!/usr/bin/env bash
# Tests _verify_gql_body in hook-block-personify.sh. HOOK may name another copy.

set -uo pipefail
unset CDPATH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="${HOOK:-$(cd "${HERE}/.." && pwd)/hook-block-personify.sh}"
TMP="$(mktemp -d)" || exit 1
TMP="$(cd "${TMP}" && pwd -P)" || exit 1
# Never let the trap delete anything but a fresh mktemp dir.
[[ -n "${TMP}" && "${TMP}" == */tmp.* ]] || { echo "bad temp dir: '${TMP}'" >&2; exit 1; }
trap 'rm -rf "${TMP}"' EXIT

export HOME="${TMP}/home"
mkdir -p "${HOME}"
export CLAUDE_CONFIG_DIR="${HOME}/.claude"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_CEILING_DIRECTORIES="${TMP}"
export XDG_CONFIG_HOME="${TMP}/xdg"
export GH_WRAPPER_LIB="${TMP}/no-wrapper.sh"
export GATE_REVIEW_DIR="${TMP}/gate"
export GATE_GH="${HERE}/fixtures/gh-fork-stub.sh"
export COPY_PATHS_FILE="${HERE}/fixtures/copy-paths-none.conf"
export GATE_LINT_VALE="${HERE}/fixtures/vale-stub.sh"
export GATE_RULES_FILE="${TMP}/rules.conf"
printf 'owner=twistedmelonman exempt\n* review\n' >"${GATE_RULES_FILE}"
# shellcheck source=/dev/null
source "${HERE}/fixtures/stub-personify.sh"
_stub_personify "${CLAUDE_CONFIG_DIR}" "${TMP}/personify"
# A length checker that logs each --kind and fails the one named in fail-kind, to see which caps are checked.
KIND_LOG="${TMP}/kinds.log"
FAIL_KIND="${TMP}/fail-kind"
: >"${FAIL_KIND}"
cat >"${TMP}/personify/scripts/length_check.py" <<EOF
import sys
k = sys.argv[sys.argv.index("--kind") + 1]
open("${KIND_LOG}", "a").write(k + "\n")
if k == open("${FAIL_KIND}").read().strip():
    print(k + ": 99 over by 1")
    sys.exit(1)
EOF
_kinds() { sort -u "${KIND_LOG}" 2>/dev/null | paste -sd ' ' -; }
mkdir -p "${GATE_REVIEW_DIR}/pending" "${GATE_REVIEW_DIR}/approved/k1"

pass=0
fail=0
_ok() {
  echo "  PASS  $1"
  pass=$((pass + 1))
}
_no() {
  echo "  FAIL  $1"
  fail=$((fail + 1))
}

_mkrepo() {
  mkdir -p "$1"
  git -C "$1" init -q
  git -C "$1" remote add origin "https://github.com/$2.git"
}
REVIEW="${TMP}/review"
EXEMPT="${TMP}/exempt"
_mkrepo "${REVIEW}" beacon-biosignals/x
_mkrepo "${EXEMPT}" twistedmelonman/y

CLEAN="${TMP}/clean.md"
printf 'Adds the thing. Tests cover it.\n' >"${CLEAN}"
OTHER="${TMP}/other.md"
printf 'A second note, never approved.\n' >"${OTHER}"
_approve() { cp "$1" "${GATE_REVIEW_DIR}/approved/k1/${1##*/}"; }
_unapprove() { rm -f "${GATE_REVIEW_DIR}/approved/k1/"*; }

_case() {
  local label="$1" wrc="$2" wsub="$3" json err rc
  json="$(jq -n --arg c "$5" --arg d "$4" '{tool_input:{command:$c},cwd:$d}')"
  err="$(printf '%s' "${json}" | "${HOOK}" 2>&1 >/dev/null)"
  rc=$?
  if ((rc == wrc)) && [[ "${err}" == *"${wsub}"* ]]; then
    _ok "${label}"
  else
    _no "${label} (rc=${rc}): ${err}"
  fi
}

# ${S} is a literal $, so each GraphQL $var reaches the hook unexpanded (and shellcheck sees no SC2016).
S=$(printf '\044')
Q_DISC="mutation(${S}id:ID!,${S}body:String!){updateDiscussion(input:{discussionId:${S}id,body:${S}body}){discussion{updatedAt}}}"
Q_ADD="mutation(${S}b: String!) { addComment(input: {subjectId: \"X\", body: ${S}b}) { clientMutationId } }"
Q_LIT='mutation { addComment(input: {subjectId: "X", body: "hi"}) { clientMutationId } }'
Q_BLOCK='mutation { addComment(input: {subjectId: "X", body: """hi"""}) { clientMutationId } }'
Q_DEF="mutation(${S}b: String = \"hi\") { addComment(input: {subjectId: \"X\", body: ${S}b}) { clientMutationId } }"
Q_TWO="mutation(${S}b: String!) { a: addComment(input: {subjectId: \"X\", body: ${S}b}) { clientMutationId }"
Q_TWO+=" c: addComment(input: {subjectId: \"Y\", body: ${S}b}) { clientMutationId } }"
Q_REPLY="mutation(${S}b: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: \"T\", body: ${S}b}) { comment { id } } }"
DISC="gh api graphql -f query='${Q_DISC}' -f id=D_x"
ADD="gh api graphql -f query='${Q_ADD}'"

_unapprove
echo "--- unapproved: blocked from every checkout ---"
_case "updateDiscussion, unapproved, review checkout: blocked" 2 "no visual approval" "${REVIEW}" "${DISC} -F body=@${CLEAN}"
# An exempt checkout must not exempt it: the route is never asked.
_case "updateDiscussion, unapproved, exempt checkout: blocked" 2 "no visual approval" "${EXEMPT}" "${DISC} -F body=@${CLEAN}"
_case "addComment \$b, unapproved, exempt checkout: blocked" 2 "no visual approval" "${EXEMPT}" "${ADD} -F b=@${CLEAN}"

_approve "${CLEAN}"
echo "--- the allowed form, approved ---"
_case "updateDiscussion -F body=@approved, review checkout: passes" 0 "" "${REVIEW}" "${DISC} -F body=@${CLEAN}"
_case "updateDiscussion -F body=@approved, exempt checkout: passes" 0 "" "${EXEMPT}" "${DISC} -F body=@${CLEAN}"
_case "addComment \$b with -F b=@approved, review checkout: passes" 0 "" "${REVIEW}" "${ADD} -F b=@${CLEAN}"
_case "addComment \$b with -F b=@approved, exempt checkout: passes" 0 "" "${EXEMPT}" "${ADD} -F b=@${CLEAN}"
_case "--field b=@approved: passes" 0 "" "${REVIEW}" "${ADD} --field b=@${CLEAN}"
_case "--field=b=@approved: passes" 0 "" "${REVIEW}" "${ADD} --field=b=@${CLEAN}"
_case "-Fb=@approved: passes" 0 "" "${REVIEW}" "${ADD} -Fb=@${CLEAN}"
_case "review-thread reply, approved: passes" 0 "" "${REVIEW}" "gh api graphql -f query='${Q_REPLY}' -F b=@${CLEAN}"
_case "approved body, then an unapproved second call: blocked" 2 "no visual approval" "${REVIEW}" \
  "${ADD} -F b=@${CLEAN} && ${ADD} -F b=@${OTHER}"
# Every endpoint spelling gh accepts is GraphQL, so none can route exempt.
_unapprove
for ep in graphql /graphql https://api.github.com/graphql; do
  _case "endpoint ${ep}, unapproved, exempt checkout: blocked" 2 "no visual approval" "${EXEMPT}" \
    "gh api ${ep} -f query='${Q_ADD}' -F b=@${CLEAN}"
done
_approve "${CLEAN}"
for ep in graphql /graphql https://api.github.com/graphql; do
  _case "endpoint ${ep}, approved: passes" 0 "" "${REVIEW}" "gh api ${ep} -f query='${Q_ADD}' -F b=@${CLEAN}"
done

echo "--- length cap kinds ---"
# _kcase <label> <want kinds> <command>: which kinds the checker was asked for.
_kcase() {
  : >"${KIND_LOG}"
  _case "$1" 0 "" "${REVIEW}" "$3"
  local got
  got="$(_kinds)" || got="(no log)"
  if [[ "${got}" == "$2" ]]; then _ok "$1: kinds '$2'"; else _no "$1: kinds '${got}', want '$2'"; fi
}
_kcase "updateDiscussion" "issue" "${DISC} -F body=@${CLEAN}"
_kcase "addComment" "pr-comment" "${ADD} -F b=@${CLEAN}"
_kcase "addPullRequestReviewThreadReply" "line-comment" "gh api graphql -f query='${Q_REPLY}' -F b=@${CLEAN}"
_kcase "two addComment fields" "pr-comment" "gh api graphql -f query='${Q_TWO}' -F b=@${CLEAN}"
Q_MIX="mutation(${S}b: String!) { addComment(input: {subjectId: \"X\", body: ${S}b}) { clientMutationId }"
Q_MIX+=" r: addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: \"T\", body: ${S}b}) { comment { id } } }"
_kcase "addComment + thread reply: both caps" "line-comment pr-comment" "gh api graphql -f query='${Q_MIX}' -F b=@${CLEAN}"
printf 'line-comment\n' >"${FAIL_KIND}"
_case "over the stricter cap of two fields: blocked" 2 "over its length cap" "${REVIEW}" \
  "gh api graphql -f query='${Q_MIX}' -F b=@${CLEAN}"
_case "same file, addComment alone: passes" 0 "" "${REVIEW}" "${ADD} -F b=@${CLEAN}"
: >"${FAIL_KIND}"

echo "--- forms that cannot be verified: blocked even when approved ---"
_case "-f body=@approved (never reads the file): blocked" 2 "inline text" "${REVIEW}" "${DISC} -f body=@${CLEAN}"
_case "--raw-field b=@approved: blocked" 2 "inline text" "${REVIEW}" "${ADD} --raw-field b=@${CLEAN}"
_case "body:\"literal\": blocked" 2 "not a \$variable" "${REVIEW}" "gh api graphql -f query='${Q_LIT}'"
_case "body:\"\"\"block\"\"\": blocked" 2 "not a \$variable" "${REVIEW}" "gh api graphql -f query='${Q_BLOCK}'"
_case "literal body from an exempt checkout: blocked" 2 "GraphQL mutation" "${EXEMPT}" "gh api graphql -f query='${Q_LIT}'"
_case "body:\$b with -f b='text': blocked" 2 "inline text" "${REVIEW}" "${ADD} -f b='Adds the thing.'"
_case "\$b with a default value: blocked" 2 "default value" "${REVIEW}" "gh api graphql -f query='${Q_DEF}' -F b=@${CLEAN}"
_case "relative path: blocked" 2 "not absolute" "${REVIEW}" "${ADD} -F b=@clean.md"
_case "stdin: blocked" 2 "not absolute" "${REVIEW}" "${ADD} -F b=@-"
_case "/dev/stdin: blocked" 2 "/dev/stdin" "${REVIEW}" "${ADD} -F b=@/dev/stdin"
_case "missing file: blocked" 2 "no such file" "${REVIEW}" "${ADD} -F b=@${TMP}/missing.md"
_case "\$b given twice: blocked" 2 "2 times" "${REVIEW}" "${ADD} -F b=@${CLEAN} -F b=@${CLEAN}"
_case "\$b given twice, -F then -f: blocked" 2 "2 times" "${REVIEW}" "${ADD} -F b=@${CLEAN} -f b=x"
_case "\$b never given: blocked" 2 "0 times" "${REVIEW}" "${ADD}"
_case "\$b again as -F=b=: blocked" 2 "2 times" "${REVIEW}" "${ADD} -F b=@${CLEAN} -F=b=@${OTHER}"
_case "\$b again in a -iF cluster: blocked" 2 "joins short flags" "${REVIEW}" "${ADD} -F b=@${CLEAN} -iF b=@${OTHER}"
_case "second query in a -if cluster: blocked" 2 "joins short flags" "${REVIEW}" \
  "${ADD} -F b=@${CLEAN} -if query='query { viewer { login } }'"
_case "-F=b=@approved alone: passes" 0 "" "${REVIEW}" "${ADD} -F=b=@${CLEAN}"
_case "a field from a variable: blocked" 2 "write every field literally" "${REVIEW}" "${ADD} -F b=@${CLEAN} -f id=\$ID"
_case "query=@file: blocked" 2 "BLOCKED" "${REVIEW}" "gh api graphql -F query=@${TMP}/q.graphql -F b=@${CLEAN} -f x='${Q_ADD}'"
_case "a second operation after the mutation: blocked" 2 "not one plain mutation" "${REVIEW}" \
  "gh api graphql -f query='${Q_ADD} query { viewer { login } }' -F b=@${CLEAN}"
Q_APR="mutation(${S}b: String!) { addPullRequestReview(input: {pullRequestId: \"P\", body: ${S}b}) { clientMutationId } }"
_case "addPullRequestReview, approved: blocked" 2 "Submit review" "${REVIEW}" "gh api graphql -f query='${Q_APR}' -F b=@${CLEAN}"
_case "addPullRequestReview from an exempt checkout: blocked" 2 "Submit review" "${EXEMPT}" \
  "gh api graphql -f query='${Q_APR}' -F b=@${CLEAN}"
# An operation named like the review call must not hide that call.
Q_APR_NAMED="mutation addPullRequestReview(${S}b: String!) { addPullRequestReview(input: {pullRequestId: \"P\", body: ${S}b}) { clientMutationId } }"
_case "operation named addPullRequestReview, same call: blocked" 2 "Submit review" "${EXEMPT}" \
  "gh api graphql -f query='${Q_APR_NAMED}' -F b=@${CLEAN}"
Q_SUB_NOVARS="mutation submitPullRequestReview { submitPullRequestReview(input: {pullRequestReviewId: \"R\", event: COMMENT, body: ${S}b}) { clientMutationId } }"
_case "operation named submitPullRequestReview, no vars: blocked" 2 "BLOCKED" "${EXEMPT}" \
  "gh api graphql -f query='${Q_SUB_NOVARS}' -F b=@${CLEAN}"
_case "multi-line query: blocked" 2 "spans lines" "${REVIEW}" \
  "gh api graphql -F b=@${CLEAN} -f query='mutation(\$b: String!) {
  addComment(input: {subjectId: \"X\", body: \$b}) { clientMutationId }
}'"
_case "query on the line after gh api: blocked" 2 "spans lines" "${REVIEW}" \
  "gh api graphql -F b=@${CLEAN} -f query='
${Q_ADD}'"

echo "--- unchanged ---"
_case "read-only query: passes" 0 "" "${REVIEW}" "gh api graphql -f query='query { viewer { login } }'"
_case "read-only query selecting body: passes" 0 "" "${REVIEW}" \
  "gh api graphql -f query='{ repository(owner:\"o\",name:\"r\") { issue(number:5) { comments(first:5) { nodes { body } } } } }'"
_case "markPullRequestReadyForReview: still blocked" 2 "Ready for review in the GitHub UI" "${EXEMPT}" \
  "gh api graphql -f query='mutation { markPullRequestReadyForReview(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }'"
_case "submitPullRequestReview: still blocked" 2 "Submit review" "${EXEMPT}" \
  "gh api graphql -f query='mutation(\$b: String!) { submitPullRequestReview(input: {pullRequestReviewId: \"X\", event: COMMENT, body: \$b}) { clientMutationId } }' -F b=@${CLEAN}"
J_GQL="${TMP}/gql.json"
jq -n --arg q "${Q_ADD}" '{query: $q, variables: {b: "hi"}}' >"${J_GQL}"
_case "--input with a body: still blocked" 2 "--input" "${REVIEW}" "gh api graphql --input ${J_GQL}"
_case "review ID from \$( ): still blocked" 2 "BLOCKED" "${EXEMPT}" \
  "gh api graphql -f query='mutation(\$b: String!) { addPullRequestReviewComment(input: {pullRequestReviewId: \"'\$(cat id)'\", body: \$b}) { comment { id } } }' -F b=@${CLEAN}"
_unapprove

echo ""
echo "${pass} passed, ${fail} failed"
((fail == 0))
