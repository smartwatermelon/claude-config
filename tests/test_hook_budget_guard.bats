#!/usr/bin/env bats
# Tests for ~/.claude/scripts/hook-budget-guard.sh
#
# The guard is a spend circuit-breaker on Stop and SubagentStop, built after
# session 91ef0da0 (huddle-transcribe, 2026-08-31) cost $42.04 with no loop
# present -- 51.2M cache-read tokens against 271K output, a 189:1 ratio.
#
# WHAT THESE TESTS ARE DEFENDING (the tripwires that matter):
#
#   1. The dedup MUST hold. The transcript stores retried/streamed requests
#      under a repeated requestId (65 twice, 17 three times in 91ef0da0). If
#      dedup breaks, the guard silently fires at ~half its stated ceiling and
#      starts blocking cheap sessions. "dedup: repeated requestId counted
#      once" is the canary -- it is written so it FAILS if the group_by is
#      removed, rather than passing for the wrong reason.
#
#   2. The release valve MUST hold. Claude Code caps consecutive
#      Stop/SubagentStop blocks at CLAUDE_CODE_STOP_HOOK_BLOCK_CAP??8
#      (verified in the v2.1.252 binary; the cap covers BOTH events). If the
#      hook ignores stop_hook_active it gets overridden by the harness -- the
#      block stops working precisely when it is needed -- and each wasted
#      block costs a full-context turn, making the guard itself the leak.
#
#   3. Every failure path MUST fail OPEN. A budget guard that crashes into a
#      block would halt all work in every repo. Unreadable, missing, empty,
#      truncated, and non-JSON inputs all have to exit 0.
#
# Run: bats ~/.claude/tests/test_hook_budget_guard.bats

HOOK="${BATS_TEST_DIRNAME}/../scripts/hook-budget-guard.sh"

setup() {
  # Hermetic: tests that assert a DEFAULT ceiling must not inherit an override
  # exported by the caller's shell (claude-config#591).
  unset BUDGET_SUBAGENT_TOKENS BUDGET_SESSION_TOKENS
  TMPD="$(mktemp -d)"
}

teardown() {
  rm -rf "${TMPD}"
}

# Write a transcript of N entries, each carrying `tokens` cache-read tokens
# under a DISTINCT requestId. Total spend is therefore n * tokens.
_write_transcript() {
  local path="$1" n="$2" tokens="$3" i
  : >"${path}"
  for ((i = 1; i <= n; i++)); do
    jq -nc --arg r "req-${i}" --argjson t "${tokens}" \
      '{requestId:$r, message:{usage:{cache_read_input_tokens:$t}}}' >>"${path}"
  done
}

_stop_input() {
  jq -nc --arg p "$1" --argjson active "${2:-false}" \
    '{hook_event_name:"Stop", transcript_path:$p, stop_hook_active:$active}'
}

_subagent_input() {
  jq -nc --arg p "$1" --argjson active "${2:-false}" \
    '{hook_event_name:"SubagentStop", agent_type:"general-purpose",
      agent_transcript_path:$p, stop_hook_active:$active}'
}

# --- Stop: hard ceiling ------------------------------------------------------

@test "stop: blocks when main-thread spend exceeds the ceiling" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000 # 10,000
  run env BUDGET_SESSION_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/t.jsonl")'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'SESSION BUDGET EXCEEDED'* ]]
}

@test "stop: allows when spend is under the ceiling" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000 # 10,000, under the 90% notice
  run env BUDGET_SESSION_TOKENS=20000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/t.jsonl")'"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "stop: block message routes to the user and a fresh session" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000
  run env BUDGET_SESSION_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/t.jsonl")'"
  # A budget block that reads as "try harder" would deepen the hole it is
  # digging out of. It must route to the human and to a fresh session.
  [[ "${output}" == *'hand the user the decision'* ]]
  [[ "${output}" == *'once per compaction segment'* ]]
  [[ "${output}" == *'FRESH session'* ]]
}

# --- Stop: below the ceiling -------------------------------------------------

