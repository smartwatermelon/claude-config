#!/usr/bin/env bats
# Tests for the OpenAI review in hooks/run-review.sh (full-diff and commit modes).
#
# The pre-push full-diff review also sends its prompt to the OpenAI Responses
# API, paid by a monthly credit grant, and asks for a strict JSON verdict.
# These tests pin the contract:
#   - each call ends in one outcome: verdict, setup or outage;
#   - a setup fault blocks (exit 1, override code): no key, unreadable key,
#     curl missing, REVIEW_OPENAI_DISABLE=1, HTTP 4xx other than 408 and 429,
#     a 2xx body with .error set;
#   - an outage lets the push through with an INCOMPLETE line: timeout, curl
#     error, HTTP 408/429/5xx, diff over the byte cap, status not completed,
#     an answer that is not schema JSON;
#   - HTTP 429 insufficient_quota keeps the "credit used up" text;
#   - a verdict gates the push: BLOCKING findings exit 1 (after the
#     unverifiable-claim downgrade), warnings do not;
#   - PASS and FAIL verdicts are cached by model and diff hash: an identical
#     diff gets the same answer with no call, a new model gets a new call, and
#     a cached Claude PASS alone never skips OpenAI;
#   - the key reaches curl on stdin only, never in argv;
#   - never retried: one curl call per run at most;
#   - REVIEW_OPENAI_DISABLE=1 never reads the OpenAI key;
#   - git config cannot shrink the byte cap, the timeout or the token cap;
#   - commit mode gates the same way, with a cold prompt (no prior-round
#     section) and its own wait (review.openaiCommitTimeout, default 180);
#     OpenAI FIX_NOW findings are printed and never block;
#   - one ledger line per call, auth "openai-api", with token usage;
#   - only repos whose origin owner is on the fixed allowlist go to OpenAI:
#     any other owner, or no origin, means no key read and no call; an SSH
#     host alias counts only when `ssh -G` resolves it to github.com.
#
# `security`, `claude`, `curl` and (where set) `ssh` are mocks. No keychain or network is used.
#
# Run: bats tests/test_run_review_openai.bats

SCRIPT="${BATS_TEST_DIRNAME:-}/../hooks/run-review.sh"
FAKE_OPENAI_KEY="sk-proj-TESTKEY_openai-123"

setup() {
  TMPDIR_TEST="$(mktemp -d)"
  export TMPDIR_TEST
  git -C "${TMPDIR_TEST}" init -q
  git -C "${TMPDIR_TEST}" checkout -q -b test-branch
  git -C "${TMPDIR_TEST}" config user.email "test@test.com"
  git -C "${TMPDIR_TEST}" config user.name "Test"
  printf '#!/usr/bin/env bash\n' >"${TMPDIR_TEST}/foo.sh"
  git -C "${TMPDIR_TEST}" add foo.sh
  GIT_CONFIG_GLOBAL=/dev/null git -C "${TMPDIR_TEST}" commit -q -m "initial commit message"
  printf 'echo hello\n' >>"${TMPDIR_TEST}/foo.sh"
  git -C "${TMPDIR_TEST}" add foo.sh
  GIT_CONFIG_GLOBAL=/dev/null git -C "${TMPDIR_TEST}" commit -q -m "branch change"
  # An allowed owner, so the OpenAI pass runs unless a test changes origin.
  git -C "${TMPDIR_TEST}" remote add origin git@github.com:smartwatermelon/test-repo.git

  export EXPECTED_LOG="${TMPDIR_TEST}/.git/last-review-result.log"

  MOCK_DIR="$(mktemp -d)"
  export MOCK_DIR
  export LEDGER="${MOCK_DIR}/ledger.jsonl"
  export FAKE_OPENAI_KEY

  FAKE_HOME="${MOCK_DIR}/home"
  export FAKE_HOME
  mkdir -p "${FAKE_HOME}/.claude/plugins/marketplaces/test/agents"
  touch "${FAKE_HOME}/.claude/plugins/marketplaces/test/agents/adversarial-reviewer.md"

  # security: has the OpenAI key (when has-openai-key exists), never the
  # Anthropic one, so the claude mock always runs on the subscription path.
  cat >"${MOCK_DIR}/security" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MOCK_DIR}/security-calls"
if [[ "$*" == *"-s openai-reviewer-api-key"* && -f "${MOCK_DIR}/has-openai-key" ]]; then
  printf '%s\n' "${FAKE_OPENAI_KEY}"
  exit 0
fi
# openai-key-unreadable: the item exists but its secret cannot be read (#846).
if [[ "$*" == *"-s openai-reviewer-api-key"* && -f "${MOCK_DIR}/openai-key-unreadable" ]]; then
  [[ " $* " == *" -w "* ]] && exit 51
  exit 0
