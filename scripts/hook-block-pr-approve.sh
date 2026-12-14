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
  if [[ "${2:-}" == "pending" ]]; then
    printf '\nA pending review (no event) passes alone, or after gh api user --jq .login &&, in these forms:\n' >&2
    printf '  gh api -X POST repos/<o>/<r>/pulls/<N>/reviews --input <absolute JSON path>  (keys: commit_id, body, comments)\n' >&2
    printf "  gh api -X POST repos/<o>/<r>/pulls/<N>/reviews -f commit_id=<sha> -F 'comments[][body]=@<absolute path>' ...\n" >&2
    printf '  gh api -X DELETE repos/<o>/<r>/pulls/<N>/reviews/<id>\n' >&2
  fi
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

# A quoted word passes only as a --jq value or as the field after -f/-F/--field/--raw-field.
quote_ok() {
  local i="$1"
  ((SEG_K[i] != 1)) && return 0
  [[ "${SEG_W[i]}" == --jq=* ]] && return 0
  ((i > 0)) && ((SEG_K[i - 1] == 0)) || return 1
  case "${SEG_W[i - 1]}" in
    --jq | -q | -f | -F | --field | --raw-field) return 0 ;;
    *) return 1 ;;
  esac
}

# 0 for a field a pending review create may carry. The list is positive: an event key in any case fails.
is_review_field() {
  [[ "$1" == *=* ]] || return 1
  case "${1%%=*}" in
    commit_id | body | 'comments[][path]' | 'comments[][line]' | 'comments[][side]') return 0 ;;
    'comments[][start_line]' | 'comments[][start_side]' | 'comments[][body]') return 0 ;;
    *) return 1 ;;
  esac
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

# 0 if cmd is one pending review create or delete, with only identity checks chained by && beside it.
is_pending_review_write() {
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
    if is_pending_review_segment || is_pending_delete_segment; then
      creates=$((creates + 1))
    else
      is_identity_check || return 1
    fi
    SEG_W=()
    SEG_K=()
  done
  ((creates == 1))
}