@test "stop: below the ceiling prints nothing, even past the old warn knob" {
  # The advisory "Session spend" line was removed on 2026-12-07 (owner's
  # call: no useful information). BUDGET_SESSION_WARN_TOKENS is set low on
  # purpose, to prove the old knob no longer produces output.
  _write_transcript "${TMPD}/t.jsonl" 10 1000 # 10,000
  run env BUDGET_SESSION_TOKENS=99999999 BUDGET_SESSION_WARN_TOKENS=5000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/t.jsonl")' 2>&1"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

# --- SubagentStop ------------------------------------------------------------

@test "subagent: blocks when one agent exceeds its ceiling" {
  _write_transcript "${TMPD}/a.jsonl" 10 1000 # 10,000
  run env BUDGET_SUBAGENT_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/a.jsonl")'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'SUBAGENT BUDGET EXCEEDED'* ]]
  [[ "${output}" == *'general-purpose'* ]]
}

@test "subagent: allows an agent under its ceiling" {
  _write_transcript "${TMPD}/a.jsonl" 3 1000 # 3,000
  run env BUDGET_SUBAGENT_TOKENS=5000 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/a.jsonl")'"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "subagent: block message forbids re-dispatching a replacement agent" {
  _write_transcript "${TMPD}/a.jsonl" 10 1000
  run env BUDGET_SUBAGENT_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/a.jsonl")'"
  # The 91ef0da0 pattern: kill/finish an agent, immediately dispatch another
  # cold one that re-reads ~40K of instructions before doing any work.
  [[ "${output}" == *'re-dispatch'* ]]
}

@test "subagent: block message tells the agent to repeat its report verbatim" {
  # Exit 2 on SubagentStop goes to the SUBAGENT, and its reply replaces its
  # final report. The earlier message asked parent-directed questions; the
  # agent answered them and the report was lost. The message must keep the
  # report and must not invite more work.
  _write_transcript "${TMPD}/a.jsonl" 10 1000
  run env BUDGET_SUBAGENT_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/a.jsonl")'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'repeated word for word'* ]]
  [[ "${output}" == *'do not call any tools'* ]]
  [[ "${output}" == *'Budget: this agent spent'* ]]
  # The old parent-directed questions must not come back.
  [[ "${output}" != *'answer these in your next message'* ]]
}

@test "subagent: does not consult the main-thread ceiling" {
  # Cross-wiring the two ceilings would make a cheap agent trip the session
  # limit, or vice versa. Session ceiling is set to 1 here and must be inert.
  _write_transcript "${TMPD}/a.jsonl" 3 1000
  run env BUDGET_SUBAGENT_TOKENS=5000 BUDGET_SESSION_TOKENS=1 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/a.jsonl")'"
  [ "${status}" -eq 0 ]
}

# --- The release valve (harness block cap) -----------------------------------

@test "release valve: stop_hook_active=true allows Stop even at ceiling 1" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000
  run env BUDGET_SESSION_TOKENS=1 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/t.jsonl" true)'"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "release valve: stop_hook_active=true allows SubagentStop at ceiling 1" {
  _write_transcript "${TMPD}/a.jsonl" 10 1000
  run env BUDGET_SUBAGENT_TOKENS=1 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/a.jsonl" true)'"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

# --- Dedup: the load-bearing tripwire ---------------------------------------

@test "dedup: repeated requestId is counted once, not N times" {
  # Three entries, one requestId, 1000 tokens each. True spend is 1000.
  # Ceiling 1500 therefore must ALLOW. If dedup regresses, the sum becomes
  # 3000, 3000 > 1500, and this test fails with a block -- which is exactly
  # the alarm we want, because a silent 3x overcount would fire the guard on
  # sessions that spent nothing unusual.
  : >"${TMPD}/dup.jsonl"
  for i in 1 2 3; do
    jq -nc --arg u "u${i}" \
      '{requestId:"req-DUP", uuid:$u, message:{usage:{cache_read_input_tokens:1000}}}' \
      >>"${TMPD}/dup.jsonl"
  done
  run env BUDGET_SESSION_TOKENS=1500 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/dup.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "dedup: the deduped total is still counted (guard is not dead)" {
  # Same fixture as above against a ceiling of 900. A guard that returned 0
  # for everything would pass the previous test for the wrong reason; this
  # pins the other side, so the pair together prove the value is 1000.
  : >"${TMPD}/dup.jsonl"
  for i in 1 2 3; do
    jq -nc --arg u "u${i}" \
      '{requestId:"req-DUP", uuid:$u, message:{usage:{cache_read_input_tokens:1000}}}' \
      >>"${TMPD}/dup.jsonl"
  done
  run env BUDGET_SESSION_TOKENS=900 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/dup.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "dedup: distinct requestIds still sum" {
  _write_transcript "${TMPD}/d.jsonl" 3 1000 # 3 distinct ids -> 3000
  run env BUDGET_SESSION_TOKENS=2500 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/d.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "dedup: entries lacking requestId fall back to uuid, counted once each" {
  # No requestId at all. Both entries must count (distinct uuids), so 2000
  # exceeds a 1500 ceiling. If the fallback dropped them, spend would read 0
  # and the guard would never fire on this shape of transcript.
  {
    jq -nc '{uuid:"x1", message:{usage:{cache_read_input_tokens:1000}}}'
    jq -nc '{uuid:"x2", message:{usage:{cache_read_input_tokens:1000}}}'
  } >"${TMPD}/nr.jsonl"
  run env BUDGET_SESSION_TOKENS=1500 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/nr.jsonl")'"
  [ "${status}" -eq 2 ]
}

# --- Token accounting -------------------------------------------------------

@test "accounting: sums all four usage fields, not just cache_read" {
  # 250 each across the four fields = 1000 total, over a 900 ceiling.
  jq -nc '{requestId:"r1", message:{usage:{
      cache_read_input_tokens:250, cache_creation_input_tokens:250,
      input_tokens:250, output_tokens:250}}}' >"${TMPD}/four.jsonl"
  run env BUDGET_SESSION_TOKENS=900 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/four.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "accounting: entries with no usage object are ignored" {
  {
    jq -nc '{requestId:"r1", message:{usage:{cache_read_input_tokens:1000}}}'
    jq -nc '{requestId:"r2", message:{role:"user", content:"hi"}}'
    jq -nc '{type:"system", subtype:"info"}'
  } >"${TMPD}/mixed.jsonl"
  run env BUDGET_SESSION_TOKENS=1500 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/mixed.jsonl")'"
  [ "${status}" -eq 0 ]
}

# --- Fail-open paths --------------------------------------------------------

@test "fail-open: truncated final line still counts the complete entries" {
  # The transcript is written live and is NOT guaranteed flushed when the
  # hook fires, so a half-written last line is the normal case, not an edge.
  jq -nc '{requestId:"r1", message:{usage:{cache_read_input_tokens:9000}}}' \
    >"${TMPD}/tr.jsonl"
  printf 'not json at all\n' >>"${TMPD}/tr.jsonl"
  printf '{"requestId":"r2","message":{"usage":{"cache_read_' >>"${TMPD}/tr.jsonl"
  run env BUDGET_SESSION_TOKENS=8000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/tr.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "fail-open: missing transcript file allows the stop" {
  run bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/does-not-exist.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "fail-open: absent transcript_path allows the stop" {
  run bash -c "\"${HOOK}\" <<<'{\"hook_event_name\":\"Stop\"}'"
  [ "${status}" -eq 0 ]
}

@test "fail-open: SubagentStop without agent_transcript_path allows" {
  run bash -c "\"${HOOK}\" <<<'{\"hook_event_name\":\"SubagentStop\",\"agent_type\":\"x\"}'"
  [ "${status}" -eq 0 ]
}

@test "fail-open: empty transcript file allows the stop" {
  : >"${TMPD}/empty.jsonl"
  run bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/empty.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "fail-open: empty stdin neither hangs nor blocks" {
  run bash -c "\"${HOOK}\" </dev/null"
  [ "${status}" -eq 0 ]
}

@test "fail-open: unknown hook event is a no-op" {
  run bash -c "\"${HOOK}\" <<<'{\"hook_event_name\":\"PostToolUse\"}'"
  [ "${status}" -eq 0 ]
}

@test "fail-open: non-JSON stdin does not block" {
  run bash -c "\"${HOOK}\" <<<'garbage not json'"
  [ "${status}" -eq 0 ]
}

# --- Compaction resets the live count ---------------------------------------
#
# Compaction rewrites the context in place -- same session, same transcript --
# and leaves every pre-compaction `usage` entry on disk. A guard that sums the
# whole file therefore bills the session for context it no longer holds, and
# tightens as the operator does the one thing that relieves the pressure.
# Auto-compaction makes it worse: the harness compacts on its own, so the
# penalty lands without the operator choosing anything.

_boundary() {
  jq -nc --arg t "${1:-auto}" \
    '{type:"system", subtype:"compact_boundary",
      compactMetadata:{trigger:$t, preTokens:167127, postTokens:11604}}'
}

@test "compaction: spend before the boundary does not count toward the block" {
  # 10 x 1000 before, 2 x 1000 after. Live spend is 2,000, lifetime 12,000.
  # Against a 9,000 ceiling the pre-compaction guard blocks; this must allow.
  _write_transcript "${TMPD}/pre.jsonl" 10 1000
  _boundary >>"${TMPD}/pre.jsonl"
  jq -nc '{requestId:"post-1", message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/pre.jsonl"
  jq -nc '{requestId:"post-2", message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/pre.jsonl"
  run env BUDGET_SESSION_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/pre.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "compaction: spend AFTER the boundary still blocks (guard is not dead)" {
  # Pins the other side of the reset. Without this, a bug that returned 0 for
  # every compacted transcript would pass the test above for the wrong reason.
  _write_transcript "${TMPD}/post.jsonl" 2 1000
  _boundary >>"${TMPD}/post.jsonl"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    jq -nc --arg r "after-${i}" \
      '{requestId:$r, message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/post.jsonl"
  done
  run env BUDGET_SESSION_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/post.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "compaction: only the LAST boundary counts when a session compacts twice" {
  _write_transcript "${TMPD}/two.jsonl" 10 1000
  _boundary >>"${TMPD}/two.jsonl"
  local i
  for i in 1 2 3 4 5; do
    jq -nc --arg r "mid-${i}" \
      '{requestId:$r, message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/two.jsonl"
  done
  _boundary >>"${TMPD}/two.jsonl"
  jq -nc '{requestId:"last", message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/two.jsonl"
  # Live spend is 1,000 -- only what follows the second boundary.
  run env BUDGET_SESSION_TOKENS=1500 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/two.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "compaction: a manual /compact resets exactly as an auto one does" {
  # trigger is "manual" or "auto"; the guard reads only the subtype. If it
  # ever starts filtering on trigger, this fails.
  _write_transcript "${TMPD}/man.jsonl" 10 1000
  _boundary manual >>"${TMPD}/man.jsonl"
  jq -nc '{requestId:"p1", message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/man.jsonl"
  run env BUDGET_SESSION_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/man.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "compaction: an uncompacted transcript is unaffected by the split" {
  # The no-boundary path must behave exactly as before, or this fix would
  # have silently changed every session that never compacts.
  _write_transcript "${TMPD}/none.jsonl" 10 1000
  run env BUDGET_SESSION_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/none.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "compaction: dedup survives the boundary split" {
  # A requestId repeated on both sides of a boundary must count once within
  # the live window -- dedup runs after the split, not before it.
  _boundary >"${TMPD}/dedup.jsonl"
  local i
  for i in 1 2 3; do
    jq -nc --arg u "u${i}" \
      '{requestId:"req-DUP", uuid:$u, message:{usage:{cache_read_input_tokens:1000}}}' \
      >>"${TMPD}/dedup.jsonl"
  done
  run env BUDGET_SESSION_TOKENS=1500 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/dedup.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "compaction: lifetime spend is still reported when it differs" {
  # The reset must not HIDE the number, only stop it from triggering.
  _write_transcript "${TMPD}/rep.jsonl" 20 1000
  _boundary >>"${TMPD}/rep.jsonl"
  local i
  for i in 1 2 3 4 5 6; do
    jq -nc --arg r "r${i}" \
      '{requestId:$r, message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/rep.jsonl"
  done
  # Live 6,000 is over a 5,000 ceiling, so the block message carries both.
  run env BUDGET_SESSION_TOKENS=5000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/rep.jsonl")'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'lifetime'* ]]
  [[ "${output}" == *'since last compaction'* ]]
}

@test "compaction: the boundary entry itself is excluded from the live window" {
  # Off-by-one pin on the load-bearing index arithmetic. The replay fixture
  # would survive a one-entry error, so this poisons the boundary entry with a
  # usage payload it must never contribute: live spend has to read exactly
  # 1,000, not 8,777. Real boundaries carry no usage object, hence the
  # synthetic one here.
  {
    jq -nc '{requestId:"before", message:{usage:{cache_read_input_tokens:5000}}}'
    jq -nc '{type:"system", subtype:"compact_boundary",
             message:{usage:{cache_read_input_tokens:7777}}}'
    jq -nc '{requestId:"after", message:{usage:{cache_read_input_tokens:1000}}}'
  } >"${TMPD}/ob.jsonl"
  run env BUDGET_SESSION_TOKENS=1500 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/ob.jsonl")'"
  [ "${status}" -eq 0 ]

  # And the other side: 1,000 must still be counted, not silently zeroed.
  run env BUDGET_SESSION_TOKENS=900 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/ob.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "compaction: SubagentStop is unaffected (subagents do not compact)" {
  _write_transcript "${TMPD}/ag.jsonl" 10 1000
  run env BUDGET_SUBAGENT_TOKENS=9000 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/ag.jsonl")'"
  [ "${status}" -eq 2 ]
}

# --- Replay of the real auto-compacted session ------------------------------
#
# Same rationale as the incident fixtures below: the claim "this fix turns
# 18.5M into 5.4M" was verified against a real transcript that exists on one
# machine and cannot be committed. tests/fixtures/compaction/ holds a
# sanitized replay -- usage numbers and the boundary shape only, every content
# field stripped -- reproducing huddle-transcribe 639e5534 (2026-09-08,
# trigger auto, 167,127 -> 11,604 tokens).
#
# Verified before the fix was written: the unmodified guard reported 18.5M on
# this fixture and emitted the soft warn, matching the real transcript exactly.

COMPACT_FIXTURE="${BATS_TEST_DIRNAME}/fixtures/compaction/session-auto-compacted.jsonl"

@test "compaction replay: the real session drops from 18.5M to 5.4M" {
  # Ceiling between the two figures: the old whole-file count blocks here, the
  # post-boundary count does not. This is the bug, pinned against real data.
  run env BUDGET_SESSION_TOKENS=10000000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${COMPACT_FIXTURE}")'"
  [ "${status}" -eq 0 ]
}

@test "compaction replay: the real session is silent at the shipped defaults" {
  # This session once warned on every turn while carrying 5.4M of a 25M
  # budget. At the shipped defaults it must print nothing.
  run bash -c "\"${HOOK}\" <<<'$(_stop_input "${COMPACT_FIXTURE}")'"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "compaction replay: the fixture still blocks below its live spend" {
  # Guards against a fixture that reads as 0 and passes the two tests above
  # for the wrong reason. 5.4M live must exceed a 5M ceiling.
  run env BUDGET_SESSION_TOKENS=5000000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${COMPACT_FIXTURE}")'"
  [ "${status}" -eq 2 ]
}

# --- Regression pin against the real incident -------------------------------

@test "incident 91ef0da0: default subagent ceiling would have caught the 19.2M agent" {
  # The fix agent spent 19.2M. This pins the DEFAULT, so a future retune that
  # lets the 19.2M agent through fails here.
  _write_transcript "${TMPD}/big.jsonl" 20 1000000 # 20M
  run bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/big.jsonl")'"
  [ "${status}" -eq 2 ]

  # 7M is the top of normal PR-building work (30-45 requests at 80-150K
  # context, measured 2026-10-08). The 10M default exists to let this shape
  # through; the 2.3M default it replaced blocked it.
  _write_transcript "${TMPD}/normal.jsonl" 7 1000000 # 7M
  run bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/normal.jsonl")'"
  [ "${status}" -eq 0 ]
}

@test "default subagent ceiling is the measured 10M runaway catch, not a round guess" {
  # Pins the retune. Measured 2026-10-08 across 326 transcripts: p95 6.85M,
  # p99 15.8M; 10M trips on 9 of 326. A retune must move this number
  # deliberately, with its own measurement.
  _write_transcript "${TMPD}/under.jsonl" 1 9990000 # just under 10M
  run bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/under.jsonl")'"
  [ "${status}" -eq 0 ]

  _write_transcript "${TMPD}/over.jsonl" 1 10010000 # just over 10M
  run bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/over.jsonl")'"
  [ "${status}" -eq 2 ]
}

@test "default session ceiling is 60M" {
  # Raised from 30M on 2026-11-30 (owner's decision).
  _write_transcript "${TMPD}/under.jsonl" 1 59990000 # just under 60M
  run bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/under.jsonl")'"
  [ "${status}" -eq 0 ]

  _write_transcript "${TMPD}/over.jsonl" 1 60010000 # just over 60M
  run bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/over.jsonl")'"
  [ "${status}" -eq 2 ]
}

# --- Portable replay of the incident (no machine-local state required) -------
#
# WHY THESE FIXTURES EXIST. The claim "this guard would have blocked the one
# runaway agent and left the other four alone" was originally verified against
# the real subagent transcripts under ~/.claude/projects/. Those exist on
# exactly one machine and are not committable (they contain session content).
# On any other checkout the central claim of this guard would have been
# unverifiable -- taken on faith from a commit message.
#
# tests/fixtures/incident-91ef0da0/ holds five synthetic transcripts, one per
# agent from the measured session, whose requestId-deduped totals reproduce
# the real per-agent spend (19.4M / 3.7M / 3.2M / 2.2M / 1.7M). Each also
# carries one duplicated requestId, mirroring how the real transcript stores
# retried requests, so the fixtures exercise dedup as well as the thresholds.
#
# Confirmed equivalent: running the guard against the real transcripts and
# against these fixtures produces identical verdicts at the 5M default.

FIXTURES="${BATS_TEST_DIRNAME}/fixtures/incident-91ef0da0"

@test "incident replay: only the runaway agent is blocked at the 10M default" {
  local blocked=0 allowed=0 f
  for f in "${FIXTURES}"/*.jsonl; do
    run bash -c "\"${HOOK}\" <<<'$(_subagent_input "${f}")'"
    if [ "${status}" -eq 2 ]; then
      blocked=$((blocked + 1))
    else
      allowed=$((allowed + 1))
    fi
  done
  # At the 10M ceiling, one of the five incident agents is over budget
  # (19.4M fix) and four are under (3.7M security, 3.2M build-2,
  # 2.2M adversarial, 1.7M build-1).
  #
  # History: 5M blocked only the 19.4M agent; 2.3M (2026-09-02) widened the
  # net to the 3.7M and 3.2M agents as "over five minutes of work". That
  # wider net tripped on 31% of all agents measured on 2026-10-08, and each
  # trip lost the agent's report, so 10M returns to a runaway detector.
  # 3-4M is ordinary review and build work.
  #
  # If a retune makes blocked 0, the guard has stopped catching the incident
  # it was built for.
  [ "${blocked}" -eq 1 ]
  [ "${allowed}" -eq 4 ]
}

@test "incident replay: the runaway agent is the fix-findings agent" {
  run bash -c "\"${HOOK}\" <<<'$(_subagent_input "${FIXTURES}/agent-a78eb5a7-fix-findings.jsonl")'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'19.4M'* ]]
}

@test "incident replay: agents doing ordinary work are left alone" {
  # A guard that blocks agents doing their job at reasonable cost is worse
  # than no guard: it trains the operator to raise the ceiling permanently.
  #
  # At 10M that set is every agent except the 19.4M fix-findings runaway.
  for f in agent-a360be39-security-reviewer agent-aa023f3a-build-2 \
    agent-a962c964-adversarial agent-a6447e0d-build-1-killed; do
    # The guard fails open on a missing file, so a renamed fixture would pass.
    [ -f "${FIXTURES}/${f}.jsonl" ]
    run bash -c "\"${HOOK}\" <<<'$(_subagent_input "${FIXTURES}/${f}.jsonl")'"
    [ "${status}" -eq 0 ]
  done
}

@test "incident replay: fixtures dedup their repeated requestId" {
  # Each fixture repeats its first entry verbatim. If dedup regressed, every
  # fixture total would inflate and the cheapest agent (1.7M) would cross a
  # 2M ceiling. It must not.
  [ -f "${FIXTURES}/agent-a6447e0d-build-1-killed.jsonl" ]
  run bash -c "env BUDGET_SUBAGENT_TOKENS=2000000 \"${HOOK}\" <<<'$(_subagent_input "${FIXTURES}/agent-a6447e0d-build-1-killed.jsonl")'"
  [ "${status}" -eq 0 ]
}

# --- Stop: one warning per compaction segment --------------------------------

# Append the hook's own notice, as the transcript would carry it.
_notice_entry() {
  jq -nc --arg m "x [budget-guard:session-notice] y" \
    '{type:"user", message:{role:"user", content:$m}}'
}

_run_stop() {
  run env BUDGET_SESSION_TOKENS="$2" \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "$1")'"
}

@test "once: under the ceiling stays silent" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000 # under the 90% notice too
  _run_stop "${TMPD}/t.jsonl" 20000
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "once: first Stop over the ceiling warns" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000
  _run_stop "${TMPD}/t.jsonl" 9000
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'SESSION BUDGET EXCEEDED'* ]]
}

@test "once: second Stop over the ceiling in the same segment is silent" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000
  _notice_entry >>"${TMPD}/t.jsonl"
  _run_stop "${TMPD}/t.jsonl" 9000
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "once: after a compaction boundary the segment warns again" {
  _write_transcript "${TMPD}/t.jsonl" 2 1000
  _notice_entry >>"${TMPD}/t.jsonl"
  _boundary >>"${TMPD}/t.jsonl"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    jq -nc --arg r "after-${i}" \
      '{requestId:$r, message:{usage:{cache_read_input_tokens:1000}}}' >>"${TMPD}/t.jsonl"
  done
  _run_stop "${TMPD}/t.jsonl" 9000
  [ "${status}" -eq 2 ]
  _notice_entry >>"${TMPD}/t.jsonl"
  _run_stop "${TMPD}/t.jsonl" 9000
  [ "${status}" -eq 0 ]
}

@test "once: a compact summary quoting the notice does not silence the new segment" {
  _write_transcript "${TMPD}/t.jsonl" 2 1000
  _boundary >>"${TMPD}/t.jsonl"
  jq -nc '{type:"user", isCompactSummary:true, message:{role:"user", content:"[budget-guard:session-notice]"}}' >>"${TMPD}/t.jsonl"
  jq -nc '{requestId:"a", message:{usage:{cache_read_input_tokens:10000}}}' >>"${TMPD}/t.jsonl"
  _run_stop "${TMPD}/t.jsonl" 9000
  [ "${status}" -eq 2 ]
}

@test "once: the env override still moves the ceiling" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000
  _run_stop "${TMPD}/t.jsonl" 10000
  [ "${status}" -eq 0 ]
  _run_stop "${TMPD}/t.jsonl" 9999
  [ "${status}" -eq 2 ]
}

# --- Stop: one notice at 90% of the ceiling ----------------------------------

# The hook's 90% notice as the transcript records it: a Stop hook_success
# attachment whose stdout carries the systemMessage JSON.
_near_entry() {
  jq -nc --arg s '{"systemMessage":"x [budget-guard:near-ceiling] y"}' \
    '{type:"attachment", attachment:{type:"hook_success", hookEvent:"Stop", stdout:$s}}'
}

@test "near: below 90% of the ceiling is silent" {
  _write_transcript "${TMPD}/t.jsonl" 10 1000 # 10,000 = 50% of 20,000
  _run_stop "${TMPD}/t.jsonl" 20000
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "near: just under 90% is silent" {
  _write_transcript "${TMPD}/t.jsonl" 1 8999 # 89.99% of 10,000
  _run_stop "${TMPD}/t.jsonl" 10000
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "near: exactly 90% prints one systemMessage and does not block" {
  _write_transcript "${TMPD}/t.jsonl" 1 9000 # 90.00% of 10,000
  run env BUDGET_SESSION_TOKENS=10000 \
    bash -c "\"${HOOK}\" <<<'$(_stop_input "${TMPD}/t.jsonl")' 2>/dev/null"
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | wc -l | tr -d ' ')" -eq 1 ]
  run jq -r '.systemMessage' <<<"${output}"
  [[ "${output}" == 'Budget notice: main thread at 0.0M of 0.0M tokens.'* ]]
  [[ "${output}" == *'the hook stops work once and hands you the decision.'* ]]
  [[ "${output}" == *'[budget-guard:near-ceiling]'* ]]
}

@test "near: second Stop in the same segment is silent" {
  _write_transcript "${TMPD}/t.jsonl" 1 9500
  _near_entry >>"${TMPD}/t.jsonl"
  _run_stop "${TMPD}/t.jsonl" 10000
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "near: the hard stop still blocks when the notice was never shown" {
  _write_transcript "${TMPD}/t.jsonl" 1 20000 # jumps straight past 90%
  _run_stop "${TMPD}/t.jsonl" 10000
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'SESSION BUDGET EXCEEDED'* ]]
  [[ "${output}" != *'near-ceiling'* ]]
}

@test "near: the hard stop still blocks after the notice was shown" {
  _write_transcript "${TMPD}/t.jsonl" 1 20000
  _near_entry >>"${TMPD}/t.jsonl"
  _run_stop "${TMPD}/t.jsonl" 10000
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'SESSION BUDGET EXCEEDED'* ]]
}

@test "near: a new segment after compaction can notify again" {
  _write_transcript "${TMPD}/t.jsonl" 1 9500
  _near_entry >>"${TMPD}/t.jsonl"
  _boundary >>"${TMPD}/t.jsonl"
  jq -nc '{requestId:"after", message:{usage:{cache_read_input_tokens:9200}}}' >>"${TMPD}/t.jsonl"
  _run_stop "${TMPD}/t.jsonl" 10000
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'near-ceiling'* ]]
}

@test "near: the two markers do not interfere" {
  # A shown hard-stop notice must not suppress the 90% notice, and back.
  _write_transcript "${TMPD}/t.jsonl" 1 9500
  _notice_entry >>"${TMPD}/t.jsonl"
  _run_stop "${TMPD}/t.jsonl" 10000
  [[ "${output}" == *'near-ceiling'* ]]
}

@test "near: SubagentStop prints no notice at 95% of its ceiling" {
  _write_transcript "${TMPD}/a.jsonl" 1 9500
  run env BUDGET_SUBAGENT_TOKENS=10000 \
    bash -c "\"${HOOK}\" <<<'$(_subagent_input "${TMPD}/a.jsonl")' 2>&1"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}