fi
exit 44
EOF

  # claude: PASS, or a BLOCKING FAIL on foo.sh when claude-block exists. Every prompt is appended to claude-stdin.
  cat >"${MOCK_DIR}/claude" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do [[ "$a" == "--version" ]] && { echo "mock-claude 0.0.1"; exit 0; }; done
cat >>"${MOCK_DIR}/claude-stdin"
if [[ -f "${MOCK_DIR}/claude-block" ]]; then
  jq -n '{type:"result",subtype:"success",is_error:false,total_cost_usd:0.05,
          result:"",
          structured_output:{verdict:"FAIL",blocking:true,
            findings:[{severity:"BLOCKING",location:"foo.sh:2",issue:"broken echo",details:"d"}]}}'
  exit 0
fi
jq -n '{type:"result",subtype:"success",is_error:false,total_cost_usd:0.05,
        result:"VERDICT: PASS\nNo cross-file integration issues found.",
        structured_output:{verdict:"PASS",blocking:false,findings:[]}}'
EOF

  # curl: records argv and stdin (headers), copies the --data-binary body,
  # writes ${MOCK_DIR}/resp.json to the -o path, prints http-code. Exits with
  # curl-rc when that file exists (28 = curl's timeout).
  cat >"${MOCK_DIR}/curl" <<'EOF'
#!/usr/bin/env bash
n=$(($(cat "${MOCK_DIR}/curl-count" 2>/dev/null || echo 0) + 1))
echo "${n}" >"${MOCK_DIR}/curl-count"
printf '%s\n' "$*" >>"${MOCK_DIR}/curl-argv"
cat >>"${MOCK_DIR}/curl-stdin"
out=""
prev=""
for a in "$@"; do
  [[ "${prev}" == "-o" ]] && out="$a"
  [[ "${prev}" == "--data-binary" ]] && cp "${a#@}" "${MOCK_DIR}/body-seen.json"
  prev="$a"
done
if [[ -f "${MOCK_DIR}/curl-rc" ]]; then
  echo "curl: (28) Operation timed out" >&2
  exit "$(<"${MOCK_DIR}/curl-rc")"
fi
[[ -n "${out}" ]] && cp "${MOCK_DIR}/resp.json" "${out}"
cat "${MOCK_DIR}/http-code"
EOF
  chmod +x "${MOCK_DIR}/security" "${MOCK_DIR}/claude" "${MOCK_DIR}/curl"

  printf '200' >"${MOCK_DIR}/http-code"
  jq -n --arg t '{"verdict":"PASS","blocking":false,"findings":[]}' '{status:"completed",
          output:[{type:"reasoning",summary:[]},
                  {type:"message",content:[{type:"output_text",text:$t}]}],
          usage:{input_tokens:1234,output_tokens:567}}' >"${MOCK_DIR}/resp.json"
}

teardown() {
  rm -rf "${TMPDIR_TEST}" "${MOCK_DIR}"
}

# Extra VAR=value words in $@ go to the script's environment.
_run_full_diff() {
  local diff
  diff=$(git -C "${TMPDIR_TEST}" diff HEAD~1 HEAD)
  (
    cd "${TMPDIR_TEST}" || return 1
    printf '%s\n' "${diff}" \
      | env -u REVIEW_OPENAI_DISABLE -u ANTHROPIC_API_KEY -u REVIEW_STATE_DIR \
        HOME="${FAKE_HOME}" REVIEW_LOG="${EXPECTED_LOG}" CLAUDE_CLI="${MOCK_DIR}/claude" \
        REVIEW_SECURITY_BIN="${MOCK_DIR}/security" REVIEW_API_USAGE_LOG="${LEDGER}" \
        REVIEW_OPENAI_CURL_BIN="${MOCK_DIR}/curl" REVIEW_OPENAI_API_BASE="http://mock.invalid" \
        GIT_CONFIG_GLOBAL=/dev/null "$@" bash "${SCRIPT}" --mode=full-diff
  )
}

# Commit mode: stages one more line in foo.sh (once per test) and pipes the staged diff, as the pre-commit hook does.
_run_commit() {
  local diff
  if git -C "${TMPDIR_TEST}" diff --cached --quiet; then
    printf 'echo again\n' >>"${TMPDIR_TEST}/foo.sh"
    git -C "${TMPDIR_TEST}" add foo.sh
  fi
  diff=$(git -C "${TMPDIR_TEST}" diff --cached)
  (
    cd "${TMPDIR_TEST}" || return 1
    printf '%s\n' "${diff}" \
      | env -u REVIEW_OPENAI_DISABLE -u ANTHROPIC_API_KEY -u REVIEW_STATE_DIR \
        HOME="${FAKE_HOME}" REVIEW_LOG="${EXPECTED_LOG}" CLAUDE_CLI="${MOCK_DIR}/claude" \
        REVIEW_SECURITY_BIN="${MOCK_DIR}/security" REVIEW_API_USAGE_LOG="${LEDGER}" \
        REVIEW_OPENAI_CURL_BIN="${MOCK_DIR}/curl" REVIEW_OPENAI_API_BASE="http://mock.invalid" \
        GIT_CONFIG_GLOBAL=/dev/null "$@" bash "${SCRIPT}"
  )
}

