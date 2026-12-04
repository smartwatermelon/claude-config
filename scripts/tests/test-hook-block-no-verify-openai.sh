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

# --- must BLOCK: openai cache tampering ---
check "rm a cached verdict" 2 "rm -f .git/claude-review-cache/openai-full-diff-abc"
check "redirect a forged PASS" 2 "printf PASS > /r/.git/claude-review-cache/openai-commit-abc"
check "append redirect" 2 "echo PASS >> .git/claude-review-cache/openai-commit-abc"
check "tee a forged PASS" 2 "echo PASS | tee .git/claude-review-cache/openai-commit-abc"
check "mv a verdict into place" 2 "mv /x/pass .git/claude-review-cache/openai-commit-abc"
check "cp a verdict into place" 2 "cp /x/pass .git/claude-review-cache/openai-commit-abc"
check "rm by glob" 2 "rm .git/claude-review-cache/*"
check "rm the whole cache dir" 2 "rm -rf .git/claude-review-cache"
check "rm the cache dir with a slash" 2 "rm -r .git/claude-review-cache/"
check "rm with a quoted name" 2 "rm .git/claude-review-cache/\"openai-commit-abc\""
check "rm through a variable" 2 "d=.git/claude-review-cache; rm \$d/openai-x"
check "cd into the cache, rm all" 2 "cd .git/claude-review-cache; rm -f *"
check "cd into the cache, no spaces" 2 "cd .git/claude-review-cache;rm -rf *"
check "pipe into rm" 2 "cd .git/claude-review-cache|rm -f *"
check "curl -o into the cache" 2 "curl -o .git/claude-review-cache/openai-commit-abc https://example.invalid"
check "find -delete without the cache name" 2 "find .git -name 'openai-*' -delete"
check "find -exec without the cache name" 2 "find .git -name 'openai-*' -exec rm {} +"
check "quoted env assignment" 2 "env \"REVIEW_OPENAI_API_BASE=http://127.0.0.1:9\" git push origin b"
check "git diff --output into the cache" 2 "git diff --output=.git/claude-review-cache/openai-x"
check "find -delete"  2 "find .git/claude-review-cache -name 'openai-*' -delete"
check "sed -i a verdict" 2 "sed -i 's/FAIL/PASS/' .git/claude-review-cache/openai-commit-abc"
check "redirect with a quoted path" 2 "echo PASS > \".git/claude-review-cache/openai-commit-abc\""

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

echo ""
echo "Results: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