# One plain `gh api` review create with no event, from a JSON file or from fields: it stays PENDING.
is_pending_review_segment() {
  local words word path="" endpoints=0 inputs=0 fields=0 i k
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
      -f | -F | --field | --raw-field)
        i=$((i + 1))
        is_review_field "${words[i]:-}" || return 1
        fields=$((fields + 1))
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
  ((endpoints == 1)) || return 1
  ((inputs == 0 && fields > 0)) && return 0
  ((inputs == 1 && fields == 0)) || return 1
  # Absolute only: the hook cannot know the shell's working directory.
  [[ "${path}" == /* && -f "${path}" ]] || return 1
  # Exactly one JSON object holding only the keys a pending review uses, so no key spelling can be an event.
  jq -se 'length == 1 and (.[0] | type == "object" and ((keys - ["body", "comments", "commit_id"]) | length == 0))' \
    "${path}" >/dev/null 2>&1
}

# Exact DELETE of .../reviews/<id>. GitHub deletes only unsubmitted reviews; dismissal (.../dismissals) stays blocked.
is_pending_delete_segment() {
  local word methods=0 endpoints=0 i k
  for k in "${!SEG_K[@]}"; do ((SEG_K[k] == 0)) || return 1; done
  i=0
  [[ "${SEG_W[i]:-}" == "command" ]] && i=$((i + 1))
  [[ "${SEG_W[i]:-}" =~ ^(/opt/homebrew/bin/|/usr/local/bin/)?gh$ && "${SEG_W[i + 1]:-}" == "api" ]] || return 1
  i=$((i + 2))
  while ((i < ${#SEG_W[@]})); do
    word="${SEG_W[i]}"
    case "${word}" in
      -X | --method)
        i=$((i + 1))
        [[ "${SEG_W[i]:-}" == "DELETE" ]] || return 1
        methods=$((methods + 1))
        ;;
      *)
        [[ "${word}" =~ ^/?repos/[^/]+/[^/]+/pulls/[0-9]+/reviews/[0-9]+$ ]] || return 1
        endpoints=$((endpoints + 1))
        ;;
    esac
    i=$((i + 1))
  done
  ((methods == 1 && endpoints == 1))
}

# The text with quotes, backslashes and $ dropped, so "-f" or APP''ROVE reads as bash would pass it.
dequote() {
  printf '%s\n' "${1//[\"\'\\\$]/}"
}

# 0 if the text holds an APPROVE, raw or dequoted. APPROVED is a review state a read filters on.
has_approve() {
  grep -qiE 'approve([^d]|$)' <<<"$1" || grep -qiE 'approve([^d]|$)' < <(dequote "$1")
}

# 0 if the text holds a write flag, raw or dequoted.
has_write_flag() {
  has_write_flag_raw "$1" || has_write_flag_raw "$(dequote "$1")"
}

# 0 if the text holds a write flag. GET and gh's --json field list are reads; curl's --json is a body.
has_write_flag_raw() {
  local rest json_fields='s/(^|[[:space:]])--json([[:space:]]+|=)[[:alpha:]][[:alnum:]_,]*([[:space:]]|$)/\1\3/g'
  rest=$(printf '%s\n' "$1" | sed -E 's/(^|[[:space:]])(-X|--method|--request)([[:space:]]+|=)GET([[:space:]]|$)/\1\4/g; s/(^|[[:space:]])-XGET([[:space:]]|$)/\1\2/g')
  # Twice, for adjacent flags.
  if ! grep -qE '(^|[^[:alnum:]_-])curl([[:space:]]|$)' <<<"$1"; then
    rest=$(printf '%s\n' "${rest}" | sed -E "${json_fields}" | sed -E "${json_fields}")
  fi
  # A flag right after = sits in a variable (A=-f) that a later $A splits into the call.
  grep -qE '(^|[[:space:]=])(-[fFdX]|--(field|raw-field|input|method|data|data-raw|data-binary|json|request)([[:space:]]|=|$))|(^|[[:space:]=])-[fFdX][^[:space:]]' <<<"${rest}"
}

# 0 if the raw command may run code this hook cannot read. Piped input may reach only a known filter.
runs_hidden_code() {
  local t line part w i k cmdw awk sed grp='[()!`]' sep='[;&|]'
  local -a words parts
  # ANSI-C quoting can spell any word ($'\x62ash'); this hook does not decode it.
  [[ "$1" == *"\$'"* ]] && return 0
  # Pass 1, quotes dropped and $ kept: any word that runs code, in any segment.
  t="${1//[\"\'\\]/}"
  while IFS= read -r part; do
    read -ra words <<<"${part//${grp}/ }"
    awk=0 sed=0 cmdw=""
    for ((i = 0; i < ${#words[@]}; i += 1)); do
      w="${words[i]}"
      if [[ -z "${cmdw}" ]] && ! is_prefix_word "${w}"; then
        cmdw="${w}"
        [[ "${w}" == \$* || "${w##*/}" == "." ]] && return 0
      fi
      is_runner "${w}" && return 0
      case "${w##*/}" in
        parallel | watch | expect | busybox | -exec | -execdir | -ok | -okdir | --compress-program*) return 0 ;;
        awk | gawk | mawk | nawk) awk=1 ;;
        sed | gsed) sed=1 ;;
        xargs) xargs_runs_code "${words[@]:i+1}" && return 0 ;;
        *) ;;
      esac
    done
    ((awk)) && [[ "${part}" == *system* ]] && return 0
    # GNU sed runs the pattern space as a command with e (1e, 1!e, {e}, or the s///e flag).
    if ((sed)) && grep -qE '(^|[[:space:];0-9$,!{])e([[:space:];}]|$)|/[gpIiMm0-9]*e[gpIiMm0-9]*([[:space:];}]|$)' <<<"${part}"; then
      return 0
    fi
  done <<<"${t//${sep}/$'\n'}"
  # Pass 2, quoted spans removed: a command after a pipe must be a known filter. An empty one fails closed.
  t="$(printf '%s\n' "$1" | sed -E "s/\\\\.//g; s/'[^']*'//g; s/\"[^\"]*\"//g")"
  t="${t//||/;}"
  t="${t//|&/|}"
  t="${t//[&]/;}"
  while IFS= read -r line; do
    IFS='|' read -ra parts <<<"${line}"
    for ((k = 1; k < ${#parts[@]}; k += 1)); do
      read -ra words <<<"${parts[k]//${grp}/ }"
      cmdw=""
      for w in "${words[@]}"; do
        is_prefix_word "${w}" || {
          cmdw="${w}"
          break
        }
      done
      is_filter "${cmdw}" || return 0
    done
  done <<<"${t//;/$'\n'}"
  return 1
}

# 0 for a word that comes before the command word: a keyword, a wrapper, its option, or VAR=value.
is_prefix_word() {
  case "$1" in
    if | then | do | else | elif | while | until | '{' | '}' | time | command | exec | env | sudo | nohup | nice | timeout) return 0 ;;
    -* | [0-9]* | [A-Za-z_]*=*) return 0 ;;
    *) return 1 ;;
  esac
}