_curl_calls() {
  local n=0
  [[ ! -f "${MOCK_DIR}/curl-count" ]] || n=$(<"${MOCK_DIR}/curl-count")
  echo "${n}"
}

@test "success + adversarial PASS: review shown, exit 0, key only on stdin" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== OPENAI REVIEW (gpt-5.5) ==="* ]]
  [[ "$output" != *"advisory"* ]]
  [[ "$output" == *"VERDICT: PASS"* ]]
  grep -qF 'openai: PASS' "${EXPECTED_LOG}"
  [ "$(_curl_calls)" -eq 1 ]
  # The key: on stdin as a Bearer header, never in argv, never printed.
  grep -qxF "Authorization: Bearer ${FAKE_OPENAI_KEY}" "${MOCK_DIR}/curl-stdin"
  ! grep -qF "${FAKE_OPENAI_KEY}" "${MOCK_DIR}/curl-argv" || false
  [[ "$output" != *"${FAKE_OPENAI_KEY}"* ]]
  # The body carries the full-diff prompt, the model and the output cap.
  jq -e '.model == "gpt-5.5" and .max_output_tokens == 16000 and .store == false
         and (.input | contains("pre-push full-diff review")) and (.input | contains("echo hello"))' \
    "${MOCK_DIR}/body-seen.json"
  [[ "$(<"${MOCK_DIR}/curl-argv")" == *"http://mock.invalid/v1/responses"* ]]
}

@test "success + adversarial BLOCKING: still exit 1, OpenAI text shown" {
  touch "${MOCK_DIR}/has-openai-key" "${MOCK_DIR}/claude-block"
  run _run_full_diff
  [ "$status" -eq 1 ]
  [[ "$output" == *"=== OPENAI REVIEW"* ]]
  [[ "$output" == *"Full-diff review found blocking cross-file issues"* ]]
}

@test "OpenAI error + adversarial BLOCKING: still exit 1" {
  touch "${MOCK_DIR}/has-openai-key" "${MOCK_DIR}/claude-block"
  printf '500' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"server exploded",code:null}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  [[ "$output" == *"OpenAI review INCOMPLETE (HTTP 500: server exploded)"* ]]
}

@test "no key: setup fault, curl never called, exit 1, override code issued" {
  run _run_full_diff
  [ "$status" -eq 1 ]
  [[ "$output" == *"OpenAI review blocked: no key in Keychain service openai-reviewer-api-key. Run bash ~/.claude/scripts/install-openai-reviewer-api-key.sh to copy the key from 1Password (op://Automation/CODEX_REVIEWER/api key). On ARICH-MAC, add the key to the keychain by hand instead."* ]]
  grep -qF 'openai: BLOCKED (setup: no key in Keychain service openai-reviewer-api-key' "${EXPECTED_LOG}"
  [[ "$output" == *"override"* ]]
  [ "$(_curl_calls)" -eq 0 ]
}

@test "key exists but unreadable (#846): setup fault names the fix, curl never called" {
  touch "${MOCK_DIR}/openai-key-unreadable"
  run _run_full_diff
  [ "$status" -eq 1 ]
  [ "$(grep -c 'OpenAI review blocked' <<<"$output")" -eq 1 ]
  [[ "$output" == *"OpenAI review blocked: Keychain item openai-reviewer-api-key exists but could not be read"* ]]
  [[ "$output" == *"override"* ]]
  [[ "$output" == *"set-generic-password-partition-list -S apple-tool:,apple: -s openai-reviewer-api-key"* ]]
  [[ "$output" == *"scripts/install-openai-reviewer-api-key.sh"* ]]
  [[ "$output" != *"no key in Keychain"* ]]
  [ "$(_curl_calls)" -eq 0 ]
}

@test "no key: no unreadable line" {
  run _run_full_diff
  [[ "$output" != *"could not be read"* ]]
}

@test "curl missing: setup fault, exit 1" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_full_diff REVIEW_OPENAI_CURL_BIN="${MOCK_DIR}/no-such-curl"
  [ "$status" -eq 1 ]
  [[ "$output" == *"OpenAI review blocked: ${MOCK_DIR}/no-such-curl not found"* ]]
  grep -qF "openai: BLOCKED (setup: ${MOCK_DIR}/no-such-curl not found)" "${EXPECTED_LOG}"
}

