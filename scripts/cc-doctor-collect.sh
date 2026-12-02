#!/usr/bin/env bash
# READ-ONLY collector of Claude Code config into one JSON document.
# Details: run with --help. Runs under macOS /bin/bash 3.2.
set -uo pipefail
unset CDPATH

SCHEMA_VERSION=1

usage() {
  cat <<'USAGE'
Collects everything that shapes what Claude Code may do on this Mac into one
JSON document. READ-ONLY: it writes only the --out file and uses no network.
It is step one of a "doctor"; this script only records, it does not judge.

Programs it executes, and nothing else:
  - jq, uname, hostname, sw_vers, date, stat, shasum, wc, find, ls, sort, sed,
    grep, tr, cut, head, tail, readlink, dirname (all read-only);
  - git config --global --get core.hooksPath (reads one setting);
  - bash -c with "type -a" and "command -v" for claude, gh and git. This is a
    plain non-login shell: no profile is sourced, so shell functions that exist
    only in login profiles are not seen (the JSON says so);
  - claude --version, whatever "claude" resolves to, with a 10 second limit
    (a perl alarm wrapper; skipped, and recorded, when perl is missing).
It never starts a login shell, never runs a hook or an MCP server command,
and never opens a secret store.

Usage: cc-doctor-collect.sh [--out FILE] [--project DIR ...]
  --out FILE      write the JSON to FILE (default: stdout)
  --project DIR   also collect project-scope sources of DIR (repeatable)

Env: CLAUDE_CONFIG_DIR, when non-empty, replaces ~/.claude and holds the live
  .claude.json (as in Claude Code); otherwise ~/.claude.json is read. If both
  files exist the other one is recorded as mcp.state_file.stale_candidate
  (path, mtime, size only; never parsed).
Env (for tests): CC_DOCTOR_MANAGED_DIR overrides
  "/Library/Application Support/ClaudeCode".

Every source carries "path" and "readable". An absent or unreadable source is
recorded with "reason" ("absent" | "unreadable") and never fails the run.
Secrets: every settings "env" value, every MCP "env"/"headers" value, and
every argument that follows a flag named like token/key/secret/password/auth
is replaced by "<redacted>". So is the value of every KEY=value whose key
names a token/key/secret/password, and every Authorization or Bearer value,
in any hook command, statusLine command, or *Helper/*Refresh/*Export/*Command
setting. The same goes for URL user:password parts, -u/--user values, any
header whose name has key/token/secret/auth, permission rule strings, and the
hook script_path. File contents of instruction files are never
read into the output (path, bytes, mtime, sha256 only).

A JSON source that is readable but malformed has "parsed": false and
"parse_error": true. A section whose collector gave no output holds
{"error": "collector produced no output"}.

Exit: 0 done, 1 cannot write --out, jq missing, or a section errored,
2 usage error.
USAGE
}

out_file=""
projects=()
while (($#)); do
  case "$1" in
    --out)
      [[ $# -ge 2 ]] || {
        echo "cc-doctor-collect: --out needs a file" >&2
        exit 2
      }
      out_file="$2"
      shift 2
      ;;
    --project)
      [[ $# -ge 2 ]] || {
        echo "cc-doctor-collect: --project needs a directory" >&2
        exit 2
      }
      p="$2"
      while [[ "${p}" != "/" && "${p}" == */ ]]; do p="${p%/}"; done
      projects[${#projects[@]}]="${p}"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "cc-doctor-collect: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

command -v jq >/dev/null 2>&1 || {
  echo "cc-doctor-collect: jq is required" >&2
  exit 1
}
[[ -n "${HOME:-}" ]] || {
  echo "cc-doctor-collect: HOME is not set" >&2
  exit 2
}

MANAGED_DIR="${CC_DOCTOR_MANAGED_DIR:-/Library/Application Support/ClaudeCode}"
# Claude Code's rule: a non-empty CLAUDE_CONFIG_DIR replaces ~/.claude and moves .claude.json inside it.
if [[ -n "${CLAUDE_CONFIG_DIR:-}" ]]; then
  CLAUDE_DIR="${CLAUDE_CONFIG_DIR}"
  while [[ "${CLAUDE_DIR}" != "/" && "${CLAUDE_DIR}" == */ ]]; do CLAUDE_DIR="${CLAUDE_DIR%/}"; done
  CLAUDE_JSON="${CLAUDE_DIR}/.claude.json"
  STALE_JSON="${HOME}/.claude.json"
  CONFIG_SOURCE="CLAUDE_CONFIG_DIR"
  STATE_REASON="CLAUDE_CONFIG_DIR is set"
else
  CLAUDE_DIR="${HOME}/.claude"
  CLAUDE_JSON="${HOME}/.claude.json"
  STALE_JSON=""
  CONFIG_SOURCE="default"
  STATE_REASON="CLAUDE_CONFIG_DIR is unset or empty; default ~/.claude.json"
fi
PLUGDIR="${CLAUDE_DIR}/plugins"
INSTALLED="${PLUGDIR}/installed_plugins.json"
US=$'\037'
TILDE='~'

is_darwin=0
[[ "$(uname -s)" == "Darwin" ]] && is_darwin=1

# ---- jq library: redaction and shaping --------------------------------------
JQLIB=$(
  cat <<'EOF'
def secret_flag: test("^-{1,2}[^=]*(token|key|secret|password|passwd|auth|credential)"; "i");
def redcmd:
  if type == "string"
  then gsub("(?<k>[A-Za-z0-9_-]*(token|key|secret|password|passwd)[A-Za-z0-9_-]*)=(\"[^\"]*\"|'[^']*'|[^ \"']+)"; "\(.k)=<redacted>"; "i")
    | gsub("(?<l>(^|\\s)--?[A-Za-z0-9_-]*(token|key|secret|password|passwd|auth|credential|bearer)[A-Za-z0-9_-]*)\\s+(\"[^\"]*\"|'[^']*'|[^ \"']+)"; "\(.l) <redacted>"; "i")
    | gsub("(?<h>authorization:\\s*)(?:bearer\\s+|basic\\s+|token\\s+)?[^\"'\\s]+"; "\(.h)<redacted>"; "i")
    | gsub("(?<h>\\bbearer\\s+)[^\"'\\s]+"; "\(.h)<redacted>"; "i")
    | gsub("(?<p>[A-Za-z][A-Za-z0-9+.-]*://)[^/@\\s\"']+@"; "\(.p)<redacted>@")
    | gsub("(?<l>(^|\\s)(-u|--user|--proxy-user)(\\s+|=))(\"[^\"]*\"|'[^']*'|[^ \"']+)"; "\(.l)<redacted>"; "i")
    | gsub("(?<h>[\"'](?:[A-Za-z0-9_-]*(?:key|token|secret|auth)[A-Za-z0-9_-]*):\\s*)[^\"']*"; "\(.h)<redacted>"; "i")
    | gsub("(?<h>\\b[A-Za-z0-9_-]*(?:key|token|secret|auth)[A-Za-z0-9_-]*:\\s*)[^\"'\\s]+"; "\(.h)<redacted>"; "i")
  else . end;
# A permission rule Tool(spec:*): only spec is redacted; the Tool( ) frame and the :* suffix stay.
def redrule:
  if type != "string" then .
  else (capture("^(?<t>[^(]*)\\((?<i>.*)\\)$") // null) as $m
    | if $m == null then redcmd
      else ($m.i | (if endswith(":*") then (.[0:-2] | redcmd) + ":*" else redcmd end)) as $r | "\($m.t)(\($r))" end
  end;
def redargs:
  . as $a
  | [range(0; $a | length) as $i
     | $a[$i] as $v
     | if ($v | type) != "string" then $v
       elif ($i > 0 and ($a[$i - 1] | type) == "string"
             and ($a[$i - 1] | secret_flag) and (($a[$i - 1] | contains("=")) | not))
         then "<redacted>"
       elif ($v | secret_flag) and ($v | contains("=")) then ($v | sub("=.*$"; "=<redacted>"))
       elif ($v | test("bearer |^authorization:|api[_-]?key"; "i")) then "<redacted>"
       else ($v | redcmd) end];
def hostof: sub("^[A-Za-z][A-Za-z0-9+.-]*://"; "") | sub("[/?#].*$"; "") | sub("^[^@]*@"; "");
def keysonly: if type == "object" then map_values("<redacted>") else null end;
def mcp_redact:
  if type == "object" then
    (if has("env") then .env |= keysonly else . end)
    | (if has("headers") then .headers |= keysonly else . end)
    | (if (.args | type) == "array" then .args |= redargs else . end)
    | (if (.command | type) == "string" then .command |= redcmd else . end)
    | (if (.url | type) == "string" then .url |= hostof else . end)
  else . end;
def redact_cmd_fields:
  with_entries(if (.value | type) == "string" and (.key | test("(Helper|Refresh|Export|Command)$")) then .value |= redcmd else . end);
def redact_hooks:
  walk(if type == "object" and (.command | type) == "string" then .command |= redcmd else . end);
def redact_settings:
  if type == "object" then
    (if has("env") then .env |= (if type == "object" then map_values("<redacted>") else "<redacted>" end) else . end)
    | (if (.mcpServers | type) == "object" then .mcpServers |= map_values(mcp_redact) else . end)
    | (if has("hooks") then .hooks |= redact_hooks else . end)
    | (if (.statusLine | type) == "object" and (.statusLine.command | type) == "string" then .statusLine.command |= redcmd
       elif (.statusLine | type) == "string" then .statusLine |= redcmd else . end)
    | (if (.permissions | type) == "object"
       then .permissions |= with_entries(if (.key == "allow" or .key == "ask" or .key == "deny") and (.value | type) == "array"
                                         then .value |= map(redrule) else . end)
       else . end)
    | redact_cmd_fields
  else . end;
def mcp_summary($name; $scope; $source):
  if type != "object" then {name: $name, scope: $scope, source: $source, transport: null}
  else {name: $name, scope: $scope, source: $source,
        transport: (.type // (if .url then "http" else "stdio" end)),
        command: (if (.command | type) == "string" then (.command | redcmd) else null end),
        args: (if (.args | type) == "array" then (.args | redargs) else null end),
        url_host: (if (.url | type) == "string" then (.url | hostof) else null end),
        env: (.env | keysonly),
        headers: (.headers | keysonly)} end;
def mcp_list($scope; $source):
  if type == "object"
  then to_entries[] | . as $e | $e.value | mcp_summary($e.key; $scope; $source)
  else empty end;
def cnt($k):
  (.permissions // {} | if type == "object" then (.[$k] // [] | if type == "array" then length else 0 end) else 0 end);
def hook_entries($h; $scope; $source; $project):
  ($h | if type == "object" then to_entries[] else empty end)
  | .key as $ev
  | (.value | if type == "array" then .[] else empty end)
  | (if type == "object" then . else {} end) as $g
  | ($g.matcher // "") as $m
  | (($g.hooks // [$g]) | if type == "array" then .[] else empty end)
  | select(type == "object")
  | {scope: $scope, source: $source, project: $project, event: $ev, matcher: $m,
     type: (.type // null), command: (.command // null)};
EOF
)

# ---- file helpers -----------------------------------------------------------
can_read_file() { [[ -f "$1" ]] && (: <"$1") 2>/dev/null; }
can_read_dir() { [[ -d "$1" ]] && ls -1 "$1" >/dev/null 2>&1; }

mtime_epoch() {
  if ((is_darwin)); then stat -L -f %m "$1" 2>/dev/null; else stat -L -c %Y "$1" 2>/dev/null; fi
}
epoch_iso() {
  if ((is_darwin)); then date -r "$1" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null; else date -d "@$1" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null; fi
}
sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1
  else
    sha256sum "$1" 2>/dev/null | cut -d' ' -f1
  fi
}

# Follows a symlink chain to its end (not canonicalised). Prints nothing for a non-link.
resolve_link() {
  local p="$1" n i=0
  [[ -L "${p}" ]] || return 0
  while [[ -L "${p}" && ${i} -lt 20 ]]; do
    n="$(readlink "${p}")"
    case "${n}" in
      /*) p="${n}" ;;
      *) p="$(dirname "${p}")/${n}" ;;
    esac
    i=$((i + 1))
  done
  printf '%s' "${p}"
}

# file_meta PATH [hash]: one JSON object describing a source file.
file_meta() {
  local p="$1" readable=false reason=null target="" ep="" iso="" bytes="" sha=""
  if can_read_file "${p}"; then
    readable=true
  elif [[ -e "${p}" || -L "${p}" ]]; then
    reason='"unreadable"'
  else
    reason='"absent"'
  fi
  target="$(resolve_link "${p}")"
  if [[ "${readable}" == true ]]; then
    ep="$(mtime_epoch "${p}")"
    [[ -n "${ep}" ]] && iso="$(epoch_iso "${ep}")"
    bytes="$(wc -c <"${p}" 2>/dev/null | tr -d ' ')"
    if [[ "${2:-}" == "hash" ]]; then sha="$(sha256_of "${p}")"; fi
  fi
  jq -n -c --arg path "${p}" --argjson readable "${readable}" --argjson reason "${reason}" \
    --arg target "${target}" --arg ep "${ep}" --arg iso "${iso}" --arg bytes "${bytes}" --arg sha "${sha}" '
    def nn: if . == "" then null else . end;
    {path: $path, readable: $readable, reason: $reason,
     symlink_target: ($target | nn),
     mtime_epoch: ($ep | if . == "" then null else tonumber end),
     mtime: ($iso | nn),
     bytes: ($bytes | if . == "" then null else tonumber end)}
    + (if $sha != "" then {sha256: $sha} else {} end)'
}

# file_meta_parsed PATH: file_meta plus parsed/parse_error for a JSON source (as settings_record does).
file_meta_parsed() {
  local meta
  meta="$(file_meta "$1")"
  if can_read_file "$1" && jq empty "$1" >/dev/null 2>&1; then
    printf '%s' "${meta}" | jq -c '. + {parsed: true, parse_error: false}'
  elif can_read_file "$1"; then
    printf '%s' "${meta}" | jq -c '. + {parsed: false, parse_error: true}'
  else
    printf '%s' "${meta}" | jq -c '. + {parsed: false, parse_error: false}'
  fi
}

# names_json: stdin lines -> JSON array of strings.
names_json() { jq -R -s -c 'split("\n") | map(select(. != ""))'; }

# ---- 2. settings ------------------------------------------------------------
settings_targets() {
  local d="${MANAGED_DIR}/managed-settings.d" f found=0 p
  printf 'managed%s%s%s\n' "${US}" "${MANAGED_DIR}/managed-settings.json" "${US}"
  for f in "${d}"/*.json; do
    [[ -e "${f}" ]] || continue
    found=1
    printf 'managed-dropin%s%s%s\n' "${US}" "${f}" "${US}"
  done
  ((found)) || printf 'managed-dropin%s%s%s\n' "${US}" "${d}/*.json" "${US}"
  printf 'user%s%s%s\n' "${US}" "${CLAUDE_DIR}/settings.json" "${US}"
  printf 'machine%s%s%s\n' "${US}" "${HOME}/.config/claude-code/machine-settings.json" "${US}"
  for p in ${projects[@]+"${projects[@]}"}; do
    printf 'project%s%s%s%s\n' "${US}" "${p}/.claude/settings.json" "${US}" "${p}"
    printf 'project-local%s%s%s%s\n' "${US}" "${p}/.claude/settings.local.json" "${US}" "${p}"
  done
}

settings_record() { # scope path project
  local scope="$1" path="$2" proj="$3" meta
  meta="$(file_meta "${path}")"
  if can_read_file "${path}" && jq empty "${path}" >/dev/null 2>&1; then
    printf '%s' "${meta}" | jq -c --slurpfile s "${path}" --arg scope "${scope}" --arg proj "${proj}" \
      "${JQLIB}"'
      . + {scope: $scope, project: ($proj | if . == "" then null else . end), parsed: true,
           permission_counts: ($s[0] | if type == "object" then {allow: cnt("allow"), ask: cnt("ask"), deny: cnt("deny")} else null end),
           settings: ($s[0] | redact_settings)}'
  else
    local perr=false
    can_read_file "${path}" && perr=true
    printf '%s' "${meta}" | jq -c --arg scope "${scope}" --arg proj "${proj}" --argjson perr "${perr}" '
      . + {scope: $scope, project: ($proj | if . == "" then null else . end), parsed: false,
           parse_error: $perr, permission_counts: null, settings: null}'
  fi
}

collect_settings() {
  local scope path proj
  while IFS="${US}" read -r scope path proj; do
    settings_record "${scope}" "${path}" "${proj}"
  done < <(settings_targets)
}

# 3. hooks. script_check CMD PROJECT_DIR PLUGIN_ROOT: JSON about the script.
script_check() {
  local cmd="$1" projdir="$2" proot="$3" tok base path="" toks=()
  case "${cmd}" in
    *\"* | *"'"*)
      printf '{"script_path":null,"script_exists":null,"script_executable":null,"script_note":"command has quotes; path not parsed"}'
      return 0
      ;;
    *) ;;
  esac
  read -r -a toks <<<"${cmd}"
  for tok in ${toks[@]+"${toks[@]}"}; do
    tok="${tok//\$\{HOME\}/${HOME}}"
    tok="${tok//\$HOME/${HOME}}"
    tok="${tok//\$\{CLAUDE_PLUGIN_ROOT\}/${proot}}"
    tok="${tok//\$CLAUDE_PLUGIN_ROOT/${proot}}"
    tok="${tok//\$\{CLAUDE_PROJECT_DIR\}/${projdir}}"
    tok="${tok//\$CLAUDE_PROJECT_DIR/${projdir}}"
    if [[ "${tok:0:2}" == "${TILDE}/" ]]; then tok="${HOME}/${tok:2}"; fi
    if [[ "${tok}" == ./* && -n "${projdir}" ]]; then tok="${projdir}/${tok#./}"; fi
    [[ "${tok}" == /* ]] || continue
    base="${tok##*/}"
    case "${base}" in
      bash | sh | zsh | env | python | python3 | node | uv | uvx | npx | bun | deno | ruby | perl) continue ;;
      *) ;;
    esac
    path="${tok}"
    break
  done
  if [[ -z "${path}" ]]; then
    printf '{"script_path":null,"script_exists":null,"script_executable":null}'
    return 0
  fi
  local ex=false xe=false
  [[ -e "${path}" ]] && ex=true
  [[ -x "${path}" && -f "${path}" ]] && xe=true
  jq -n -c --arg p "${path}" --argjson e "${ex}" --argjson x "${xe}" "${JQLIB}"'
    {script_path: ($p | redcmd), script_exists: $e, script_executable: $x}'
}

# hook_finish PLUGIN_ROOT: stdin hook lines -> hook lines with script checks.
hook_finish() {
  local proot="$1" line cmd proj chk
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    cmd="$(jq -r '.command // ""' <<<"${line}")"
    proj="$(jq -r '.project // ""' <<<"${line}")"
    chk="$(script_check "${cmd}" "${proj}" "${proot}")"
    jq -c --argjson c "${chk}" "${JQLIB}"' . + $c | .command |= redcmd' <<<"${line}"
  done
}

# enabled plugin keys (name@marketplace) from every parsed settings record.
enabled_plugin_keys() {
  printf '%s\n' "${SETTINGS_LINES}" | jq -r -s '
    [.[] | select(.parsed == true) | (.settings | if type == "object" then (.enabledPlugins // {}) else {} end)
     | if type == "object" then to_entries[] | select(.value == true) | .key else empty end] | unique | .[]'
}

# plugin_listed_paths KEY: install paths for KEY from installed_plugins.json (empty if absent, malformed or no entry).
plugin_listed_paths() {
  if can_read_file "${INSTALLED}"; then
    jq -r --arg k "$1" '(.plugins[$k] // []) | if type == "array" then .[] else empty end | .installPath // empty' "${INSTALLED}" 2>/dev/null
  fi
}

# plugin_fallback_note KEY: a note when the install paths for KEY come from the cache glob, else nothing.
plugin_fallback_note() {
  [[ -n "$(plugin_listed_paths "$1")" ]] || printf '%s' "install path from cache glob: no usable installed_plugins.json entry"
}

# plugin_install_paths KEY: installed paths from installed_plugins.json, else the cache glob.
plugin_install_paths() {
  local key="$1" name mp paths d
  name="${key%@*}"
  mp="${key#*@}"
  paths="$(plugin_listed_paths "${key}")"
  if [[ -z "${paths}" ]]; then
    for d in "${PLUGDIR}/cache/${mp}/${name}"/*/; do
      [[ -d "${d}" ]] && paths="${paths}${d%/}"$'\n'
    done
  fi
  printf '%s' "${paths}" | sed '/^$/d'
}

collect_hooks() {
  local key ip hf meta fnote ip_list
  # settings-file hooks
  printf '%s\n' "${SETTINGS_LINES}" | jq -c "${JQLIB}"'
    select(.parsed == true) | . as $f
    | ($f.settings | if type == "object" then (.hooks // {}) else {} end)
    | hook_entries(.; $f.scope; $f.path; $f.project)' | hook_finish ""
  # plugin hooks
  while IFS= read -r key; do
    [[ -n "${key}" ]] || continue
    ip_list="$(plugin_install_paths "${key}")"
    fnote="$(plugin_fallback_note "${key}")"
    if [[ -z "${ip_list}" ]]; then
      jq -n -c --arg k "${key}" '{record: "plugin_hook_file", plugin: $k, path: null, readable: false, reason: "absent", note: "plugin not installed on disk"}'
      continue
    fi
    while IFS= read -r ip; do
      hf="${ip}/hooks/hooks.json"
      meta="$(file_meta "${hf}")"
      printf '%s' "${meta}" | jq -c --arg k "${key}" --arg n "${fnote}" \
        '. + {record: "plugin_hook_file", plugin: $k} + (if $n != "" then {note: $n} else {} end)'
      if can_read_file "${hf}" && jq empty "${hf}" >/dev/null 2>&1; then
        jq -c "${JQLIB}"' (if (.hooks | type) == "object" then .hooks else . end)
          | hook_entries(.; "plugin:" + $k; $src; null)' --arg k "${key}" --arg src "${hf}" "${hf}" | hook_finish "${ip}"
      fi
    done <<<"${ip_list}"
  done < <(enabled_plugin_keys)
}

collect_git_hooks() {
  local hp="" dir names="" f
  if command -v git >/dev/null 2>&1; then
    hp="$(git config --global --get core.hooksPath 2>/dev/null)"
  fi
  if [[ -z "${hp}" ]]; then
    jq -n -c '{core_hooksPath: null, configured: false, dir: null, files: []}'
    return 0
  fi
  dir="${hp}"
  if [[ "${dir:0:2}" == "${TILDE}/" ]]; then dir="${HOME}/${dir:2}"; fi
  if can_read_dir "${dir}"; then
    while IFS= read -r f; do
      [[ -n "${f}" ]] && names="${names}${f##*/}"$'\n'
    done < <(find -L "${dir}" -maxdepth 1 -type f 2>/dev/null | sort)
    jq -n -c --arg hp "${hp}" --arg d "${dir}" --argjson n "$(printf '%s' "${names}" | names_json)" \
      '{core_hooksPath: $hp, configured: true, dir: {path: $d, readable: true, reason: null}, files: $n}'
  else
    jq -n -c --arg hp "${hp}" --arg d "${dir}" --arg r "$([[ -e "${dir}" ]] && echo unreadable || echo absent)" \
      '{core_hooksPath: $hp, configured: true, dir: {path: $d, readable: false, reason: $r}, files: []}'
  fi
}

# ---- 4. plugins -------------------------------------------------------------
# collect_synced: the plugins/synced store (claude.ai sync), its own source; says nothing about enabled.
collect_synced() {
  local root="${PLUGDIR}/synced" bucket m name one lines=""
  if ! can_read_dir "${root}"; then
    jq -n -c --arg d "${root}" --arg r "$([[ -e "${root}" ]] && echo unreadable || echo absent)" \
      '{source: "plugins/synced (claude.ai sync); not enabledPlugins", path: $d, readable: false, reason: $r, entries: []}'
    return 0
  fi
  for bucket in "${root}"/*/; do
    [[ -d "${bucket}" ]] || continue
    bucket="${bucket%/}"
    for m in "${bucket}"/*.meta.json; do
      [[ -f "${m}" ]] || continue
      name="${m##*/}"
      name="${name%.meta.json}"
      one="$(jq -c --arg n "${name}" --arg b "${bucket}" --arg p "${bucket}/${name}" --arg dir "$([[ -d "${bucket}/${name}" ]] && echo true || echo false)" \
        --slurpfile mf "$(can_read_file "${bucket}/manifest.json" && jq empty "${bucket}/manifest.json" 2>/dev/null && printf '%s' "${bucket}/manifest.json" || printf '/dev/null')" '
        (if type == "object" then . else {} end) as $m
        | ([$mf[0] | (.plugins // []) | if type == "array" then .[] else empty end | select(type == "object" and .pluginId == $m.server_plugin_id)] | first // {}) as $e
        | {name: $n, id: ($m.server_plugin_id // null), version: ($e.version // null),
           marketplace: ($m.marketplace_name // null), installation_preference: ($m.installation_preference // null),
           enabled: null, path: $p, dir_present: ($dir == "true"), bucket: $b}' "${m}" 2>/dev/null)" || one=""
      [[ -n "${one}" ]] ||
        one="$(jq -n -c --arg n "${name}" --arg p "${bucket}/${name}" '{name: $n, path: $p, readable: false, reason: "unparseable meta.json"}')"
      lines="${lines}${one}"$'\n'
    done
  done
  printf '%s' "${lines}" | jq -s -c --arg d "${root}" \
    '{source: "plugins/synced (claude.ai sync); not enabledPlugins", path: $d, readable: true, reason: null,
      note: "enabled is null: the synced store records installation_preference only", entries: .}'
}

collect_plugins() {
  local enabled known installed disk mk="${PLUGDIR}/known_marketplaces.json" cache="${PLUGDIR}/cache" lines="" d
  enabled="$(printf '%s\n' "${SETTINGS_LINES}" | jq -c -s '
    [.[] | select(.parsed == true) | select((.settings | type) == "object" and ((.settings.enabledPlugins // null) != null))
     | {scope, path, project, enabledPlugins: .settings.enabledPlugins}]')"
  if can_read_file "${mk}" && jq empty "${mk}" >/dev/null 2>&1; then
    known="$(file_meta_parsed "${mk}" | jq -c --slurpfile s "${mk}" "${JQLIB}"' . + {marketplaces:
      ($s[0] | if type == "object" then [to_entries[] | {name: .key,
        source_type: (try .value.source.source catch null),
        repo: (try .value.source.repo catch null),
        url_host: (try (.value.source.url | hostof) catch null)}] else [] end)}')"
  else
    known="$(file_meta_parsed "${mk}" | jq -c '. + {marketplaces: []}')"
  fi
  if can_read_file "${INSTALLED}" && jq empty "${INSTALLED}" >/dev/null 2>&1; then
    installed="$(file_meta_parsed "${INSTALLED}" | jq -c --slurpfile s "${INSTALLED}" '. + {plugins:
      ($s[0] | (.plugins // {}) | if type == "object" then [to_entries[] | .key as $k
        | (.value | if type == "array" then .[] else . end) | select(type == "object")
        | {name: $k, version: (.version // null), scope: (.scope // null), installPath: (.installPath // null)}] else [] end)}')"
  else
    installed="$(file_meta_parsed "${INSTALLED}" | jq -c '. + {plugins: []}')"
  fi
  if can_read_dir "${cache}"; then
    while IFS= read -r d; do
      [[ -n "${d}" ]] && lines="${lines}${d#"${cache}"/}"$'\n'
    done < <(find -L "${cache}" -mindepth 3 -maxdepth 3 -type d 2>/dev/null | sort)
    disk="$(printf '%s' "${lines}" | jq -R -s -c --arg d "${cache}" '
      {path: $d, readable: true, reason: null,
       entries: (split("\n") | map(select(. != "") | split("/") | select(length == 3)
         | {marketplace: .[0], plugin: .[1], version: .[2]}))}')"
  else
    disk="$(jq -n -c --arg d "${cache}" --arg r "$([[ -e "${cache}" ]] && echo unreadable || echo absent)" \
      '{path: $d, readable: false, reason: $r, entries: []}')"
  fi
  jq -n -c --argjson e "${enabled}" --argjson k "${known}" --argjson i "${installed}" --argjson d "${disk}" \
    --argjson y "$(collect_synced)" \
    '{enabled: $e, known_marketplaces: $k, installed: $i, on_disk: $d, synced: $y}'
}

# ---- 5. MCP servers ---------------------------------------------------------
collect_mcp() {
  local src="" srv="" p key ip mcpj pj fnote cj_ok=false
  src="$(file_meta_parsed "${CLAUDE_JSON}" | jq -c '. + {label: "claude.json"}')"$'\n'
  if can_read_file "${CLAUDE_JSON}" && jq empty "${CLAUDE_JSON}" >/dev/null 2>&1; then
    cj_ok=true
    srv="${srv}$(jq -c --arg src "${CLAUDE_JSON}" "${JQLIB}"' (.mcpServers // {}) | mcp_list("user"; $src)' "${CLAUDE_JSON}")"$'\n'
  fi
  if [[ "${cj_ok}" == true ]]; then
    srv="${srv}$(jq -c --arg src "${CLAUDE_JSON}" "${JQLIB}"'
      (try (.projects | to_entries[]) catch empty) | . as $e
      | ($e.value | if type == "object" then (.mcpServers // {}) else {} end) | mcp_list("local:" + $e.key; $src)' "${CLAUDE_JSON}")"$'\n'
  fi
  for p in ${projects[@]+"${projects[@]}"}; do
    mcpj="${p}/.mcp.json"
    src="${src}$(file_meta_parsed "${mcpj}" | jq -c --arg l "project:${p}" '. + {label: $l}')"$'\n'
    if can_read_file "${mcpj}" && jq empty "${mcpj}" >/dev/null 2>&1; then
      srv="${srv}$(jq -c --arg src "${mcpj}" --arg p "${p}" "${JQLIB}"' (.mcpServers // {}) | mcp_list("project:" + $p; $src)' "${mcpj}")"$'\n'
    fi
  done
  while IFS= read -r key; do
    [[ -n "${key}" ]] || continue
    fnote="$(plugin_fallback_note "${key}")"
    while IFS= read -r ip; do
      [[ -n "${ip}" ]] || continue
      for pj in "${ip}/.mcp.json" "${ip}/.claude-plugin/plugin.json"; do
        if [[ "${pj}" == */plugin.json && ! -e "${pj}" ]]; then continue; fi
        src="${src}$(file_meta_parsed "${pj}" | jq -c --arg l "plugin:${key}" --arg n "${fnote}" \
          '. + {label: $l} + (if $n != "" then {note: $n} else {} end)')"$'\n'
        if can_read_file "${pj}" && jq empty "${pj}" >/dev/null 2>&1; then
          srv="${srv}$(jq -c --arg src "${pj}" --arg k "${key}" "${JQLIB}"'
            (if (.mcpServers | type) == "object" then .mcpServers else (if input_filename | test("plugin.json$") then {} else . end) end)
            | mcp_list("plugin:" + $k; $src)' "${pj}")"$'\n'
        fi
      done
    done < <(plugin_install_paths "${key}")
  done < <(enabled_plugin_keys)
  local policy
  policy="$(printf '%s\n' "${SETTINGS_LINES}" | jq -c -s "${JQLIB}"'
    [.[] | select(.parsed == true and (.settings | type) == "object") | . as $f
     | ($f.settings | {allowedMcpServers, deniedMcpServers, enabledMcpjsonServers, disabledMcpjsonServers, enableAllProjectMcpServers}
        | with_entries(select(.value != null))
        | with_entries(if (.value | type) == "array" then .value |= map(if type == "object" and (.serverCommand | type) == "array" then .serverCommand |= redargs else . end) else . end)) as $p
     | select(($p | length) > 0) | {scope: $f.scope, path: $f.path, project: $f.project} + $p]')"
  local stale="null" sf
  if [[ -n "${STALE_JSON}" && -e "${STALE_JSON}" ]]; then
    stale="$(file_meta "${STALE_JSON}" | jq -c '{path, mtime_epoch, mtime, bytes}')"
  fi
  sf="$(file_meta_parsed "${CLAUDE_JSON}" | jq -c --arg r "${STATE_REASON}" --argjson st "${stale}" \
    '{path, readable, absent_reason: .reason, parsed, parse_error, used_because: $r, stale_candidate: $st}')"
  jq -n -c --argjson s "$(printf '%s' "${src}" | jq -s -c '.')" --argjson v "$(printf '%s' "${srv}" | jq -s -c '.')" \
    --argjson p "${policy}" --argjson sf "${sf}" '{state_file: $sf, sources: $s, servers: $v, policy: $p}'
}

# ---- 6. instruction files ---------------------------------------------------
inst_file() { # scope kind path
  file_meta "$3" hash | jq -c --arg s "$1" --arg k "$2" '. + {scope: $s, kind: $k}'
}
inst_dir() { # scope kind dir maxdepth namepattern
  local f
  if ! can_read_dir "$3"; then
    file_meta "$3" | jq -c --arg s "$1" --arg k "$2" '. + {scope: $s, kind: $k, readable: false} | .reason //= "unreadable"'
    return 0
  fi
  while IFS= read -r f; do
    [[ -n "${f}" ]] && inst_file "$1" "$2" "${f}"
  done < <(find -L "$3" -maxdepth "$4" -type f -name "$5" 2>/dev/null | sort)
}

collect_instructions() {
  local p
  inst_file user claude-md "${CLAUDE_DIR}/CLAUDE.md"
  inst_dir user rules "${CLAUDE_DIR}/rules" 20 '*'
  inst_dir user docs "${CLAUDE_DIR}/docs" 1 '*.md'
  for p in ${projects[@]+"${projects[@]}"}; do
    inst_file "project:${p}" claude-md "${p}/CLAUDE.md"
    inst_file "project:${p}" claude-local-md "${p}/CLAUDE.local.md"
    inst_file "project:${p}" agents-md "${p}/AGENTS.md"
    inst_file "project:${p}" claude-dir-md "${p}/.claude/CLAUDE.md"
    inst_dir "project:${p}" rules "${p}/.claude/rules" 20 '*'
  done
}

# ---- 7. skills, agents, commands, output styles -----------------------------
named_dir() { # scope kind dir type(d|f) maxdepth
  local scope="$1" kind="$2" dir="$3" typ="$4" depth="$5" f names="" r
  if ! can_read_dir "${dir}"; then
    jq -n -c --arg s "${scope}" --arg k "${kind}" --arg d "${dir}" --arg r "$([[ -e "${dir}" ]] && echo unreadable || echo absent)" \
      '{scope: $s, kind: $k, dir: $d, readable: false, reason: $r, names: []}'
    return 0
  fi
  if [[ "${typ}" == "d" ]]; then
    while IFS= read -r f; do
      [[ -n "${f}" ]] && names="${names}${f##*/}"$'\n'
    done < <(find -L "${dir}" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
  else
    while IFS= read -r f; do
      [[ -n "${f}" ]] || continue
      r="${f#"${dir}"/}"
      names="${names}${r%.md}"$'\n'
    done < <(find -L "${dir}" -maxdepth "${depth}" -type f -name '*.md' 2>/dev/null | sort)
  fi
  jq -n -c --arg s "${scope}" --arg k "${kind}" --arg d "${dir}" --argjson n "$(printf '%s' "${names}" | names_json)" \
    '{scope: $s, kind: $k, dir: $d, readable: true, reason: null, names: $n}'
}

collect_extensions() {
  local scope p
  named_dir user skills "${CLAUDE_DIR}/skills" d 1
  named_dir user agents "${CLAUDE_DIR}/agents" f 5
  named_dir user commands "${CLAUDE_DIR}/commands" f 5
  named_dir user output-styles "${CLAUDE_DIR}/output-styles" f 1
  for p in ${projects[@]+"${projects[@]}"}; do
    scope="project:${p}"
    named_dir "${scope}" skills "${p}/.claude/skills" d 1
    named_dir "${scope}" agents "${p}/.claude/agents" f 5
    named_dir "${scope}" commands "${p}/.claude/commands" f 5
    named_dir "${scope}" output-styles "${p}/.claude/output-styles" f 1
  done
}

# ---- 8. wrappers ------------------------------------------------------------
collect_wrappers() {
  local name cv ta lcv line path resolved="" tgt
  for name in claude gh git; do
    cv="$(command -v "${name}" 2>/dev/null)"
    ta="$(bash -c "type -a ${name}" </dev/null 2>/dev/null)"
    lcv="$(bash -c "command -v ${name}" </dev/null 2>/dev/null | tail -n 1)"
    resolved=""
    while IFS= read -r path; do
      [[ -n "${path}" ]] || continue
      tgt="$(resolve_link "${path}")"
      resolved="${resolved}$(jq -n -c --arg p "${path}" --arg t "${tgt}" \
        '{path: $p, is_symlink: ($t != ""), symlink_target: (if $t == "" then null else $t end)}')"$'\n'
    done < <(
      {
        printf '%s\n' "${cv}" "${lcv}"
        printf '%s\n' "${ta}" | sed -n 's/^.* is \(\/.*\)$/\1/p'
      } | grep '^/' | sort -u
    )
    jq -n -c --arg n "${name}" --arg cv "${cv}" --arg lcv "${lcv}" --arg ta "${ta}" \
      --argjson r "$(printf '%s' "${resolved}" | jq -s -c '.')" '
      {name: $n,
       note: "non-login bash: shell functions defined only in login profiles are not seen",
       command_v: ($cv | if . == "" then null else . end),
       bash_command_v: ($lcv | if . == "" then null else . end),
       type_a: ($ta | split("\n") | map(select(test("^[^ ]+ is ")))),
       found: (($cv != "") or ($lcv != "")),
       resolved: $r}'
  done
}

# ---- 1. host ----------------------------------------------------------------
collect_host() {
  local hn mv cv cvp="" ok=false note=""
  hn="$(hostname 2>/dev/null)"
  mv="$(sw_vers -productVersion 2>/dev/null)"
  if command -v claude >/dev/null 2>&1; then
    cvp="$(command -v claude)"
    if command -v perl >/dev/null 2>&1; then
      cv="$(perl -e 'alarm shift; exec @ARGV' 10 claude --version 2>/dev/null </dev/null | head -n 1)"
      [[ -n "${cv}" ]] && ok=true
    else
      cv=""
      note="perl missing: version not run"
    fi
  else
    cv=""
  fi
  jq -n -c --arg hn "${hn}" --arg mv "${mv}" --arg cv "${cv}" --arg cvp "${cvp}" --argjson ok "${ok}" --arg note "${note}" \
    --arg ts "$(date '+%Y-%m-%dT%H:%M:%S%z')" --arg tz "$(date '+%Z')" --arg home "${HOME}" --arg os "$(uname -s)" \
    --arg cd "${CLAUDE_DIR}" --arg cs "${CONFIG_SOURCE}" '
    def nn: if . == "" then null else . end;
    {hostname: ($hn | nn), os: $os, macos_version: ($mv | nn),
     claude_version: {readable: $ok, path: ($cvp | nn), value: ($cv | nn), timeout_seconds: 10, note: ($note | nn)},
     timestamp: $ts, timezone: $tz, home: $home, config_dir: {path: $cd, source: $cs}}'
}

collect_projects() {
  local p
  for p in ${projects[@]+"${projects[@]}"}; do
    jq -n -c --arg p "${p}" --argjson r "$([[ -d "${p}" ]] && echo true || echo false)" \
      '{path: $p, readable: $r, reason: (if $r then null else "absent" end)}'
  done
}

# ---- assemble ---------------------------------------------------------------
SETTINGS_LINES="$(collect_settings)"

# emit KEY JSON: one {KEY: JSON} line; a collector with no or invalid output becomes an error object.
emit() {
  if [[ -n "$2" ]] && printf '%s' "$2" | jq empty >/dev/null 2>&1; then
    printf '%s' "$2" | jq -c --arg k "$1" '{($k): .}'
  else
    jq -n -c --arg k "$1" '{($k): {error: "collector produced no output"}}'
  fi
}

assemble() {
  emit collector "$(jq -n -c --argjson v "${SCHEMA_VERSION}" '{name: "cc-doctor-collect", schema_version: $v}')"
  emit host "$(collect_host)"
  emit projects "$(collect_projects | jq -s -c '.')"
  emit settings "$(printf '%s\n' "${SETTINGS_LINES}" | jq -s -c '.')"
  local hk
  hk="$(collect_hooks | jq -c -s '.')"
  emit hooks "$(
    jq -n -c --argjson h "${hk}" --argjson g "$(collect_git_hooks)" '
      {entries: [$h[] | select(.record == null)],
       plugin_hook_files: [$h[] | select(.record == "plugin_hook_file") | del(.record)],
       git_hooks: $g}'
  )"
  emit plugins "$(collect_plugins)"
  emit mcp "$(collect_mcp)"
  emit instructions "$(collect_instructions | jq -s -c '.')"
  emit extensions "$(collect_extensions | jq -s -c '.')"
  emit wrappers "$(collect_wrappers | jq -s -c '.')"
}

doc="$(assemble | jq -s 'add')"
if [[ -z "${doc}" ]]; then
  echo "cc-doctor-collect: no document produced" >&2
  exit 1
fi
if [[ -n "${out_file}" ]]; then
  printf '%s\n' "${doc}" >"${out_file}" || {
    echo "cc-doctor-collect: cannot write ${out_file}" >&2
    exit 1
  }
else
  printf '%s\n' "${doc}"
fi
if printf '%s' "${doc}" | jq -e 'any(.[]; type == "object" and keys == ["error"])' >/dev/null; then
  echo "cc-doctor-collect: a collector produced no output (see the error objects)" >&2
  exit 1
fi
