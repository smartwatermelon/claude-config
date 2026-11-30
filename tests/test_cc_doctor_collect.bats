#!/usr/bin/env bats
# Tests for scripts/cc-doctor-collect.sh. Each runs on a fixture HOME under TMPDIR.

bats_require_minimum_version 1.5.0

SECRET="FAKESECRET-9f3a1c77"

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../scripts/cc-doctor-collect.sh"
  FIX="$(mktemp -d "${TMPDIR:-/tmp}/ccdoc.XXXXXX")"
  export HOME="${FIX}/home"
  export CC_DOCTOR_MANAGED_DIR="${FIX}/managed"
  unset XDG_CONFIG_HOME GIT_CONFIG_GLOBAL
  PROJ="${FIX}/proj"
  mkdir -p "${HOME}/.claude/rules" "${HOME}/.claude/docs" "${HOME}/.claude/skills/alpha" \
    "${HOME}/.claude/agents" "${HOME}/.config/claude-code" "${HOME}/githooks" \
    "${HOME}/.claude/plugins/cache/mp/plug/1.0.0/hooks" "${PROJ}/.claude/rules" "${PROJ}/.claude/commands" \
    "${FIX}/bin" "${CC_DOCTOR_MANAGED_DIR}"

  printf '#!/bin/sh\nexit 0\n' >"${HOME}/hook-ok.sh"
  chmod +x "${HOME}/hook-ok.sh"
  printf 'x\n' >"${HOME}/hook-noexec.sh"

  cat >"${HOME}/.claude/settings.json" <<EOF
{
  "env": {"API_TOKEN": "${SECRET}", "PLAIN": "v"},
  "permissions": {"allow": ["Bash(ls:*)", "Read"], "ask": ["Bash(git push:*)"], "deny": []},
  "enabledPlugins": {"plug@mp": true, "off@mp": false},
  "hooks": {
    "PreToolUse": [{"matcher": "Bash", "hooks": [
      {"type": "command", "command": "\$HOME/hook-ok.sh --arg"},
      {"type": "command", "command": "bash ${HOME}/hook-noexec.sh"},
      {"type": "command", "command": "~/missing-hook.sh"}]}]
  }
}
EOF
  printf '{"permissions":{"deny":["WebFetch"]}}\n' >"${PROJ}/.claude/settings.json"
  printf '{ not json' >"${PROJ}/.claude/settings.local.json"
  printf '{"deniedMcpServers":[{"serverName":"bad"}]}\n' >"${CC_DOCTOR_MANAGED_DIR}/managed-settings.json"

  cat >"${HOME}/.claude.json" <<EOF
{"mcpServers": {
   "u1": {"command": "npx", "args": ["-y", "pkg", "--token", "${SECRET}", "--api-key=${SECRET}"], "env": {"K": "${SECRET}"}},
   "r1": {"type": "http", "url": "https://user:${SECRET}@mcp.example.com/path?k=1", "headers": {"Authorization": "Bearer ${SECRET}"}}},
 "projects": {"${PROJ}": {"mcpServers": {"loc": {"command": "/bin/echo"}}}},
 "oauth": "${SECRET}"}
EOF
  printf '{"mcpServers":{"pm":{"command":"node","args":["s.js","--password","%s"]}}}\n' "${SECRET}" >"${PROJ}/.mcp.json"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"%s/hooks/run.sh"}]}]}}\n' \
    "\${CLAUDE_PLUGIN_ROOT}" \
    >"${HOME}/.claude/plugins/cache/mp/plug/1.0.0/hooks/hooks.json"
  printf '#!/bin/sh\n' >"${HOME}/.claude/plugins/cache/mp/plug/1.0.0/hooks/run.sh"
  chmod +x "${HOME}/.claude/plugins/cache/mp/plug/1.0.0/hooks/run.sh"

  printf 'global\n' >"${HOME}/.claude/CLAUDE.md"
  printf 'rule\n' >"${HOME}/.claude/rules/a.md"
  printf 'doc\n' >"${HOME}/.claude/docs/D.md"
  printf 'proj\n' >"${PROJ}/CLAUDE.md"
  printf 'cmd\n' >"${PROJ}/.claude/commands/deploy.md"
  printf 'agent\n' >"${HOME}/.claude/agents/helper.md"
  printf 'pre-commit\n' >"${HOME}/githooks/pre-commit"
  printf '[core]\n\thooksPath = %s/githooks\n' "${HOME}" >"${HOME}/.gitconfig"

  printf '#!/bin/sh\necho "9.9.9 (Claude Code)"\n' >"${FIX}/bin/claude"
  chmod +x "${FIX}/bin/claude"
  ln -s "${FIX}/bin/claude" "${FIX}/bin/claude-link"
  export PATH="${FIX}/bin:${PATH}"
}