@test "diff over the byte cap: outage before any call, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  # One line past the fixed 200000-byte cap.
  head -c 200100 /dev/zero | tr '\0' 'a' >>"${TMPDIR_TEST}/foo.sh"
  printf '\n' >>"${TMPDIR_TEST}/foo.sh"
  git -C "${TMPDIR_TEST}" add foo.sh
  GIT_CONFIG_GLOBAL=/dev/null git -C "${TMPDIR_TEST}" commit -q --amend -m "branch change"
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review INCOMPLETE (diff is "*" bytes, over the 200000-byte cap)"* ]]
  grep -qE '^openai: INCOMPLETE \(diff is [0-9]+ bytes, over the 200000-byte cap\)$' "${EXPECTED_LOG}"
  [ "$(_curl_calls)" -eq 0 ]
}

@test "timeout (curl exit 28): outage, no retry, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '28' >"${MOCK_DIR}/curl-rc"
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review INCOMPLETE (no answer within 300s"* ]]
  grep -qF 'openai: INCOMPLETE (no answer within 300s (ask Andrew to raise git config review.openaiTimeout))' "${EXPECTED_LOG}"
  [ "$(_curl_calls)" -eq 1 ]
}

@test "credit used up (429 insufficient_quota): outage keeps the credit text, no retry, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '429' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"You exceeded your current quota",type:"insufficient_quota",code:"insufficient_quota"}}' \
    >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review INCOMPLETE (OpenAI credit used up for this month"* ]]
  grep -qF 'openai: INCOMPLETE (OpenAI credit used up for this month' "${EXPECTED_LOG}"
  [ "$(_curl_calls)" -eq 1 ]
}

@test "other HTTP error (500): outage with status and the first 300 chars of the message" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '500' >"${MOCK_DIR}/http-code"
  long=$(printf 'x%.0s' {1..500})
  jq -n --arg m "bad gateway ${long}" '{error:{message:$m,code:null}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  line=$(grep 'openai: INCOMPLETE (HTTP 500: bad gateway' "${EXPECTED_LOG}")
  [ "${#line}" -lt 340 ]
}

@test "2xx with .error set: setup fault, exit 1" {
  touch "${MOCK_DIR}/has-openai-key"
  jq -n '{error:{message:"odd but possible",code:"x"}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  grep -qF 'openai: BLOCKED (setup: HTTP 200: odd but possible)' "${EXPECTED_LOG}"
  [[ "$output" != *"OPENAI REVIEW"* ]]
}

@test "empty answer (incomplete, reasoning only): outage, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  jq -n '{status:"incomplete",output:[{type:"reasoning",summary:[]}],usage:{input_tokens:1,output_tokens:16000}}' \
    >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  grep -qF 'openai: INCOMPLETE (response status incomplete)' "${EXPECTED_LOG}"
}

@test "empty answer (completed, no text): outage, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  jq -n '{status:"completed",output:[{type:"reasoning",summary:[]}]}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  grep -qF 'openai: INCOMPLETE (the response had no text)' "${EXPECTED_LOG}"
}

@test "REVIEW_OPENAI_DISABLE=1: setup fault, the OpenAI key is never read, no call" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_full_diff REVIEW_OPENAI_DISABLE=1
  [ "$status" -eq 1 ]
  grep -qF 'openai: BLOCKED (setup: REVIEW_OPENAI_DISABLE=1)' "${EXPECTED_LOG}"
  ! grep -q 'openai-reviewer-api-key' "${MOCK_DIR}/security-calls" || false
  [ "$(_curl_calls)" -eq 0 ]
}

@test "ledger: one openai-api line with token usage" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_full_diff
  [ "$status" -eq 0 ]
  jq -se '[.[] | select(.auth == "openai-api")] | length == 1
          and .[0].input_tokens == 1234 and .[0].output_tokens == 567
          and .[0].http == 200 and .[0].model == "gpt-5.5"' "${LEDGER}"
}

@test "ledger: a timed-out call is still logged, with http 0" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '28' >"${MOCK_DIR}/curl-rc"
  run _run_full_diff
  [ "$status" -eq 0 ]
  jq -se '[.[] | select(.auth == "openai-api")] | length == 1
          and .[0].exit == 28 and .[0].http == 0 and .[0].input_tokens == null' "${LEDGER}"
}

# _set_origin <url>: replace the test repo's origin.
_set_origin() {
  git -C "${TMPDIR_TEST}" remote set-url origin "$1"
}

@test "owner not on the allowlist: no key read, no call, info line, exit unchanged" {
  touch "${MOCK_DIR}/has-openai-key"
  _set_origin git@github.com:some-employer/service.git
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review not run: origin owner 'some-employer' is not one of: smartwatermelon nightowlstudiollc twistedmelonman"* ]]
  ! grep -q 'openai-reviewer-api-key' "${MOCK_DIR}/security-calls" || false
  [ "$(_curl_calls)" -eq 0 ]
  [[ "$output" != *"OPENAI REVIEW"* ]]
}

