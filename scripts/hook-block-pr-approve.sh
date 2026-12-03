#!/usr/bin/env bash
# Hook: block an agent from approving a PR. Under the "review" policy, Andrew's approval is the merge lock.

# Not covered: commands built from variables, eval or script files (#658), and browser clicks as Andrew.

set -euo pipefail

cmd=""
block() {
  printf '%s BLOCKED PR APPROVE: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ || true)" "${cmd}" >>"${HOME}/.claude/blocked-commands.log" || true
  printf '🛑 BLOCKED: approving a pull request is a human-only action (%s).\n' "$1" >&2
  printf '\n' >&2
  printf "Andrew's GitHub approval is the merge lock on review-policy repos, so an agent never approves.\n" >&2
  printf 'Ask Andrew to review the PR in GitHub, then run gh pr merge <N> --squash --delete-branch and report its result as is.\n' >&2
  exit 2
}

# Exit 1 would be a non-blocking error, so input this hook cannot parse blocks.
input=$(cat) || block "unreadable hook input"
cmd=$(printf '%s\n' "${input}" | jq -r '.tool_input.command // empty' 2>/dev/null) || block "unparseable hook input"
[[ -n "${cmd}" ]] || exit 0

# Words in TOK_W; TOK_K: 0 plain, 1 single-quoted, 2 a spaced &&. Anything else fails.
tokenize() {
  local s="$1" n i=0 c word="" kind=0 inword=0 rest span
  n=${#s}
  TOK_W=()
  TOK_K=()
  while ((i < n)); do
    c="${s:i:1}"
    if [[ "${c}" == " " ]]; then
      if ((inword)); then
        TOK_W+=("${word}")
        TOK_K+=("${kind}")
        word="" kind=0 inword=0
      fi
    elif [[ "${c}" == "'" ]]; then
      rest="${s:i+1}"
      [[ "${rest}" == *"'"* ]] || return 1
      span="${rest%%"'"*}"
      [[ "${span}" != *$'\n'* ]] || return 1
      word+="${span}" kind=1 inword=1
      i=$((i + ${#span} + 1))
    elif [[ "${c}" == "&" ]]; then
      ((inword == 0)) && [[ "${s:i+1:1}" == "&" && "${s:i+2:1}" == " " ]] || return 1
      TOK_W+=("&&")
      TOK_K+=(2)
      i=$((i + 1))
    elif [[ "${c}" =~ ^[[:alnum:]_./:=@,+-]$ ]]; then
      word+="${c}" inword=1
    else
      return 1
    fi
    i=$((i + 1))
  done
  if ((inword)); then
    TOK_W+=("${word}")
    TOK_K+=("${kind}")
  fi
  return 0
}

# Words of one && segment, for the checks below: SEG_W and SEG_K.
SEG_W=()
SEG_K=()

# A quoted word is allowed only as a --jq value: the word after --jq/-q, or --jq=<quoted>.
quote_ok() {
  local i="$1"
  ((SEG_K[i] != 1)) && return 0
  [[ "${SEG_W[i]}" == --jq=* ]] && return 0
  ((i > 0)) && [[ "${SEG_W[i - 1]}" == "--jq" || "${SEG_W[i - 1]}" == "-q" ]] && ((SEG_K[i - 1] == 0))
}

# 0 if the segment is `gh api user`, with an optional --jq: an identity check agents run first.
is_identity_check() {
  local i=0 k
  for k in "${!SEG_W[@]}"; do quote_ok "${k}" || return 1; done
  [[ "${SEG_W[i]:-}" == "command" ]] && i=$((i + 1))
  [[ "${SEG_W[i]:-}" =~ ^(/opt/homebrew/bin/|/usr/local/bin/)?gh$ && "${SEG_W[i + 1]:-}" == "api" && "${SEG_W[i + 2]:-}" == "user" ]] || return 1
  i=$((i + 3))
  case "$((${#SEG_W[@]} - i))" in
    0) return 0 ;;
    1) [[ "${SEG_W[i]}" == --jq=* ]] ;;
    2) [[ "${SEG_W[i]}" == "--jq" || "${SEG_W[i]}" == "-q" ]] ;;
    *) return 1 ;;
  esac
}