teardown() {
  rm -rf "${FIX}"
}

collect() { "${SCRIPT}" --project "${PROJ}" "$@"; }

@test "output is one JSON document with the expected top-level keys" {
  run --separate-stderr collect
  [ "${status}" -eq 0 ]
  run jq -r 'keys | join(",")' <<<"${output}"
  [ "${output}" = "collector,extensions,hooks,host,instructions,mcp,plugins,projects,settings,wrappers" ]
}

@test "a fake secret in env, headers, args and elsewhere never appears" {
  run --separate-stderr collect
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"${SECRET}"* ]]
  [[ "${stderr}" != *"${SECRET}"* ]]
}

@test "settings env keys are kept and values redacted" {
  run --separate-stderr collect
  run jq -r '.settings[] | select(.scope == "user") | .settings.env | "\(.API_TOKEN)/\(.PLAIN)"' <<<"${output}"
  [ "${output}" = "<redacted>/<redacted>" ]
}

@test "absent managed file is recorded, not skipped, and the run succeeds" {
  run --separate-stderr collect
  [ "${status}" -eq 0 ]
  run jq -r '.settings[] | select(.scope == "machine") | "\(.readable) \(.reason)"' <<<"${output}"
  [ "${output}" = "false absent" ]
  run --separate-stderr collect
  run jq -r '.settings[] | select(.scope == "managed-dropin") | "\(.readable) \(.reason)"' <<<"${output}"
  [ "${output}" = "false absent" ]
}

@test "a malformed settings file is recorded as readable but unparsed" {
  run --separate-stderr collect
  run jq -r '.settings[] | select(.scope == "project-local") | "\(.readable) \(.parsed) \(.parse_error)"' <<<"${output}"
  [ "${output}" = "true false true" ]
}

@test "an unreadable file is recorded as unreadable" {
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  chmod 000 "${HOME}/.claude/settings.json"
  run --separate-stderr collect
  chmod 600 "${HOME}/.claude/settings.json"
  [ "${status}" -eq 0 ]
  run jq -r '.settings[] | select(.scope == "user") | "\(.readable) \(.reason)"' <<<"${output}"
  [ "${output}" = "false unreadable" ]
}

@test "permission counts, mtime and symlink target are recorded" {
  ln -s "${HOME}/.claude/settings.json" "${HOME}/real-link.json"
  mv "${HOME}/.claude/settings.json" "${HOME}/target.json"
  ln -s "${HOME}/target.json" "${HOME}/.claude/settings.json"
  run --separate-stderr collect
  run jq -c '.settings[] | select(.scope == "user") | [.permission_counts.allow, .permission_counts.ask, .permission_counts.deny, (.mtime_epoch | type), .symlink_target]' <<<"${output}"
  [ "${output}" = "[2,1,0,\"number\",\"${HOME}/target.json\"]" ]
}

@test "hooks: script existence and executability" {
  run --separate-stderr collect
  hooks="${output}"
  run jq -r '.hooks.entries[] | select(.scope == "user") | "\(.event) \(.matcher) \(.script_exists) \(.script_executable)"' <<<"${hooks}"
  [[ "${lines[0]}" == "PreToolUse Bash true true" ]]
  [[ "${lines[1]}" == "PreToolUse Bash true false" ]]
  [[ "${lines[2]}" == "PreToolUse Bash false false" ]]
}

@test "hooks: enabled plugin hooks and git hooks dir are collected" {
  run --separate-stderr collect
  hooks="${output}"
  run jq -r '.hooks.entries[] | select(.scope == "plugin:plug@mp") | "\(.event) \(.script_exists) \(.script_executable)"' <<<"${hooks}"
  [ "${output}" = "Stop true true" ]
  run jq -r '.hooks.git_hooks.files | join(",")' <<<"${hooks}"
  [ "${output}" = "pre-commit" ]
}