@test "owner not on the allowlist + adversarial BLOCKING: still exit 1, no call" {
  touch "${MOCK_DIR}/has-openai-key" "${MOCK_DIR}/claude-block"
  _set_origin https://github.com/some-employer/service.git
  run _run_full_diff
  [ "$status" -eq 1 ]
  [ "$(_curl_calls)" -eq 0 ]
}

@test "no origin remote: no key read, no call" {
  touch "${MOCK_DIR}/has-openai-key"
  git -C "${TMPDIR_TEST}" remote remove origin
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review not run: origin owner 'unknown'"* ]]
  ! grep -q 'openai-reviewer-api-key' "${MOCK_DIR}/security-calls" || false
  [ "$(_curl_calls)" -eq 0 ]
}

@test "lookalike owner (allowed name as a prefix) is not allowed" {
  touch "${MOCK_DIR}/has-openai-key"
  _set_origin git@github.com:smartwatermelon-fork/test-repo.git
  run _run_full_diff
  [ "$(_curl_calls)" -eq 0 ]
}

@test "non-GitHub host with an allowed owner name is not allowed" {
  touch "${MOCK_DIR}/has-openai-key"
  _set_origin git@gitlab.com:smartwatermelon/test-repo.git
  run _run_full_diff
  [ "$(_curl_calls)" -eq 0 ]
}

# _ssh_stub <hostname>|fail: a stub ssh. -G prints that hostname (as ssh -G does), or the stub exits 255.
_ssh_stub() {
  printf '%s\n' "$1" >"${MOCK_DIR}/ssh-hostname"
  cat >"${MOCK_DIR}/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MOCK_DIR}/ssh-calls"
h=$(<"${MOCK_DIR}/ssh-hostname")
[[ "${h}" != "fail" ]] || exit 255
printf 'user git\nhostname %s\nport 22\n' "${h}"
EOF
  chmod +x "${MOCK_DIR}/ssh"
}

@test "SSH host alias that resolves to github.com, allowed owner: the call is made" {
  touch "${MOCK_DIR}/has-openai-key"
  _ssh_stub github.com
  _set_origin git@github-smartwatermelon:smartwatermelon/claude-config.git
  run _run_full_diff REVIEW_OPENAI_SSH_BIN="${MOCK_DIR}/ssh"
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 1 ]
  grep -qx -- '-G github-smartwatermelon' "${MOCK_DIR}/ssh-calls"
}

@test "ssh:// host alias that resolves to GitHub.com (any case): the call is made" {
  touch "${MOCK_DIR}/has-openai-key"
  _ssh_stub GitHub.com
  _set_origin ssh://git@gh-alias/twistedmelonman/repo.git
  run _run_full_diff REVIEW_OPENAI_SSH_BIN="${MOCK_DIR}/ssh"
  [ "$(_curl_calls)" -eq 1 ]
}

@test "SSH host alias that resolves to gitlab.com: no key read, no call" {
  touch "${MOCK_DIR}/has-openai-key"
  _ssh_stub gitlab.com
  _set_origin git@github-smartwatermelon:smartwatermelon/claude-config.git
  run _run_full_diff REVIEW_OPENAI_SSH_BIN="${MOCK_DIR}/ssh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review not run: origin owner 'unknown'"* ]]
  ! grep -q 'openai-reviewer-api-key' "${MOCK_DIR}/security-calls" || false
  [ "$(_curl_calls)" -eq 0 ]
}

@test "SSH host alias with a failing ssh: no call" {
  touch "${MOCK_DIR}/has-openai-key"
  _ssh_stub fail
  _set_origin git@github-smartwatermelon:smartwatermelon/claude-config.git
  run _run_full_diff REVIEW_OPENAI_SSH_BIN="${MOCK_DIR}/ssh"
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 0 ]
}

@test "SSH host that starts with a dash is never passed to ssh" {
  touch "${MOCK_DIR}/has-openai-key"
  _ssh_stub github.com
  _set_origin git@-oProxyCommand:smartwatermelon/claude-config.git
  run _run_full_diff REVIEW_OPENAI_SSH_BIN="${MOCK_DIR}/ssh"
  [ "$(_curl_calls)" -eq 0 ]
  [ ! -e "${MOCK_DIR}/ssh-calls" ]
}

@test "the allowlist cannot be widened from the environment" {
  touch "${MOCK_DIR}/has-openai-key"
  _set_origin git@github.com:some-employer/service.git
  run _run_full_diff REVIEW_OPENAI_ALLOWED_OWNERS=some-employer REVIEW_OPENAI_OWNER_ALLOWED=1
  [ "$(_curl_calls)" -eq 0 ]
}

@test "allowed owner over https, any letter case: the call is made" {
  touch "${MOCK_DIR}/has-openai-key"
  _set_origin https://github.com/NightOwlStudioLLC/site.git
  run _run_full_diff
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 1 ]
}