# 0 for a command that only filters or prints what it reads from a pipe, never runs it.
is_filter() {
  case "${1##*/}" in
    jq | grep | egrep | fgrep | head | tail | sort | uniq | wc | cut | tr | cat | column | fold | nl | tee) return 0 ;;
    sed | gsed | awk | gawk | mawk | nawk | xargs | read | base64 | diff | comm | paste | fmt | rev | tac) return 0 ;;
    od | xxd | hexdump | iconv | shasum | sha256sum | md5 | md5sum | printf | echo | true | less | more) return 0 ;;
    *) return 1 ;;
  esac
}

# 0 if word $1 names a shell or interpreter, versioned names included (bash5, python3.12, tcsh).
is_runner() {
  case "${1##*/}" in
    bash* | zsh* | ksh* | mksh* | dash* | fish* | csh* | tcsh* | ash* | pwsh* | sh | sh[0-9]*) return 0 ;;
    eval | source | osascript | node* | perl* | ruby* | python* | php* | lua* | tclsh* | wish* | deno | bun) return 0 ;;
    *) return 1 ;;
  esac
}

# 0 unless the words after xargs run nothing (xargs then echoes) or one of a few printers.
xargs_runs_code() {
  while (($# > 0)); do
    case "$1" in
      -I | -L | -n | -P | -d | -E | -s | -a) shift 2 ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  (($# == 0)) && return 1
  case "${1##*/}" in
    printf | echo | cat | grep | head | tail | wc | ls | basename | dirname) return 1 ;;
    *) return 0 ;;
  esac
}

# Reads (#858): 0 if every segment naming a reviews endpoint is a plain gh api GET. Doubt returns 1.

# Segment state from reads_only: words RW, RB 1 for an unsafe word, raw text RRAW, RHD 1 for a heredoc.

# 0 if the segment names no reviews endpoint, or is a plain gh api GET with known read flags.
read_segment_ok() {
  local flat="${RRAW//[\"\'\\]/}" i=0 w pos=0 re='pulls/[^/[:space:]]+/reviews'
  # A shell, interpreter or runner may run text this check cannot see: the whole-command checks decide.
  [[ "${RW[0]:-}" == "." ]] && return 1
  for w in "${RW[@]}"; do
    is_runner "${w}" && return 1
    case "${w##*/}" in
      exec | xargs | env | sudo | nohup | timeout | nice | time) return 1 ;;
      *) ;;
    esac
  done
  if [[ ! "${flat}" =~ ${re} ]]; then
    # A command that cannot print or send text passes, with no here-string or redirect. Others get the old checks.
    for w in "${!RW[@]}"; do
      ((RB[w] == 0)) && [[ "${RW[w]}" != *[\<\>\&]* ]] || { ! has_approve "${RRAW}" && ! has_write_flag "${RRAW}"; return; }
    done
    case "${RW[0]:-}" in
      cat | head | tail | grep | egrep | fgrep | wc | uniq | cut | ls | cd | cmp | true | pwd) return 0 ;;
      *) ! has_approve "${RRAW}" && ! has_write_flag "${RRAW}" ;;
    esac
    return
  fi
  ((RHD == 0)) || return 1
  for w in "${RB[@]}"; do ((w == 0)) || return 1; done
  [[ "${RW[i]:-}" == "command" ]] && i=$((i + 1))
  [[ "${RW[i]:-}" =~ ^(/opt/homebrew/bin/|/usr/local/bin/)?gh$ && "${RW[i + 1]:-}" == "api" ]] || return 1
  i=$((i + 2))
  while ((i < ${#RW[@]})); do
    w="${RW[i]}"
    case "${w}" in
      --paginate | --slurp | --silent | --include | -i | --verbose | -XGET | --method=GET) ;;
      --jq=* | --template=* | --cache=*) ;;
      --jq | -q | --template | -t | --cache)
        i=$((i + 1))
        ((i < ${#RW[@]})) || return 1
        ;;
      -X | --method)
        i=$((i + 1))
        [[ "${RW[i]:-}" == "GET" ]] || return 1
        ;;
      -*) return 1 ;;
      *)
        # Output to /dev/null or a descriptor; any other word is the endpoint.
        [[ "${w}" =~ ^[0-9]?\>\>?(/dev/null|\&[0-9])$ ]] || pos=$((pos + 1))
        ;;
    esac
    i=$((i + 1))
  done
  ((pos == 1))
}