# 0 if cmd is one pending review create, with only identity checks chained by && beside it.
is_pending_review_create() {
  local t creates=0
  tokenize "${cmd}" || return 1
  SEG_W=()
  SEG_K=()
  for ((t = 0; t <= ${#TOK_W[@]}; t++)); do
    if ((t < ${#TOK_W[@]})) && ((TOK_K[t] != 2)); then
      SEG_W+=("${TOK_W[t]}")
      SEG_K+=("${TOK_K[t]}")
      continue
    fi
    ((${#SEG_W[@]} > 0)) || return 1
    if is_pending_review_segment; then
      creates=$((creates + 1))
    else
      is_identity_check || return 1
    fi
    SEG_W=()
    SEG_K=()
  done
  ((creates == 1))
}

# One plain `gh api` review create from a JSON file with no event: it stays PENDING, approving nothing.
is_pending_review_segment() {
  local words word path="" endpoints=0 inputs=0 i k
  for k in "${!SEG_W[@]}"; do quote_ok "${k}" || return 1; done
  words=("${SEG_W[@]}")
  i=0
  [[ "${words[i]:-}" == "command" ]] && i=$((i + 1))
  [[ "${words[i]:-}" =~ ^(/opt/homebrew/bin/|/usr/local/bin/)?gh$ && "${words[i + 1]:-}" == "api" ]] || return 1
  i=$((i + 2))
  while ((i < ${#words[@]})); do
    word="${words[i]}"
    case "${word}" in
      --input)
        i=$((i + 1))
        path="${words[i]:-}"
        inputs=$((inputs + 1))
        ;;
      --input=*)
        path="${word#--input=}"
        inputs=$((inputs + 1))
        ;;
      -X | --method)
        i=$((i + 1))
        [[ "${words[i]:-}" == "POST" ]] || return 1
        ;;
      -XPOST | --method=POST | --silent | --include | -i | --verbose) ;;
      --jq | -q) i=$((i + 1)) ;;
      --jq=*) ;;
      *)
        [[ "${word}" =~ ^/?repos/[^/]+/[^/]+/pulls/[0-9]+/reviews$ ]] || return 1
        endpoints=$((endpoints + 1))
        ;;
    esac
    i=$((i + 1))
  done
  ((endpoints == 1 && inputs == 1)) || return 1
  # Absolute only: the hook cannot know the shell's working directory.
  [[ "${path}" == /* && -f "${path}" ]] || return 1
  # Exactly one JSON document, so a second document cannot carry an event.
  jq -se 'length == 1 and (.[0] | type == "object" and (has("event") | not))' "${path}" >/dev/null 2>&1
}

# 1. gh pr review with --approve, -a, or a short-flag cluster holding a.
if grep -qE '(^|[^[:alnum:]_-])pr[[:space:]]+review([[:space:]]|$)' <<<"${cmd}"; then
  if grep -qE '(^|[[:space:]])(--approve(=|[[:space:]]|$)|-[[:alpha:]]*a[[:alpha:]]*([[:space:]]|=|$))' <<<"${cmd}"; then
    block "gh pr review --approve"
  fi
fi

# 2. A REST reviews endpoint, from any program: APPROVE, or any write whose event this hook cannot see.
# A pending review (no event, read from a file this hook checks) is allowed.
if grep -qE 'pulls/[^/[:space:]]+/reviews' <<<"${cmd}"; then
  # APPROVED is a review state that a read filters on; the API accepts no such event.
  if grep -qiE 'approve([^d]|$)' <<<"${cmd}"; then
    block "a review event of APPROVE"
  fi
  # A read may name GET; drop that before looking for a write.
  rest=$(printf '%s\n' "${cmd}" | sed -E 's/(^|[[:space:]])(-X|--method|--request)([[:space:]]+|=)GET([[:space:]]|$)/\1\4/g; s/(^|[[:space:]])-XGET([[:space:]]|$)/\1\2/g')
  # Strip gh's --json field list, a read; curl's --json body stays a write. Twice for adjacent flags.
  json_fields='s/(^|[[:space:]])--json([[:space:]]+|=)[[:alpha:]][[:alnum:]_,]*([[:space:]]|$)/\1\3/g'
  if ! grep -qE '(^|[^[:alnum:]_-])curl([[:space:]]|$)' <<<"${cmd}"; then
    rest=$(printf '%s\n' "${rest}" | sed -E "${json_fields}" | sed -E "${json_fields}")
  fi
  if grep -qE '(^|[[:space:]])(-[fFdX]|--(field|raw-field|input|method|data|data-raw|data-binary|json|request)([[:space:]]|=|$))|(^|[[:space:]])-[fFdX][^[:space:]]' <<<"${rest}"; then
    is_pending_review_create || block "a write to a pull request reviews endpoint"
  fi
fi

# 3. GraphQL review mutations, and a GraphQL query read from a file this hook cannot see.
if grep -qiE 'addPullRequestReview([^[:alnum:]]|$)|submitPullRequestReview' <<<"${cmd}"; then
  block "a GraphQL review mutation"
fi
if grep -qE '(^|[^[:alnum:]_-])api[[:space:]]+graphql([[:space:]]|$)' <<<"${cmd}"; then
  if grep -qE '(^|[[:space:]])--input([[:space:]]|=|$)|query=@' <<<"${cmd}"; then
    block "a GraphQL query read from a file"
  fi
fi

exit 0