@test "request asks for strict json_schema output" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_full_diff
  jq -e '.text.format.type == "json_schema" and .text.format.strict == true
         and .text.format.schema.additionalProperties == false
         and (.text.format.schema.properties.findings.items.required | index("details"))' \
    "${MOCK_DIR}/body-seen.json"
}

@test "blocking fixture renders as VERDICT: FAIL with a BLOCKING issue" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_full_diff
  [[ "$output" == *"VERDICT: FAIL"* ]]
  [[ "$output" == *"Unsafe deletion when DIR is empty or unset"* ]]
  [[ "$output" == *"BLOCKING"* ]]
  [[ "$output" != *"__REVIEW_BLOCKING__"* ]]   # sentinel never displayed
}

@test "status incomplete with partial JSON is an outage, not a verdict" {
  touch "${MOCK_DIR}/has-openai-key"
  jq -n '{status:"incomplete",incomplete_details:{reason:"max_output_tokens"},
          output:[{type:"message",content:[{type:"output_text",text:"{\"verdict\":\"PA"}]}]}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review INCOMPLETE (response status incomplete: max_output_tokens)"* ]]
  grep -qF 'openai: INCOMPLETE (response status incomplete: max_output_tokens)' "${EXPECTED_LOG}"
}

@test "completed but text is not schema JSON: outage" {
  touch "${MOCK_DIR}/has-openai-key"
  jq -n '{status:"completed",output:[{type:"message",content:[{type:"output_text",text:"looks fine"}]}]}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review INCOMPLETE (answer was not a structured verdict)"* ]]
}

@test "HTTP 401: setup fault, exit 1" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '401' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"Incorrect API key provided",code:"invalid_api_key"}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  grep -qF 'openai: BLOCKED (setup: HTTP 401: Incorrect API key provided)' "${EXPECTED_LOG}"
}

@test "HTTP 404 (model gone): setup fault, exit 1" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '404' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"The model gpt-5.5 does not exist",code:"model_not_found"}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  grep -qF 'openai: BLOCKED (setup: HTTP 404: The model gpt-5.5 does not exist)' "${EXPECTED_LOG}"
}

@test "HTTP 500: outage, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '500' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"server exploded",code:null}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  grep -qF 'openai: INCOMPLETE (HTTP 500: server exploded)' "${EXPECTED_LOG}"
}

@test "HTTP 429 rate limit (not quota): outage, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '429' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"Rate limit reached",code:"rate_limit_exceeded"}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  grep -qF 'openai: INCOMPLETE (HTTP 429: Rate limit reached)' "${EXPECTED_LOG}"
}

@test "git config cannot shrink the byte cap, timeout or token cap below the floor" {
  touch "${MOCK_DIR}/has-openai-key"
  git -C "${TMPDIR_TEST}" config review.openaiMaxDiffBytes 1
  git -C "${TMPDIR_TEST}" config review.openaiTimeout 1
  git -C "${TMPDIR_TEST}" config review.openaiMaxOutputTokens 1
  run _run_full_diff
  [ "$(_curl_calls)" -eq 1 ]
  jq -e '.max_output_tokens == 8000' "${MOCK_DIR}/body-seen.json"
  grep -qE -- '--max-time 120( |$)' "${MOCK_DIR}/curl-argv"
}

@test "full-diff: OpenAI BLOCKING + adversarial PASS: exit 1, override code issued" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  [[ "$output" == *"OpenAI review found blocking issues"* ]]
  grep -qF 'openai: FAIL (blocking)' "${EXPECTED_LOG}"
  grep -qE '^override-code: [0-9a-f]{6}$' "${EXPECTED_LOG}"
}

@test "full-diff: adversarial BLOCKING + OpenAI BLOCKING: both sets of findings shown" {
  touch "${MOCK_DIR}/has-openai-key" "${MOCK_DIR}/claude-block"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  [[ "$output" == *"broken echo"* ]]
  [[ "$output" == *"Unsafe deletion when DIR is empty or unset"* ]]
}

# _openai_answer <json-object>: make the mock return a completed response whose text is that object.
_openai_answer() {
  jq -n --arg t "$1" '{status:"completed",usage:{input_tokens:1,output_tokens:1},
    output:[{type:"message",content:[{type:"output_text",text:$t}]}]}' >"${MOCK_DIR}/resp.json"
}

@test "full-diff: OpenAI WARNING only: exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  _openai_answer '{"verdict":"FAIL","blocking":false,"findings":[{"severity":"WARNING","location":"foo.sh:2","issue":"echo could use printf","details":"style"}]}'
  run _run_full_diff
  [ "$status" -eq 0 ]
  grep -qF 'openai: FAIL (warnings only)' "${EXPECTED_LOG}"
}

