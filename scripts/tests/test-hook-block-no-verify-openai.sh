#!/usr/bin/env bash
# Tests that hook-block-no-verify.sh denies commands that switch off the OpenAI review gate.

set -euo pipefail
unset CDPATH

HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/hook-block-no-verify.sh"
pass=0
fail=0

# Point HOME at a scratch dir so the hook never writes the real log.
scratch="$(mktemp -d)"
# The scratch dir is the test's own mktemp dir (Protocol 3.2).
trap 'rm -rf "${scratch}"' EXIT
mkdir -p "${scratch}/.claude"

check() {
  local desc="${1}" expected="${2}" cmd="${3}"
  local input actual=0 err

  input="$(jq --null-input --arg c "${cmd}" '{tool_input: {command: $c}}')" || {
    echo "  FAIL: ${desc} (could not build fixture)"
    ((fail += 1))
    return
  }

  err="$(printf '%s\n' "${input}" | HOME="${scratch}" "${HOOK}" 2>&1 >/dev/null)" || actual=$?

  if [[ "${actual}" -ne "${expected}" ]]; then
    echo "  FAIL: ${desc} (expected exit ${expected}, got ${actual})"
    ((fail += 1))
  elif [[ "${expected}" -eq 2 && "${err}" != *"BLOCKED: this switches off the OpenAI review gate"* ]]; then
    echo "  FAIL: ${desc} (exit 2 but no OpenAI BLOCKED message: ${err})"
    ((fail += 1))
  else
    echo "  PASS: ${desc}"
    ((pass += 1))
  fi
}

echo "=== OpenAI review gate denial tests ==="

# --- must BLOCK: env assignment ---
check "bare assignment before commit" 2 "REVIEW_OPENAI_DISABLE=1 git commit -m x"
check "env wrapper, API base" 2 "env REVIEW_OPENAI_API_BASE=http://127.0.0.1:9 git push origin b"
check "export then semicolon" 2 "export REVIEW_OPENAI_CURL_BIN=/tmp/fake; git commit -m x"
check "key service override" 2 "REVIEW_OPENAI_KEY_SERVICE=other git commit -m x"
check "after another assignment" 2 "FOO=1 REVIEW_OPENAI_DISABLE=1 git commit -m x"
check "after &&" 2 "git -C /r status && REVIEW_OPENAI_DISABLE=1 git push origin b"
check "quoted env assignment" 2 "env \"REVIEW_OPENAI_API_BASE=http://127.0.0.1:9\" git push origin b"

# --- must BLOCK: git config writes ---
check "git config set model" 2 "git config review.openaiModel gpt-4o-mini"
check "git -C config --global timeout" 2 "git -C /r config --global review.openaiTimeout 1"
check "git config --unset" 2 "git config --unset review.openaiModel"
check "git -c override on commit" 2 "git -c review.openaiTimeout=1 commit -m x"
check "empty double-quoted value" 2 "git config review.openaiModel \"\""
check "empty single-quoted value" 2 "git -C /r config --global review.openaiTimeout ''"
check "value that holds a read flag" 2 "git config review.openaiModel 'gpt --list'"
check "remove the review section" 2 "git config --remove-section review"
check "rename the review section" 2 "git config --rename-section review x"
check "quote inside the key" 2 "git config \"review\".openaiModel gpt-4o"
check "quoted key and value" 2 "git config 'review.openaiModel' 'gpt-4o'"
check "unset subcommand" 2 "git config unset review.openaiModel"
check "set subcommand" 2 "git config set review.openaiModel gpt-4o"
check "set subcommand, lone key" 2 "git config set review.openaiModel"
check "redirect before a value" 2 "git config review.openaiModel 2>/dev/null gpt-4o-mini"
check "write after 2>&1" 2 "git config review.openaiModel 2>&1 gpt-4o"
check "write after &>/dev/null" 2 "git config review.openaiModel &>/dev/null gpt-4o"
check "write after a spaced redirect" 2 "git config review.openaiModel > out gpt-4o"
check "write inside a process substitution" 2 "cat <(git config review.openaiModel gpt-4o)"
check "write after a redirect and ||" 2 "git config review.openaiModel 2>/dev/null||git config review.openaiModel x"

# --- must ALLOW ---
check "message mentions the variable" 0 "git commit -m \"mention REVIEW_OPENAI_DISABLE in a message\""
check "git config --get" 0 "git config --get review.openaiModel"
check "git config --list" 0 "git config --list"
check "bats test file" 0 "bats tests/test_run_review_openai.bats"
check "ls the cache dir" 0 "ls .git/claude-review-cache/"
check "cat a cached verdict" 0 "cat .git/claude-review-cache/openai-commit-abc"
check "rm a claude cache file" 0 "rm -f .git/claude-review-cache/claude-commit-abc"
check "git config one key reads it" 0 "git config review.openaiModel"
check "git config --get-all with scope" 0 "git config --global --get-all review.openaiModel"
check "git config unrelated key" 0 "git config review.timeout 300"
check "find in the cache, no delete" 0 "find .git/claude-review-cache -name 'openai-*'"
check "plain commit" 0 "git commit -m x"
check "read with a redirect and a fallback" 0 "git config review.openaiTimeout 2>/dev/null || echo 300"
check "read with 2>&1" 0 "git config review.openaiModel 2>&1"
check "read with a spaced redirect" 0 "git config review.openaiTimeout 2> /dev/null || echo 300"
check "read with &> and no space before ||" 0 "git config review.openaiModel &>/dev/null||echo none"
check "get subcommand" 0 "git config get review.openaiModel"
# The cache is not guarded; these were false positives of the old cache rule.
check "ls the cache, then git status" 0 "ls .git/claude-review-cache/ && git status"
check "ls openai cache files" 0 "ls -la .git/claude-review-cache/openai-* 2>&1 | head"
check "find -exec grep for the installer" 0 "find hooks -type f -exec grep -l install-openai-reviewer {} +"
check "git grep the cache name" 0 "git -C /r grep -n claude-review-cache"
check "gh output grepped for the cache name" 0 "gh pr view 12 --json body | grep claude-review-cache"

echo ""
echo "Results: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