# write_leaky_settings: a user settings file with a distinct fake secret in each command-bearing place.
write_leaky_settings() {
  jq -n --arg s1 "${S1}" --arg s2 "${S2}" --arg s3 "${S3}" --arg s4 "${S4}" --arg s5 "${S5}" '
    {hooks: {PreToolUse: [{matcher: "Bash", hooks: [
       {type: "command", command: ("FOO_TOKEN=" + $s1 + " run.sh")},
       {type: "command", command: ("curl --token " + $s2 + " https://example.invalid")},
       {type: "command", command: ("run.sh -H \"Authorization: Bearer " + $s5 + "\"")}]}]},
     apiKeyHelper: ("MY_API_KEY=" + $s3 + " helper.sh"),
     statusLine: {type: "command", command: ("SL_SECRET=" + $s4 + " sl.sh")}}' >"${HOME}/.claude/settings.json"
}

@test "secrets inline in hook, helper and statusLine commands never appear; hooks stay listed" {
  S1="FAKE1-aa11bb22" S2="FAKE2-cc33dd44" S3="FAKE3-ee55ff66" S4="FAKE4-0a1b2c3d" S5="FAKE5-9z8y7x6w"
  write_leaky_settings
  run --separate-stderr collect
  [ "${status}" -eq 0 ]
  for s in "${S1}" "${S2}" "${S3}" "${S4}" "${S5}"; do
    [[ "${output}" != *"${s}"* ]]
  done
  doc="${output}"
  run jq -r '[.hooks.entries[] | select(.scope == "user") | .command] | join("|")' <<<"${doc}"
  [[ "${output}" == "FOO_TOKEN=<redacted> run.sh|curl --token <redacted> https://example.invalid|"* ]]
  run jq -r '.settings[] | select(.scope == "user") | .settings | "\(.apiKeyHelper)|\(.statusLine.command)|\(.hooks.PreToolUse[0].hooks | length)"' <<<"${doc}"
  [ "${output}" = "MY_API_KEY=<redacted> helper.sh|SL_SECRET=<redacted> sl.sh|3" ]
}

@test "hooks: a command with quotes is not parsed for a script path" {
  jq -n '{hooks: {Stop: [{hooks: [{type: "command", command: "\"/my dir/run.sh\" --x"}]}]}}' >"${HOME}/.claude/settings.json"
  run --separate-stderr collect
  run jq -r '.hooks.entries[] | select(.scope == "user") | "\(.script_path) \(.script_exists) \(.script_note)"' <<<"${output}"
  [ "${output}" = "null null command has quotes; path not parsed" ]
}

@test "plugins: enabledPlugins and on-disk versions" {
  run --separate-stderr collect
  plugins="${output}"
  run jq -r '[.plugins.enabled[].enabledPlugins | keys[]] | join(",")' <<<"${plugins}"
  [ "${output}" = "off@mp,plug@mp" ]
  run jq -r '.plugins.on_disk.entries[] | "\(.marketplace)/\(.plugin)/\(.version)"' <<<"${plugins}"
  [ "${output}" = "mp/plug/1.0.0" ]
}

@test "mcp: scopes, transport, url host, redaction of env keys, headers and args" {
  run --separate-stderr collect
  mcp="${output}"
  run jq -r '.mcp.servers[] | select(.name == "u1") | "\(.scope) \(.transport) \(.env.K) \(.args | join(" "))"' <<<"${mcp}"
  [ "${output}" = "user stdio <redacted> -y pkg --token <redacted> --api-key=<redacted>" ]
  run jq -r '.mcp.servers[] | select(.name == "r1") | "\(.transport) \(.url_host) \(.headers.Authorization)"' <<<"${mcp}"
  [ "${output}" = "http mcp.example.com <redacted>" ]
  run jq -r '[.mcp.servers[] | "\(.name):\(.scope)"] | sort | join(",")' <<<"${mcp}"
  [[ "${output}" == *"loc:local:${PROJ}"* ]]
  [[ "${output}" == *"pm:project:${PROJ}"* ]]
  run jq -r '.mcp.servers[] | select(.name == "pm") | .args | join(" ")' <<<"${mcp}"
  [ "${output}" = "s.js --password <redacted>" ]
  run jq -r '.mcp.policy[] | select(.scope == "managed") | .deniedMcpServers[0].serverName' <<<"${mcp}"
  [ "${output}" = "bad" ]
}