@test "full-diff: OpenAI BLOCKING claim about an external tool is downgraded" {
  # Same finding tests/test_unverifiable_claim_downgrade.bats already downgrades (#555 class).
  touch "${MOCK_DIR}/has-openai-key"
  _openai_answer '{"verdict":"FAIL","blocking":true,"findings":[{"severity":"BLOCKING","location":"foo.sh:2","issue":"sed uses POSIX bracket expression not supported by macOS BSD sed","details":"macOS BSD sed does not support POSIX bracket expressions like [[:space:]]."}]}'
  run _run_full_diff
  [ "$status" -eq 0 ]
  [[ "$output" == *"SEVERITY: WARNING"* ]]
}

@test "full-diff: an identical diff gets the cached FAIL, no second call" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_full_diff          # Claude PASS (cached), OpenAI blocks (cached)
  [ "$status" -eq 1 ]
  _openai_answer '{"verdict":"PASS","blocking":false,"findings":[]}'   # a re-roll would now pass
  run _run_full_diff          # identical diff
  [ "$status" -eq 1 ]
  [ "$(_curl_calls)" -eq 1 ]
  grep -qF 'openai: cached FAIL (blocking)' "${EXPECTED_LOG}"
  # The cached run shows the stored findings again, so the agent knows what to fix.
  [[ "$output" == *"=== OPENAI REVIEW (gpt-5.5, cached) ==="* ]]
  [[ "$output" == *"Unsafe deletion when DIR is empty or unset"* ]]
}

@test "full-diff: Claude cached PASS with no OpenAI cache still calls OpenAI" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_full_diff                                                         # caches both PASS
  rm -f "${TMPDIR_TEST}"/.git/claude-review-cache/openai-full-diff-*         # CACHE_DIR = ${GIT_DIR_PATH}/claude-review-cache
  run _run_full_diff
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 2 ]
}

@test "full-diff: both cached PASS: no call, exit 0" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_full_diff
  [ "$(_curl_calls)" -eq 1 ]
  run _run_full_diff
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 1 ]
  grep -qF 'openai: cached PASS' "${EXPECTED_LOG}"
}

@test "full-diff: a cached FAIL for one model is not used after the model changes" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_full_diff          # gpt-5.5 FAIL is cached
  [ "$status" -eq 1 ]
  [ "$(_curl_calls)" -eq 1 ]
  git -C "${TMPDIR_TEST}" config review.openaiModel other-model
  _openai_answer '{"verdict":"PASS","blocking":false,"findings":[]}'
  run _run_full_diff          # identical diff, new model: a new call
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 2 ]
  ! grep -qF 'openai: cached FAIL' "${EXPECTED_LOG}" || false
}

@test "full-diff: outages and setup faults are never cached" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '500' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"server exploded",code:null}}' >"${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 0 ]
  ! ls "${TMPDIR_TEST}"/.git/claude-review-cache/openai-full-diff-* 2>/dev/null || false
  printf '401' >"${MOCK_DIR}/http-code"
  run _run_full_diff
  [ "$status" -eq 1 ]
  ! ls "${TMPDIR_TEST}"/.git/claude-review-cache/openai-full-diff-* 2>/dev/null || false
  [ "$(_curl_calls)" -eq 2 ]
}

# The approved store is under the passwd home (_passwd_home), which no test may write, so this
# checks the pending record an OpenAI-only block leaves for hook-review-override.sh.
@test "full-diff: an OpenAI-only block leaves a pending override record that names OpenAI" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  code=$(sed -n 's/^override-code: //p' "${EXPECTED_LOG}" | tail -1)
  [[ "${code}" =~ ^[0-9a-f]{6}$ ]]
  rec="${FAKE_HOME}/.local/state/claude-review/review-overrides/pending/${code}"
  [ -f "${rec}" ]
  grep -qx 'mode=full-diff' "${rec}"
  grep -qE '^diff_hash=[0-9a-f]{64}$' "${rec}"
  grep -qF 'openai: FAIL (blocking)' "${rec}"
}

# --- Commit mode ---

@test "commit: OpenAI is called once with the commit prompt" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_commit
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 1 ]
  jq -e '(.input | contains("echo again")) and (.input | contains("pre-commit code review"))' "${MOCK_DIR}/body-seen.json"
  grep -qF 'openai: PASS' "${EXPECTED_LOG}"
}

@test "commit: the OpenAI prompt is cold (no prior-round section) and uses the commit wait" {
  # Seed round history: Claude blocks, OpenAI has no key (a setup fault, never cached).
  touch "${MOCK_DIR}/claude-block"
  run _run_commit
  [ "$status" -eq 1 ]
  [ "$(_curl_calls)" -eq 0 ]
  rm -f "${MOCK_DIR}/claude-block" "${MOCK_DIR}/claude-stdin"
  touch "${MOCK_DIR}/has-openai-key"
  run _run_commit
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 1 ]
  # Positive control: the Claude reviewers did get the prior-round section.
  grep -qF 'PRIOR ROUND FEEDBACK' "${MOCK_DIR}/claude-stdin"
  ! jq -e '.input | contains("PRIOR ROUND FEEDBACK")' "${MOCK_DIR}/body-seen.json" || false
  jq -e '.input | contains("echo again")' "${MOCK_DIR}/body-seen.json"
  grep -qE -- '--max-time 180( |$)' "${MOCK_DIR}/curl-argv"
}