# Ends the word being built in reads_only.
end_word() {
  if ((inword)); then
    RW+=("${word}")
    RB+=("${bad}")
  fi
  word="" inword=0 bad=0
}

# Segments checked so far, heredoc bodies included. Each costs ~30 ms of subprocesses, so past 50 the
# whole-command checks decide instead.
READS_SEGS=0

# Ends the segment that runs up to index $1 of s, and checks it.
end_seg() {
  end_word
  READS_SEGS=$((READS_SEGS + 1))
  ((READS_SEGS <= 50)) || return 1
  RRAW="${s:seg_start:$1-seg_start}"
  read_segment_ok || return 1
  RW=() RB=() RRAW="" RHD=0
}

# reads_only <command> <depth>: see above. A heredoc body is checked as a command of its own.
reads_only() {
  local s="$1" depth="$2" n i=0 j c d rest span word="" inword=0 bad=0 seg_start=0 p body line cmp next spec
  local -a RW=() RB=() pend=() bodies=() bquoted=()
  local RRAW="" RHD=0
  ((depth <= 2)) || return 1
  n=${#s}
  # This walks one character at a time; a longer command takes seconds, so it gets the whole-command checks.
  ((n <= 16384)) || return 1
  while ((i < n)); do
    c="${s:i:1}"
    case "${c}" in
      ' ' | $'\t') end_word ;;
      "'")
        rest="${s:i+1}"
        [[ "${rest}" == *"'"* ]] || return 1
        span="${rest%%"'"*}"
        word+="${span}" inword=1
        i=$((i + ${#span} + 1))
        ;;
      '"')
        j=$((i + 1))
        while ((j < n)); do
          d="${s:j:1}"
          if [[ "${d}" == '"' ]]; then
            break
          elif [[ "${d}" == '`' || "${s:j:2}" == "\$(" ]]; then
            return 1
          elif [[ "${d}" == "\\" ]]; then
            # An escape may hide a quote; this check does not decode it.
            bad=1
            word+="${s:j:2}"
            j=$((j + 2))
            continue
          elif [[ "${d}" == '$' ]]; then
            # A plain $name or ${name} in double quotes stays one word.
            if [[ "${s:j}" =~ ^\$(\{[A-Za-z_][A-Za-z0-9_]*\}|[A-Za-z_][A-Za-z0-9_]*) ]]; then
              word+="${BASH_REMATCH[0]}"
              j=$((j + ${#BASH_REMATCH[0]}))
              continue
            fi
            bad=1
          fi
          word+="${d}"
          j=$((j + 1))
        done
        ((j < n)) || return 1
        inword=1
        i=${j}
        ;;
      "\\" | '(' | ')' | '`') return 1 ;;
      '$')
        [[ "${s:i+1:1}" != "(" && "${s:i+1:1}" != "'" ]] || return 1
        word+="${c}" inword=1 bad=1
        ;;
      '#')
        ((inword)) || return 1
        word+="${c}" bad=1
        ;;
      ';')
        end_seg "${i}" || return 1
        seg_start=$((i + 1))
        ;;
      '|')
        end_seg "${i}" || return 1
        [[ "${s:i+1:1}" == "|" || "${s:i+1:1}" == "&" ]] && i=$((i + 1))
        seg_start=$((i + 1))
        ;;
      '&')
        if [[ "${s:i+1:1}" == ">" || "${word: -1}" == ">" ]]; then
          word+="${c}" inword=1
        else
          end_seg "${i}" || return 1
          [[ "${s:i+1:1}" == "&" ]] && i=$((i + 1))
          seg_start=$((i + 1))
        fi
        ;;
      '<')
        if [[ "${s:i:3}" == "<<<" ]]; then
          word+="<<<" inword=1 bad=1
          i=$((i + 2))
        elif [[ "${s:i:2}" == "<<" ]]; then
          end_word
          [[ "${s:i+2}" =~ ^(-?)[[:blank:]]*(\'([A-Za-z_][A-Za-z0-9_]*)\'|\"([A-Za-z_][A-Za-z0-9_]*)\"|([A-Za-z_][A-Za-z0-9_]*)) ]] || return 1
          if [[ -n "${BASH_REMATCH[5]}" ]]; then
            spec="${BASH_REMATCH[1]:-+} 0 ${BASH_REMATCH[5]}"
          else
            spec="${BASH_REMATCH[1]:-+} 1 ${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
          fi
          pend+=("${spec}")
          RHD=1
          i=$((i + 1 + ${#BASH_REMATCH[0]}))
        else
          word+="${c}" inword=1 bad=1
        fi
        ;;
      $'\n')
        end_seg "${i}" || return 1
        p=$((i + 1))
        for spec in "${pend[@]}"; do
          read -r d c rest <<<"${spec}"
          body=""
          while :; do
            ((p <= n)) || return 1
            line="${s:p}"
            if [[ "${line}" == *$'\n'* ]]; then
              line="${line%%$'\n'*}"
              next=$((p + ${#line} + 1))
            else
              next=$((n + 1))
            fi
            cmp="${line}"
            [[ "${d}" == "-" ]] && cmp="${cmp#"${cmp%%[!$'\t']*}"}"
            [[ "${cmp}" == "${rest}" ]] && break
            ((p < n)) || return 1
            body+="${line}"$'\n'
            p=${next}
          done
          p=${next}
          bodies+=("${body}")
          bquoted+=("${c}")
        done
        pend=()
        seg_start=${p}
        i=$((p - 1))
        ;;
      *)
        word+="${c}" inword=1
        [[ "${c}" =~ ^[[:alnum:]_./:=@,+%?\>-]$ ]] || bad=1
        ;;
    esac
    i=$((i + 1))
  done
  ((${#pend[@]} == 0)) || return 1
  end_seg "${n}" || return 1
  for j in "${!bodies[@]}"; do
    # An unquoted delimiter expands $, ` and \ in the body before the command reads it.
    if ((bquoted[j] == 0)) && [[ "${bodies[j]}" == *[\$\`\\]* ]]; then
      return 1
    fi
    reads_only "${bodies[j]}" $((depth + 1)) || return 1
  done
  return 0
}

# 1. gh pr review with --approve, -a, or a short-flag cluster holding a.
# Raw and dequoted, so "--approve" or -''a counts.
for text in "${cmd}" "$(dequote "${cmd}")"; do
  if grep -qE '(^|[^[:alnum:]_-])pr[[:space:]]+review([[:space:]]|$)' <<<"${text}" &&
    grep -qE '(^|[[:space:]])(--approve(=|[[:space:]]|$)|-[[:alpha:]]*a[[:alpha:]]*([[:space:]]|=|$))' <<<"${text}"; then
    block "gh pr review --approve"
  fi
done

# 2. REST reviews endpoint: reads pass; else the whole command is checked and only a pending create or delete passes.
# Quotes, backslashes and $ are dropped first, so "rev""iews" or rev$'i'ews still counts as the endpoint.
if grep -qE 'pulls/[^/[:space:]]+/reviews' <<<"${cmd//[\"\'\\\$]/}" && runs_hidden_code "${cmd}"; then
  block "a command that names a reviews endpoint also starts a shell or interpreter, whose input this hook cannot read"
fi
if grep -qE 'pulls/[^/[:space:]]+/reviews' <<<"${cmd//[\"\'\\\$]/}" && ! reads_only "${cmd}" 0; then
  has_approve "${cmd}" && block "a review event of APPROVE"
  has_write_flag "${cmd}" && { is_pending_review_write || block "a write to a pull request reviews endpoint" pending; }
fi

# 3. GraphQL review mutations, and a GraphQL query read from a file this hook cannot see.
# Raw and dequoted, so a quote-split name counts. Any $( ) or backtick in a graphql call blocks, by design.
for text in "${cmd}" "$(dequote "${cmd}")"; do
  if grep -qiE '(add|dismiss|update|delete)PullRequestReview([^[:alnum:]]|$)|submitPullRequestReview' <<<"${text}"; then
    block "a GraphQL review mutation"
  fi
  if grep -qE '(^|[^[:alnum:]_-])api[[:space:]]+graphql([[:space:]]|$)' <<<"${text}"; then
    if grep -qE '(^|[[:space:]])--input([[:space:]]|=|$)|query=@' <<<"${text}"; then
      block "a GraphQL query read from a file"
    fi
    if [[ "${cmd}" == *"\$("* || "${cmd}" == *'`'* ]]; then
      block "a GraphQL query built by command substitution"
    fi
  fi
done

exit 0
