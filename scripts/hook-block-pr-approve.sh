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

# Early allow (#858, #930): the WHOLE command is exact read shapes, or one pending-review DELETE.

# Words in AW, kinds in AK: 0 bare, 1 quoted, 2 `;` or `&&`, 3 a 2>/dev/null or 2>&1. Other bytes fail.
allow_tokenize() {
  local s="$1" n i=0 c word="" inword=0 rest span
  n=${#s}
  AW=()
  AK=()
  while ((i < n)); do
    c="${s:i:1}"
    rest="${s:i}"
    if [[ "${c}" == " " || "${c}" == ";" ]]; then
      if ((inword)); then
        AW+=("${word}")
        AK+=(0)
        word="" inword=0
      fi
      if [[ "${c}" == ";" ]]; then
        AW+=(";")
        AK+=(2)
      fi
    elif ((inword)) && [[ "${c}" == [A-Za-z0-9_./:=@,+-] ]]; then
      word+="${c}"
    elif ((inword)); then
      return 1
    elif [[ "${c}" == "'" ]]; then
      rest="${s:i+1}"
      [[ "${rest}" == *"'"* ]] || return 1
      span="${rest%%"'"*}"
      i=$((i + ${#span} + 2))
      [[ "${s:i:1}" == "" || "${s:i:1}" == " " || "${s:i:1}" == ";" ]] || return 1
      AW+=("${span}")
      AK+=(1)
      continue
    elif [[ "${rest}" == "&& "* ]]; then
      AW+=("&&")
      AK+=(2)
      i=$((i + 1))
    elif [[ "${rest}" =~ ^(2\>/dev/null|2\>\&1)($|[ \;]) ]]; then
      AW+=("${BASH_REMATCH[1]}")
      AK+=(3)
      i=$((i + ${#BASH_REMATCH[1]} - 1))
    elif [[ "${c}" == [A-Za-z0-9_./:=@,+-] ]]; then
      word="${c}" inword=1
    else
      return 1
    fi
    i=$((i + 1))
  done
  if ((inword)); then
    AW+=("${word}")
    AK+=(0)
  fi
  return 0
}

# Owner and repo from [A-Za-z0-9_.-], but never only dots: `.` or `..` would change the path.
AL_OR='([A-Za-z0-9_.-]*[A-Za-z0-9_-][A-Za-z0-9_.-]*)'
AL_REVIEWS="^/?repos/${AL_OR}/${AL_OR}/pulls/[0-9]+/reviews"

# A --jq/-q filter: any single-quoted text, or a bare word that is not a flag.
al_filter_ok() {
  (($2 == 1)) && return 0
  (($2 == 0)) && [[ "$1" != -* && -n "$1" ]] && return 0
  return 1
}

# One simple command in SW/SK (no separators, no redirection): 0 only for an allowlisted read shape.
al_read_segment() {
  local i=2 n=${#SW[@]} eps=0 k
  [[ "${SW[0]:-}" == "gh" ]] && ((SK[0] == 0)) || return 1
  if [[ "${SW[1]:-}" == "api" ]] && ((SK[1] == 0)); then
    if [[ "${SW[2]:-}" == "user" ]] && ((SK[2] == 0)); then
      ((n == 3)) && return 0
      ((n == 5)) && [[ "${SW[3]}" == "--jq" || "${SW[3]}" == "-q" ]] && ((SK[3] == 0)) && al_filter_ok "${SW[4]}" "${SK[4]}" && return 0
      return 1
    fi
    while ((i < n)); do
      k="${SK[i]}"
      case "${SW[i]}" in
        --paginate | --slurp) ((k == 0)) || return 1 ;;
        --jq | -q)
          ((k == 0 && i + 1 < n)) || return 1
          i=$((i + 1))
          al_filter_ok "${SW[i]}" "${SK[i]}" || return 1
          ;;
        -H)
          ((k == 0 && i + 1 < n)) || return 1
          i=$((i + 1))
          [[ "${SW[i]}" =~ ^(Accept:\ ?application/[A-Za-z0-9.+-]+|X-GitHub-Api-Version:\ ?[0-9]{4}-[0-9]{2}-[0-9]{2})$ ]] || return 1
          ;;
        -X | --method)
          ((k == 0 && i + 1 < n)) || return 1
          i=$((i + 1))
          [[ "${SW[i]}" == "GET" ]] && ((SK[i] == 0)) || return 1
          ;;
        *)
          ((k == 0)) || return 1
          [[ "${SW[i]}" =~ ${AL_REVIEWS}(/[0-9]+(/comments)?)?$ ]] || return 1
          eps=$((eps + 1))
          ;;
      esac
      i=$((i + 1))
    done
    ((eps == 1)) && return 0
    return 1
  fi
  [[ "${SW[1]:-}" == "pr" && ("${SW[2]:-}" == "view" || "${SW[2]:-}" == "checks") ]] || return 1
  [[ "${SW[3]:-}" =~ ^[0-9]+$ ]] || return 1
  local verb="${SW[2]}" json=0 repo=0 jqf=0
  for ((k = 1; k < 4; k++)); do ((SK[k] == 0)) || return 1; done
  i=4
  while ((i < n)); do
    ((SK[i] == 0 && i + 1 < n)) || return 1
    case "${SW[i]}" in
      -R | --repo)
        [[ "${SW[i + 1]}" =~ ^${AL_OR}/${AL_OR}$ ]] && ((SK[i + 1] == 0 && repo == 0)) || return 1
        repo=1
        ;;
      --json)
        [[ "${verb}" == "view" && "${SW[i + 1]}" =~ ^[A-Za-z][A-Za-z0-9,]*$ ]] && ((SK[i + 1] == 0 && json == 0)) || return 1
        json=1
        ;;
      --jq | -q)
        [[ "${verb}" == "view" ]] && ((jqf == 0)) && al_filter_ok "${SW[i + 1]}" "${SK[i + 1]}" || return 1
        jqf=1
        ;;
      *) return 1 ;;
    esac
    i=$((i + 2))
  done
  [[ "${verb}" == "checks" ]] && return 0
  ((json == 1)) && return 0
  return 1
}