@test "commit: review.openaiCommitTimeout is read, with a floor of 120" {
  touch "${MOCK_DIR}/has-openai-key"
  git -C "${TMPDIR_TEST}" config review.openaiCommitTimeout 30
  run _run_commit
  [ "$status" -eq 0 ]
  grep -qE -- '--max-time 120( |$)' "${MOCK_DIR}/curl-argv"
}

@test "commit: OpenAI BLOCKING + both Claude reviewers PASS: commit rejected" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_commit
  [ "$status" -eq 1 ]
  [[ "$output" == *"OpenAI review found blocking issues - commit rejected"* ]]
  [[ "$output" == *"Unsafe deletion when DIR is empty or unset"* ]]
  grep -qF 'openai: FAIL (blocking)' "${EXPECTED_LOG}"
  grep -qF 'attempts: 1 of 5' "${EXPECTED_LOG}"
  # No arbiter is asked about an OpenAI finding.
  ! grep -q '^arbiter:' "${EXPECTED_LOG}" || false
}

@test "commit: Claude BLOCKING: OpenAI findings still printed in the same run" {
  touch "${MOCK_DIR}/has-openai-key" "${MOCK_DIR}/claude-block"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_commit
  [ "$status" -eq 1 ]
  [[ "$output" == *"broken echo"* ]]
  [[ "$output" == *"Unsafe deletion when DIR is empty or unset"* ]]
}

@test "commit: OpenAI FIX_NOW finding is printed and does not block" {
  touch "${MOCK_DIR}/has-openai-key"
  _openai_answer '{"verdict":"PASS","blocking":false,"findings":[{"severity":"FIX_NOW","location":"foo.sh:2","issue":"comment restates the code","details":"drop it"}]}'
  run _run_commit
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== FIX NOW (1)"* ]]
  [[ "$output" == *"comment restates the code"* ]]
  [[ "$output" != *"__REVIEW_FIX_NOW__"* ]]
}

@test "commit: OpenAI outage: commit allowed with the INCOMPLETE warning" {
  touch "${MOCK_DIR}/has-openai-key"
  printf '503' >"${MOCK_DIR}/http-code"
  jq -n '{error:{message:"overloaded",code:null}}' >"${MOCK_DIR}/resp.json"
  run _run_commit
  [ "$status" -eq 0 ]
  [[ "$output" == *"OpenAI review INCOMPLETE (HTTP 503: overloaded)"* ]]
  grep -qF 'openai: INCOMPLETE (HTTP 503: overloaded)' "${EXPECTED_LOG}"
}

@test "commit: no key: commit rejected as a setup fault" {
  run _run_commit
  [ "$status" -eq 1 ]
  [[ "$output" == *"OpenAI review blocked: no key in Keychain service openai-reviewer-api-key"* ]]
  grep -qF 'openai: BLOCKED (setup: no key' "${EXPECTED_LOG}"
  [ "$(_curl_calls)" -eq 0 ]
}

@test "commit: owner not allowed: no key read, no call, commit allowed" {
  touch "${MOCK_DIR}/has-openai-key"
  _set_origin git@github.com:some-employer/service.git
  run _run_commit
  [ "$status" -eq 0 ]
  ! grep -q 'openai-reviewer-api-key' "${MOCK_DIR}/security-calls" || false
  [ "$(_curl_calls)" -eq 0 ]
}

@test "commit: an identical diff gets the cached OpenAI FAIL, no second call" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_commit
  [ "$status" -eq 1 ]
  run _run_commit
  [ "$status" -eq 1 ]
  [ "$(_curl_calls)" -eq 1 ]
  grep -qF 'openai: cached FAIL (blocking)' "${EXPECTED_LOG}"
}

@test "commit: a cached Claude PASS for the diff does not skip OpenAI" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_commit
  [ "$status" -eq 0 ]
  cache_dir="${TMPDIR_TEST}/.git/claude-review-cache"
  oc=$(compgen -G "${cache_dir}/openai-commit-*")
  hash="${oc##*-}"   # openai-commit-<model>-<hash>: the hash follows the last dash
  [[ "${hash}" =~ ^[0-9a-f]{64}$ ]]
  # The whole-review cache file the early exit reads; nothing in the script writes it today.
  rm -f "${oc}"
  printf 'PASS\n' >"${cache_dir}/${hash}"
  run _run_commit
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 2 ]
  ! grep -qF 'skipped: cached PASS' "${EXPECTED_LOG}" || false
}