@test "instructions: path, bytes, sha256, no contents" {
  run --separate-stderr collect
  inst="${output}"
  expected="$(shasum -a 256 "${HOME}/.claude/CLAUDE.md" | cut -d' ' -f1)"
  run jq -r --arg p "${HOME}/.claude/CLAUDE.md" '.instructions[] | select(.path == $p) | "\(.bytes) \(.sha256)"' <<<"${inst}"
  [ "${output}" = "7 ${expected}" ]
  run jq -r '[.instructions[] | select(.kind == "rules" or .kind == "docs") | .path | split("/") | last] | sort | join(",")' <<<"${inst}"
  [ "${output}" = "D.md,a.md" ]
  run jq -r --arg p "${PROJ}/AGENTS.md" '.instructions[] | select(.path == $p) | "\(.readable) \(.reason)"' <<<"${inst}"
  [ "${output}" = "false absent" ]
  [[ "${inst}" != *"proj\\n"* ]]
}

@test "extensions: names per scope" {
  run --separate-stderr collect
  ext="${output}"
  run jq -r '.extensions[] | select(.scope == "user" and .kind == "skills") | .names | join(",")' <<<"${ext}"
  [ "${output}" = "alpha" ]
  run jq -r '.extensions[] | select(.scope == "user" and .kind == "agents") | .names | join(",")' <<<"${ext}"
  [ "${output}" = "helper" ]
  run jq -r --arg s "project:${PROJ}" '.extensions[] | select(.scope == $s and .kind == "commands") | .names | join(",")' <<<"${ext}"
  [ "${output}" = "deploy" ]
}

@test "wrappers: command -v and resolved symlink target" {
  rm "${FIX}/bin/claude" "${FIX}/bin/claude-link"
  printf '#!/bin/sh\necho 1.0\n' >"${FIX}/bin/claude-real"
  chmod +x "${FIX}/bin/claude-real"
  ln -s "${FIX}/bin/claude-real" "${FIX}/bin/claude"
  run --separate-stderr collect
  out="${output}"
  run jq -r '.wrappers[] | select(.name == "claude") | .command_v' <<<"${out}"
  [ "${output}" = "${FIX}/bin/claude" ]
  run jq -r '.wrappers[] | select(.name == "claude") | .resolved[] | select(.path == "'"${FIX}"'/bin/claude") | .symlink_target' <<<"${out}"
  [ "${output}" = "${FIX}/bin/claude-real" ]
  run jq -r '[.wrappers[].name] | join(",")' <<<"${out}"
  [ "${output}" = "claude,gh,git" ]
}

@test "host: claude version, home and timestamp come from the fixture" {
  run --separate-stderr collect
  run jq -r '"\(.host.claude_version.value) \(.host.home) \(.host.timestamp | test("[+-][0-9]{4}$"))"' <<<"${output}"
  [ "${output}" = "9.9.9 (Claude Code) ${HOME} true" ]
}

@test "--out writes only that file and prints nothing; nothing else is written" {
  before="$(find "${FIX}" | wc -l | tr -d ' ')"
  run --separate-stderr "${SCRIPT}" --project "${PROJ}" --out "${FIX}/result.json"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  after="$(find "${FIX}" | wc -l | tr -d ' ')"
  [ "${after}" -eq "$((before + 1))" ]
  jq -e . "${FIX}/result.json" >/dev/null
}

@test "a missing project dir is recorded and does not fail the run" {
  run --separate-stderr "${SCRIPT}" --project "${FIX}/nope"
  [ "${status}" -eq 0 ]
  run jq -r '.projects[0] | "\(.readable) \(.reason)"' <<<"${output}"
  [ "${output}" = "false absent" ]
}

@test "no projects by default" {
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run jq -r '.projects | length' <<<"${output}"
  [ "${output}" = "0" ]
}

@test "usage errors exit 2" {
  run --separate-stderr "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
  run --separate-stderr "${SCRIPT}" --out
  [ "${status}" -eq 2 ]
}

@test "runs under macOS /bin/bash 3.2 when present" {
  [ -x /bin/bash ] || skip "no /bin/bash"
  run --separate-stderr /bin/bash "${SCRIPT}" --project "${PROJ}"
  [ "${status}" -eq 0 ]
  jq -e .settings <<<"${output}" >/dev/null
}

@test "the script names no forbidden command" {
  run grep -nE '^[^#]*\b(sudo|launchctl|curl|wget|defaults write)\b' "${SCRIPT}"
  [ "${status}" -ne 0 ]
}
