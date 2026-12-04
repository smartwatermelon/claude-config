# OpenAI Blocking Review Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the OpenAI (`gpt-5.5`) review in `hooks/run-review.sh` a blocking reviewer at commit time and at pre-push (`--mode=full-diff`), so a change goes through only when every reviewer is satisfied.

**Architecture:** OpenAI returns a strict JSON verdict in the same shape as the Claude reviewers. The script wraps that JSON as a `structured_output` envelope, so the existing `normalize_agent_response`, `downgrade_unverifiable_findings` and `output_blocks` decide whether it blocks. Each call ends in one of five outcomes. Two of them block (a BLOCKING finding, a setup fault); an outage lets the change through with a loud warning. The rework loop is the one that already exists: a blocked commit or push makes the agent fix and retry, the commit attempt limit stops a loop that does not converge, and `override <code>` is Andrew's way through.

**Tech Stack:** Bash 5, jq, curl, bats. OpenAI Responses API (`POST /v1/responses`, `text.format` = `json_schema`, `strict: true`).

**Spec:** No separate spec. The design section below is the spec. Decisions are from Andrew on 2026-12-04.

## Design

### Outcomes

Every OpenAI pass ends in exactly one outcome. The pass writes it to `<dir>/outcome` as one word.

| Outcome | When | Effect on exit code | Review log line |
|---|---|---|---|
| `notrun` | origin owner not on the allowlist (#915) | none | none (info line only, as today) |
| `verdict` | HTTP 2xx, `status == "completed"`, output text parses as the schema | blocks when `output_blocks` says so after `downgrade_unverifiable_findings` | `openai: PASS` / `openai: FAIL (blocking)` / `openai: FAIL (warnings only)` |
| `setup` | no key; key unreadable; curl missing; `REVIEW_OPENAI_DISABLE=1`; HTTP 401, 403, 400, 404 or any other 4xx except 408 and 429; a 2xx body with `.error` set; mktemp failed (no `<dir>` exists, so `openai_review_start` sets `OPENAI_GATE=setup` directly) | **blocks** (exit 1, override code issued, counts toward `review.maxAttempts`) | `openai: BLOCKED (setup: <reason>)` |
| `outage` | curl timeout (rc 28) or other curl error; HTTP 408, 429 (any code, `insufficient_quota` included) or 5xx; diff over the byte cap; `status != "completed"` (truncated, incomplete); completed but the text is not valid schema JSON | none, plus a `log_warn` that says OpenAI did NOT review this change | `openai: INCOMPLETE (<reason>)` |
| `cached` | `${CACHE_DIR}/openai-<mode>-<DIFF_HASH>` holds `PASS` or `FAIL` plus the rendered review | same as the cached verdict; no call | `openai: cached PASS` / `openai: cached FAIL (blocking)` |

### Decisions

- Andrew, 2026-12-04: an outage (OpenAI down, credit used up, diff too big) lets the change through with a warning.
- Andrew, 2026-12-04: a setup fault blocks, with `override <code>` as his way through.
- Andrew, 2026-12-04: only own-org repos go to OpenAI (#915, merged). Unchanged here.
- No Claude arbiter over an OpenAI BLOCKING finding. "Every reviewer satisfied" includes OpenAI. Disputes go to Andrew via `override <code>`.
- No new convergence machinery in this plan. The commit attempt limit (`review.maxAttempts`, default 5) already caps the loop. Pre-push has no attempt limit; a blocked push needs a changed diff or an override.
- Both PASS and FAIL verdicts are cached by `DIFF_HASH` (which already includes the script's own hash). An identical diff gets the same answer with no call, so re-running cannot re-roll a FAIL into a PASS. Outages and setup faults are never cached.
- OpenAI gets a cold prompt. At commit time it gets `AGENT_PROMPT` without `PRIOR_ROUND_SECTION` (that section carries the Claude code-reviewer's earlier findings). At pre-push it gets `FULL_DIFF_PROMPT` unchanged. Its displayed text goes through `strip_structured_blocking`, which drops both marker lines. Andrew, 2026-12-04: its FIX_NOW findings must still be shown. At commit time they join the Claude reviewers' FIX_NOW pool (`read_fix_now` on the raw OpenAI output, before stripping) and print through `emit_fix_now_entries`, under the same per-commit cap. Like every FIX_NOW finding they never block and are never filed. At pre-push the prompt forbids FIX_NOW, so none are expected.
- Commit-time wait: `review.openaiCommitTimeout`, default `180`, floor `120`. Pre-push keeps `review.openaiTimeout`, default `300`, floor `120`. Measured 2026-12-04 on a 10 KB diff with the strict schema: 15 s and 50 s (1,034 and 3,592 reasoning tokens). The Claude reviewers run in parallel and take 60-120 s, so 180 s stays inside the agent's Bash timeout.
- Rollout: Keychain items do not sync. On every other machine that deploys this config (ARICH-MAC, ASIAGO, MIMOLETTE, TILSIT), own-org commits block as a setup fault until the installer runs there. Andrew, 2026-12-04: the 1Password vault differs between machines, so the block message names the key, not a location. Exact text for the no-key case: `OpenAI review blocked: no key in Keychain service openai-reviewer-api-key. Install the OpenAI reviewer key (1Password item ORAK, field credential): OPENAI_REVIEWER_KEY_OP_REF='op://<vault>/ORAK/credential' bash ~/.claude/scripts/install-openai-reviewer-api-key.sh`. The installer's default ref is not changed.
- `pre-merge-review.sh` is out of scope. The pre-push full-diff review already covers a PR's whole diff. A follow-up plan may add OpenAI there.

## Global Constraints

- Model default stays `gpt-5.5`; `store: false` stays in every request body.
- The key reaches curl only as `-H @-` on stdin, never in argv. Existing tests pin this; keep them.
- `REVIEW_OPENAI_ALLOWED_OWNERS` (readonly, #915) is checked before any key read, in every mode.
- The diff byte cap is the constant `200000`. Remove the `review.openaiMaxDiffBytes` git config read: a tiny cap would turn every review into an outage, which passes.
- `review.openaiTimeout` keeps default `300` with a floor of `120`. `review.openaiMaxOutputTokens` keeps default `16000` with a floor of `8000`. A value below the floor is raised to the floor. Same reason: a tiny value forces an outage.
- Nothing is retried. One curl call per run at most.
- Shell: `shellcheck -S info` clean, no `# shellcheck disable`, no `((x++))`. Code comments obey the 140-char length cap hook.
- One ledger line per curl call, as today.

## Review Focus

1. **The agent turns the gate off.** `REVIEW_OPENAI_DISABLE=1`, `REVIEW_OPENAI_API_BASE`, `REVIEW_OPENAI_CURL_BIN`, `REVIEW_OPENAI_KEY_SERVICE` and `git config review.openai*` are reachable from an agent's Bash command. DISABLE now blocks (Task 1). Task 4 denies the rest in the Bash hook chain.
2. **A truncated answer read as PASS.** Reasoning tokens share `max_output_tokens`. `status: "incomplete"` with a partial JSON text must be `outage`, never `verdict`. Test in Task 1.
3. **A Claude cache hit skips OpenAI.** The full-diff early exit on a cached Claude PASS must also need an OpenAI cached PASS, or the gate disappears on an identical re-push. Test in Task 2.
4. **OpenAI findings hidden by an earlier exit.** When a Claude reviewer blocks first, the OpenAI findings must still print in the same run, so one rework round fixes both. Tests in Tasks 2 and 3.
5. **A finding OpenAI cannot verify.** It sees only the diff. Its BLOCKING claims about external tools go through `downgrade_unverifiable_findings` like the Claude reviewers' claims. Test in Task 2.

---

### Task 1: OpenAI call returns a classified outcome and a structured verdict

**Files:**

- Modify: `hooks/run-review.sh` (OpenAI block, about lines 231-430: config, key read, `openai_review_run`, `openai_review_start`)
- Test: `tests/test_run_review_openai.bats`
- Create: `tests/fixtures/openai-response-blocking.json` (copy of a real `gpt-5.5` strict-schema response, below)

**Interfaces:**

- Produces: `OPENAI_REVIEW_JSON_SCHEMA` (one-line JSON string constant): `REVIEW_JSON_SCHEMA` with `"additionalProperties": false` on both objects and `details` added to the finding's `required`.
- Produces: `openai_review_run <prompt-file> <dir>` writes `<dir>/outcome` (`verdict` | `setup` | `outage`) and either `<dir>/text` (the normalized review: a `__REVIEW_BLOCKING__ true|false` sentinel line, then `VERDICT:` prose) or `<dir>/notice` (one line). Always returns 0.
- Produces: `openai_review_start <prompt>` writes `<dir>/outcome` = `setup` or `outage` itself for every pre-call skip, `notrun` handling unchanged.
- Produces: `openai_review_render <response-file>` prints the normalized review or returns 1. It wraps the parsed text as `{"type":"result","subtype":"success","is_error":false,"result":"","structured_output":<obj>}` and passes it to `normalize_agent_response`. The empty `result` string is required: without it `normalize_agent_response` hands the JSON back unchanged. Checked 2026-12-04 on the fixture below: the wrap yields `__REVIEW_BLOCKING__ true`, `VERDICT: FAIL` and a `SEVERITY: BLOCKING` issue; `output_blocks` returns 0. A PASS object yields `__REVIEW_BLOCKING__ false` and `output_blocks` returns 1.

- [ ] **Step 1: Create the fixture.** Save this exact response as `tests/fixtures/openai-response-blocking.json` (from a live `gpt-5.5` probe on 2026-12-04, trimmed to the fields the script reads):

```json
{"status":"completed","usage":{"input_tokens":128,"output_tokens":322},"output":[{"type":"reasoning","summary":[]},{"type":"message","content":[{"type":"output_text","text":"{\"verdict\":\"FAIL\",\"blocking\":true,\"findings\":[{\"severity\":\"BLOCKING\",\"location\":\"foo.sh:2\",\"issue\":\"Unsafe deletion when DIR is empty or unset\",\"details\":\"If DIR is empty, \\\"$DIR\\\"/ becomes /, so this can run rm -rf /.\"}]}"}]}]}
```

- [ ] **Step 2: Write the failing tests** in `tests/test_run_review_openai.bats`. Change the default mock `resp.json` in `setup()` to a completed PASS: text `{"verdict":"PASS","blocking":false,"findings":[]}`.

```bash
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
```

Flip these existing cases to the new outcomes (same test names, new assertions): `no key` → exit 1, log `openai: BLOCKED (setup: no key in Keychain service openai-reviewer-api-key ...)`; `key exists but unreadable` → exit 1, notice still names the fix; `curl missing` → exit 1; `REVIEW_OPENAI_DISABLE=1` → exit 1, key never read, log `openai: BLOCKED (setup: REVIEW_OPENAI_DISABLE=1)`; `diff over the byte cap` → exit 0 with `INCOMPLETE`; `timeout` → exit 0 with `INCOMPLETE`; `credit used up` → exit 0, keep the "credit used up" text inside the INCOMPLETE line; `other HTTP error` (500) → exit 0 INCOMPLETE; `2xx with .error set` → setup (exit 1); `empty answer` → outage. The no-key and unreadable cases also need an assertion that the run printed `override` (the existing EXIT trap issues the code).

- [ ] **Step 3: Run them and confirm they fail**

Run: `bats tests/test_run_review_openai.bats`
Expected: the new and flipped cases fail; the key-on-stdin, ledger and allowlist cases still pass.

- [ ] **Step 4: Implement.** In `openai_review_run`: add `text: {format: {type: "json_schema", name: "code_review", strict: true, schema: $schema}}` to the body (`--argjson schema "${OPENAI_REVIEW_JSON_SCHEMA}"`); classify per the Outcomes table; on 2xx + completed call `openai_review_render`. In `openai_review_start`: every pre-call skip writes its outcome. Remove the `review.openaiMaxDiffBytes` read; apply the floors. Delete `REVIEW_OPENAI_DISABLE` from the key-read condition so DISABLE reaches `openai_review_start` and becomes a setup fault. The key is now read in commit mode too (Task 3 needs it): drop the `REVIEW_MODE == full-diff` condition from the key read, keep the owner and DISABLE conditions.

- [ ] **Step 5: Run the file again**

Run: `bats tests/test_run_review_openai.bats`
Expected: every case passes. Then `shellcheck -S info hooks/run-review.sh` shows no finding on a changed line.

- [ ] **Step 6: Commit** `feat(review): classify OpenAI outcomes and ask for a structured verdict`

### Task 2: OpenAI gates the pre-push full-diff review

**Files:**

- Modify: `hooks/run-review.sh` (`openai_review_finish`, full-diff block about lines 3768-3900)
- Test: `tests/test_run_review_openai.bats`

**Interfaces:**

- Consumes: `<dir>/outcome`, `<dir>/text`, `<dir>/notice` from Task 1.
- Produces: `openai_review_finish` sets the global `OPENAI_GATE` to `pass` | `block` | `setup` | `incomplete` | `notrun`, keeps the raw normalized text (markers included) in the global `OPENAI_OUTPUT`, prints the review through `strip_structured_blocking` under `=== OPENAI REVIEW (<model>) ===` (or `=== OPENAI REVIEW (<model>, cached) ===` for a cached verdict, which prints the stored text), writes the review-log line from the Outcomes table, and on `pass` or `block` writes the verdict (`PASS` or `FAIL`) on line 1 and the raw normalized text after it to `${CACHE_DIR}/openai-${REVIEW_MODE}-${DIFF_HASH}`. On a later run with that file, it skips the call, sets the gate from line 1, and prints the stored text. Returns 0.
- Produces: `openai_review_cached_pass` returns 0 when that cache file holds `PASS` (or the owner is not allowed), else 1.

- [ ] **Step 1: Write the failing tests**

```bash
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

@test "full-diff: approved override lets an OpenAI block through once" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_full_diff
  [ "$status" -eq 1 ]
  code=$(sed -n 's/^override-code: //p' "${EXPECTED_LOG}" | tail -1)
  rec="${FAKE_HOME}/.claude/gate-review/review-overrides/${code}"
  pending=$(ls "${FAKE_HOME}"/.local/state/claude-review/review-overrides/pending/"${code}")
  mkdir -p "${rec%/*}"
  { cat "${pending}"; printf 'approved=%s\n' "$(date +%s)"; } >"${rec}"
  run _run_full_diff
  [ "$status" -eq 0 ]
}
```

The override test needs `REVIEW_STATE_DIR` unset so it resolves under `FAKE_HOME`; check `apply_override` and `tests/test_review_override_hook.bats` for the exact record fields before writing it, and match them.

Flip `success + adversarial PASS` to assert the new header `=== OPENAI REVIEW (gpt-5.5) ===` (no "advisory").

- [ ] **Step 2: Run them and confirm they fail** — `bats tests/test_run_review_openai.bats`, the new cases fail.

- [ ] **Step 3: Implement.** Call `openai_review_finish` right after the adversarial output is displayed (already the case) and before the verdict branches. The cache-hit early exit at the top of the block also needs `openai_review_cached_pass`; on a Claude hit with no OpenAI hit, skip the Claude call (its cache answers) and still run OpenAI. The verdict branches: a Claude block keeps its message; then `block` → `log_error "OpenAI review found blocking issues"`, exit 1; `setup` → `log_error` with the notice, exit 1; `incomplete` → `log_warn "OpenAI review INCOMPLETE (<reason>) - OpenAI did NOT review this branch"`, no exit change. Apply `downgrade_unverifiable_findings "<text>" "${REVIEWED_PATHS}"` before `output_blocks`.

- [ ] **Step 4: Run the file again** — all pass. Also run `bats tests/test_review_override_hook.bats tests/test_run_review_timeout_reporting.bats` (they cover the full-diff path and the override); expected: pass.

- [ ] **Step 5: Commit** `feat(review): OpenAI findings block the pre-push review`

### Task 3: OpenAI gates the commit review (whole-diff and chunked paths)

**Files:**

- Modify: `hooks/run-review.sh` (commit-mode whole-diff path about lines 4330-4700; chunked dispatch about line 3692 and the chunked review function about lines 2640-3180)
- Test: `tests/test_run_review_openai.bats` (commit-mode cases), `tests/test_run_review_chunked.bats` (one case)

**Interfaces:**

- Consumes: `openai_review_start`, `openai_review_finish`, `OPENAI_GATE`, `openai_review_cached_pass` from Tasks 1-2.
- Produces: nothing new for later tasks.

- [ ] **Step 1: Write the failing tests.** Add a `_run_commit` helper next to `_run_full_diff` (staged diff on stdin, no `--mode`, same env as the existing "commit mode never reads the OpenAI key" case). Replace that case.

```bash
@test "commit: OpenAI is called once with the commit prompt" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_commit
  [ "$status" -eq 0 ]
  [ "$(_curl_calls)" -eq 1 ]
  jq -e '(.input | contains("echo again"))' "${MOCK_DIR}/body-seen.json"
}

@test "commit: the OpenAI prompt is cold (no prior-round section) and uses the commit wait" {
  touch "${MOCK_DIR}/has-openai-key"
  run _run_commit
  ! jq -e '.input | test("PRIOR ROUND"; "i")' "${MOCK_DIR}/body-seen.json" || false
  grep -qE -- '--max-time 180( |$)' "${MOCK_DIR}/curl-argv"
}

@test "commit: OpenAI BLOCKING + both Claude reviewers PASS: commit rejected" {
  touch "${MOCK_DIR}/has-openai-key"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_commit
  [ "$status" -eq 1 ]
  [[ "$output" == *"OpenAI review found blocking issues - commit rejected"* ]]
  grep -qF 'openai: FAIL (blocking)' "${EXPECTED_LOG}"
  grep -qF 'attempts: 1 of 5' "${EXPECTED_LOG}"
}

@test "commit: Claude BLOCKING: OpenAI findings still printed in the same run" {
  touch "${MOCK_DIR}/has-openai-key" "${MOCK_DIR}/claude-block"
  cp "${BATS_TEST_DIRNAME}/fixtures/openai-response-blocking.json" "${MOCK_DIR}/resp.json"
  run _run_commit
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unsafe deletion when DIR is empty or unset"* ]]
}

@test "commit: OpenAI FIX_NOW finding is printed and does not block" {
  touch "${MOCK_DIR}/has-openai-key"
  _openai_answer '{"verdict":"PASS","blocking":false,"findings":[{"severity":"FIX_NOW","location":"foo.sh:2","issue":"comment restates the code","details":"drop it"}]}'
  run _run_commit
  [ "$status" -eq 0 ]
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
}

@test "commit: no key: commit rejected as a setup fault" {
  run _run_commit
  [ "$status" -eq 1 ]
  grep -qF 'openai: BLOCKED (setup: no key' "${EXPECTED_LOG}"
}

@test "commit: owner not allowed: no key read, no call, commit allowed" {
  touch "${MOCK_DIR}/has-openai-key"
  _set_origin git@github.com:some-employer/service.git
  run _run_commit
  [ "$status" -eq 0 ]
  ! grep -q 'openai-reviewer-api-key' "${MOCK_DIR}/security-calls" || false
  [ "$(_curl_calls)" -eq 0 ]
}
```

The `claude` mock answers PASS for both Claude reviewers, so a commit run reaches the success point. Check the exact heading `PRIOR_ROUND_SECTION` uses and assert on that string instead of `PRIOR ROUND` if it differs; seed a round-history file first so the section is non-empty for the Claude prompt.

In `tests/test_run_review_chunked.bats`, one case: a diff that takes the chunked path with an OpenAI BLOCKING response exits 1 and makes exactly one curl call for the whole diff (reuse that file's setup; add the `security`/`curl` mocks and an allowed `origin`).

- [ ] **Step 2: Run them and confirm they fail.**

- [ ] **Step 3: Implement.** Build `OPENAI_COMMIT_PROMPT` the same way as `AGENT_PROMPT` minus `${PRIOR_ROUND_SECTION}`. `AGENT_PROMPT` is built at about line 4293, after the chunked path has already exited (about line 3701), so the chunked path needs the OpenAI prompt built before its dispatch; put the prompt text in one helper both paths call. Read `review.openaiCommitTimeout` (default 180, floor 120) and use it in commit mode. Whole-diff path: `openai_review_start "${OPENAI_COMMIT_PROMPT}"` just before the parallel Claude dispatch; `openai_review_finish` right after the Claude outputs are displayed (before the FIX_NOW block and before any verdict exit). Record the gate; at the success point (just before `log_success "Review passed ..."`), `block` and `setup` exit 1 with `log_error "OpenAI review found blocking issues - commit rejected"` (or the setup notice). Every earlier Claude-driven `exit 1` stays as it is: OpenAI's text is already printed by then. Add `read_fix_now "${OPENAI_OUTPUT}"` to the `_FIX_NOW_ENTRIES` pool next to the two Claude reviewers (`OPENAI_OUTPUT` is the raw normalized text `openai_review_finish` keeps, markers included; empty when the gate is not `pass`/`block`). Chunked path: start OpenAI once on the whole `DIFF` (with `OPENAI_COMMIT_PROMPT`) before chunk dispatch, finish after the chunk summary, same gate before its pass exit. OpenAI is never sent to the arbiter and never resets round history.

- [ ] **Step 4: Run** `bats tests/test_run_review_openai.bats tests/test_run_review_chunked.bats tests/test_run_review_attempt_limit.bats`. Expected: pass.

- [ ] **Step 5: Commit** `feat(review): OpenAI findings block the commit review`

### Task 4: Agents cannot switch the OpenAI gate off

**Files:**

- Modify: `scripts/hook-block-no-verify.sh` (it already owns "review bypass" denials: `--no-verify`, `SKIP=`)
- Test: `scripts/tests/test-hook-block-no-verify-openai.sh` (new; same style as `scripts/tests/test-hook-short-no-verify-scope.sh`)
- Modify: `docs/INFRASTRUCTURE.md` (the OpenAI paragraph and the hook-chain list), `docs/CODE-REVIEW.md` (one line: OpenAI is a blocking reviewer; dispute path is `override <code>`)

**Interfaces:**

- Consumes: the existing `_sep`, `_wrap` and `_aval` regex parts in that file.

- [ ] **Step 1: Write the failing test.** Feed hook JSON `{"tool_input":{"command":"..."}}` and assert exit 2 and a `BLOCKED:` line for:
  - `REVIEW_OPENAI_DISABLE=1 git commit -m x`
  - `env REVIEW_OPENAI_API_BASE=http://127.0.0.1:9 git push origin b`
  - `export REVIEW_OPENAI_CURL_BIN=/tmp/fake; git commit -m x`
  - `git config review.openaiModel gpt-4o-mini`
  - `git -C /r config --global review.openaiTimeout 1`
  
  and exit 0 for:
  - `git commit -m "mention REVIEW_OPENAI_DISABLE in a message"`
  - `git config --get review.openaiModel`
  - `bats tests/test_run_review_openai.bats`

- [ ] **Step 2: Run it** — `bash scripts/tests/test-hook-block-no-verify-openai.sh`; expected FAIL on the deny cases.

- [ ] **Step 3: Implement** two denials in `scripts/hook-block-no-verify.sh`: a `REVIEW_OPENAI_[A-Z_]+=` assignment in command position (reuse `_sep`/`_wrap`), and a `git ... config` that sets (not `--get`/`--list`) a `review.openai` key. Message: `🛑 BLOCKED: this switches off the OpenAI review gate. Ask Andrew; his way through a block is override <code>.` Log to `~/.claude/blocked-commands.log` like the other denials.

- [ ] **Step 4: Run** the new test and `bash scripts/tests/test-hook-short-no-verify-scope.sh`. Expected: pass.

- [ ] **Step 5: Update the two docs**, then commit `feat(hooks): deny agent commands that switch off the OpenAI review`.

---

## After the last task

1. One live check. The git hooks run the deployed `~/.claude/hooks/run-review.sh` (main), not the worktree copy, so call the worktree script directly: pipe a small diff that adds an unguarded `rm -rf "$DIR"/` line to a scratch script into `bash <worktree>/hooks/run-review.sh --mode=full-diff`, run from the worktree. Nothing is executed; the diff is only reviewed. Expect an OpenAI BLOCKING finding and exit 1, and one `http:200` `openai-api` ledger row.
2. Open one PR with all four commits. CI runs the full suite.
3. Follow-up, separate plan: OpenAI in `pre-merge-review.sh`.