# 0 only if the whole command is allowlisted. Every other path returns 1, and main's checks then decide.
is_allowlisted() {
  local LC_ALL=C t k
  ((${#cmd} <= 4000)) || return 1
  # Printable ASCII only: no newline, tab, control or non-ASCII byte. The tokenizer limits the rest.
  [[ "${cmd}" != *[^\ -~]* ]] || return 1
  allow_tokenize "${cmd}" || return 1
  ((${#AW[@]} > 0)) || return 1
  # The DELETE of a pending review: exactly these five bare words, nothing else in the command.
  if [[ "${AW[2]:-}" == "-X" || "${AW[2]:-}" == "--method" ]] && [[ "${AW[3]:-}" == "DELETE" ]]; then
    ((${#AW[@]} == 5)) && [[ "${AK[*]}" == "0 0 0 0 0" && "${AW[0]} ${AW[1]}" == "gh api" ]] || return 1
    [[ "${AW[4]}" =~ ${AL_REVIEWS}/[0-9]+$ ]] && return 0
    return 1
  fi
  SW=()
  SK=()
  for ((t = 0; t <= ${#AW[@]}; t++)); do
    if ((t < ${#AW[@]})) && ((AK[t] != 2)); then
      SW+=("${AW[t]}")
      SK+=("${AK[t]}")
      continue
    fi
    # A redirection only as the last word of a simple command.
    if ((${#SK[@]} > 0)) && ((SK[${#SK[@]} - 1] == 3)); then
      unset 'SW[${#SW[@]}-1]' 'SK[${#SK[@]}-1]'
    fi
    ((${#SW[@]} > 0)) || return 1
    for k in "${SK[@]}"; do ((k != 3)) || return 1; done
    al_read_segment || return 1
    SW=()
    SK=()
  done
  return 0
}

# A subshell: an unset-variable error inside exits it non-zero, so it falls through to main's checks.
if (is_allowlisted); then exit 0; fi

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
    is_pending_review_create || block "a write to a pull request reviews endpoint; a pending review goes in --input <absolute JSON path>, no event"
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
