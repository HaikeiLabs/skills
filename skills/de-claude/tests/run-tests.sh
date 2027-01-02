#!/usr/bin/env bash
#
# run-tests.sh — tests for skills/de-claude/scripts/de-claude.sh (scan,
# convert, parity).
#
# Usage:   bash skills/de-claude/tests/run-tests.sh
# Needs:   bash, python3, mktemp. ShellCheck and bash -n are run when available.
#
# Scan fixtures are generated under a temp HOME, so the tests never touch the
# real ~/.claude directory. Convert plan tests run against the static scan
# fixture (tests/fixtures/scan-full.json, fake /home/alice paths); --write
# tests run against a fresh temp home so nothing outside $WORK is touched.
# Parity tests are gen-only/compare — they never call a model endpoint.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../scripts/de-claude.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0

ok() {
  pass=$((pass + 1))
  printf 'ok - %s\n' "$1"
}

ko() {
  fail=$((fail + 1))
  printf 'not ok - %s\n' "$1"
}

check_eq() { # NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    ko "$1 (expected: $2, got: $3)"
  fi
}

assert_json() { # NAME FILE PYEXPR   (PYEXPR is evaluated with d = parsed JSON)
  # The expression is wrapped in parentheses so it may span several lines.
  local name="$1" file="$2" expr="$3"
  if python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if eval(sys.argv[2]) else 1)
' "$file" "($expr)" 2>"$WORK/assert.err"; then
    ok "$name"
  else
    ko "$name (assert failed: $expr)"
    sed 's/^/    /' "$WORK/assert.err" >&2
  fi
}

run_scan() { # OUT_FILE ERR_FILE HOME_DIR [REPO_DIR...]
  local out="$1" err="$2" home="$3"
  shift 3
  local rc=0
  HOME="$home" bash "$SCRIPT" scan "$@" >"$out" 2>"$err" || rc=$?
  printf '%s' "$rc"
}

CONVERT_FIXTURE="$HERE/fixtures/scan-full.json"
PARITY_SKILL="$HERE/fixtures/parity-skill-sample"

run_convert() { # OUT_FILE ERR_FILE [args...]  (stdin closed; scan passed as arg)
  local out="$1" err="$2"
  shift 2
  local rc=0
  bash "$SCRIPT" convert "$@" >"$out" 2>"$err" </dev/null || rc=$?
  printf '%s' "$rc"
}

run_parity() { # OUT_FILE ERR_FILE [args...]
  local out="$1" err="$2"
  shift 2
  local rc=0
  bash "$SCRIPT" parity "$@" >"$out" 2>"$err" </dev/null || rc=$?
  printf '%s' "$rc"
}

dump_err() { # ERR_FILE LABEL — show a scan's stderr when it exited unexpectedly
  printf '%s\n' "--- stderr of $2 ---" >&2
  sed 's/^/    /' "$1" >&2
}

validate_suite() { # SUITE_JSON — validate against the pinned agentware eval-suite schema
  # Pinned copy of the runner's JSON Schema (tests/fixtures/eval-suite-schema.json,
  # generated from haikeilabs-agentware's suite pydantic models). The mini
  # validator below implements exactly the constructs that schema uses, so the
  # generated suite is checked against the runner's real contract, not ours.
  python3 - "$1" "$HERE/fixtures/eval-suite-schema.json" <<'PY'
import json
import re
import sys

doc = json.load(open(sys.argv[1]))
schema = json.load(open(sys.argv[2]))


def resolve(ref):
    node = schema
    for part in ref.lstrip("#/").split("/"):
        node = node[part]
    return node


def check(value, sch, path):
    if "$ref" in sch:
        return check(value, resolve(sch["$ref"]), path)
    if "anyOf" in sch:
        best = None
        for branch in sch["anyOf"]:
            errs = check(value, branch, path)
            if not errs:
                return []
            best = best if best is not None else errs
        return best or []
    if sch.get("type") == "object" or "properties" in sch:
        if not isinstance(value, dict):
            return ["%s: expected object" % path]
        errs = []
        props = sch.get("properties") or {}
        for key in value:
            if key in props:
                errs += check(value[key], props[key], "%s.%s" % (path, key))
            elif sch.get("additionalProperties") is False:
                errs.append("%s: unexpected key %r" % (path, key))
        for req in sch.get("required") or []:
            if req not in value:
                errs.append("%s: missing required key %r" % (path, req))
        return errs
    if sch.get("type") == "array":
        if not isinstance(value, list):
            return ["%s: expected array" % path]
        errs = []
        if "minItems" in sch and len(value) < sch["minItems"]:
            errs.append("%s: needs at least %d items" % (path, sch["minItems"]))
        items = sch.get("items")
        if items:
            for i, item in enumerate(value):
                errs += check(item, items, "%s[%d]" % (path, i))
        return errs
    if sch.get("type") == "string":
        if not isinstance(value, str):
            return ["%s: expected string" % path]
        errs = []
        if "minLength" in sch and len(value) < sch["minLength"]:
            errs.append("%s: shorter than minLength" % path)
        if "pattern" in sch and not re.search(sch["pattern"], value):
            errs.append("%s: does not match pattern %s" % (path, sch["pattern"]))
        return errs
    if sch.get("type") == "integer":
        if isinstance(value, bool) or not isinstance(value, int):
            return ["%s: expected integer" % path]
        errs = []
        if "minimum" in sch and value < sch["minimum"]:
            errs.append("%s: below minimum" % path)
        return errs
    if sch.get("type") == "boolean":
        return [] if isinstance(value, bool) else ["%s: expected boolean" % path]
    if sch.get("type") == "null":
        return [] if value is None else ["%s: expected null" % path]
    if "enum" in sch:
        return [] if value in sch["enum"] else ["%s: not one of %s" % (path, sch["enum"])]
    if "const" in sch:
        return [] if value == sch["const"] else ["%s: must be %r" % (path, sch["const"])]
    return []


problems = check(doc, schema, "suite")
if problems:
    sys.stderr.write("\n".join(problems) + "\n")
    sys.exit(1)
PY
}

make_full_fixtures() { # ROOT
  local root="$1"
  mkdir -p "$root/.claude/skills/foo" "$root/.claude/skills/bar" \
    "$root/.claude/plugins" "$root/Library/Application Support/Claude" "$root/repo"
  cat >"$root/.claude/settings.json" <<'JSON'
{
  "permissions": {
    "allow": ["Bash(git status)", "Bash(npm run test:*)"],
    "deny": ["Read(./.env)", "Bash(rm -rf:*)"]
  },
  "enabledPlugins": {"haikei@haikeilabs": true},
  "hooks": {"PreToolUse": []},
  "theme": "dark"
}
JSON
  cat >"$root/.claude.json" <<'JSON'
{
  "mcpServers": {
    "remote-linear": {"type": "http", "url": "https://mcp.linear.app/mcp",
                      "headers": {"Authorization": "Bearer supersecret"}},
    "local-fs": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
                 "env": {"FS_TOKEN": "hunter2"}}
  },
  "projects": {
    "/home/alice/dev/app": {
      "mcpServers": {"pg": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-postgres"]}},
      "enabledMcpjsonServers": ["shared-tools"],
      "disabledMcpjsonServers": [],
      "allowedTools": ["mcp__pg__query"]
    },
    "/home/alice/dev/empty": {}
  },
  "numStartups": 42
}
JSON
  cat >"$root/.claude/skills/foo/SKILL.md" <<'MD'
---
name: foo
description: fixture
---
hello
MD
  printf '# user memory\n' >"$root/.claude/CLAUDE.md"
  cat >"$root/.claude/plugins/config.json" <<'JSON'
{"repositories": {"haikei": {"source": "github"}}}
JSON
  cat >"$root/.claude/plugins/known_marketplaces.json" <<'JSON'
{"claude-plugins-official": {}, "haikei": {}}
JSON
  cat >"$root/Library/Application Support/Claude/claude_desktop_config.json" <<'JSON'
{"mcpServers": {"desktop-fs": {"command": "/usr/local/bin/desktop-fs"}}}
JSON
  cat >"$root/repo/.mcp.json" <<'JSON'
{"mcpServers": {"shared-tools": {"type": "sse", "url": "https://example.com/sse"}}}
JSON
  printf '# project memory\n' >"$root/repo/CLAUDE.md"
  printf '# local memory\n' >"$root/repo/CLAUDE.local.md"
}

# --- 1. scan with full fixtures -----------------------------------------------

FULL="$WORK/full"
mkdir -p "$FULL"
make_full_fixtures "$FULL"
find "$FULL" | sort >"$WORK/before.txt"

rc=$(run_scan "$WORK/full.json" "$WORK/full.err" "$FULL" "$FULL/repo")
check_eq "full fixtures: exit code 0" "0" "$rc"

check_eq "full fixtures: stderr empty (no warnings)" "" "$(cat "$WORK/full.err")"
assert_json "full fixtures: schema key" "$WORK/full.json" 'd["schema"] == "de-claude.scan/v1"'
assert_json "full fixtures: top-level keys stable" "$WORK/full.json" \
  'list(d) == ["schema", "generated_at", "home", "repo", "settings", "claude_json",
              "mcp_servers", "skills", "plugins", "memory", "desktop", "warnings"]'
assert_json "full fixtures: settings allow copied verbatim" "$WORK/full.json" \
  'd["settings"]["permissions"]["allow"] == ["Bash(git status)", "Bash(npm run test:*)"]'
assert_json "full fixtures: settings deny copied verbatim" "$WORK/full.json" \
  'd["settings"]["permissions"]["deny"] == ["Read(./.env)", "Bash(rm -rf:*)"]'
assert_json "full fixtures: settings other keys listed" "$WORK/full.json" \
  'd["settings"]["other_keys"] == ["hooks", "theme"]'
assert_json "full fixtures: enabled plugins listed" "$WORK/full.json" \
  'd["settings"]["enabled_plugins"] == ["haikei@haikeilabs"]'
assert_json "full fixtures: projects_total" "$WORK/full.json" \
  'd["claude_json"]["projects_total"] == 2 and len(d["claude_json"]["projects"]) == 2'
assert_json "full fixtures: project fields carried" "$WORK/full.json" \
  'd["claude_json"]["projects"][0]["path"] == "/home/alice/dev/app"
   and "pg" in d["claude_json"]["projects"][0]["mcp_servers"]
   and d["claude_json"]["projects"][0]["enabled_mcpjson_servers"] == ["shared-tools"]
   and d["claude_json"]["projects"][0]["allowed_tools"] == ["mcp__pg__query"]'
assert_json "full fixtures: other claude.json keys listed" "$WORK/full.json" \
  'd["claude_json"]["other_keys"] == ["numStartups"]'
assert_json "full fixtures: consolidated mcp count" "$WORK/full.json" \
  'd["mcp_servers"]["counts"]["total"] == 5'
assert_json "full fixtures: transports detected" "$WORK/full.json" \
  '{s["name"]: s["transport"] for s in d["mcp_servers"]["servers"]} ==
   {"remote-linear": "http", "local-fs": "stdio", "pg": "stdio",
    "desktop-fs": "stdio", "shared-tools": "sse"}'
assert_json "full fixtures: origins recorded" "$WORK/full.json" \
  'sorted(s["origin"].split(":")[0] for s in d["mcp_servers"]["servers"]) ==
   ["desktop", "project-local", "repo", "user-global", "user-global"]'
assert_json "full fixtures: env values redacted" "$WORK/full.json" \
  'd["claude_json"]["mcp_servers"]["local-fs"]["env"] == {"FS_TOKEN": None}'
assert_json "full fixtures: header values redacted" "$WORK/full.json" \
  'd["claude_json"]["mcp_servers"]["remote-linear"]["headers"] == {"Authorization": None}'
assert_json "full fixtures: skills listed" "$WORK/full.json" \
  '[s["name"] for s in d["skills"]["skills"]] == ["bar", "foo"]
   and [s["has_skill_md"] for s in d["skills"]["skills"]] == [False, True]'
assert_json "full fixtures: plugins inventoried" "$WORK/full.json" \
  'd["plugins"]["installed_repos"] == ["haikei"]
   and d["plugins"]["known_marketplaces"] == ["claude-plugins-official", "haikei"]'
assert_json "full fixtures: memory files found" "$WORK/full.json" \
  'd["memory"]["user_claude_md"]["exists"] is True
   and d["memory"]["repo_claude_md"]["exists"] is True
   and d["memory"]["repo_claude_local_md"]["exists"] is True
   and d["memory"]["desktop_memory_dir"]["exists"] is False'
assert_json "full fixtures: desktop config parsed" "$WORK/full.json" \
  'd["desktop"]["config_exists"] is True
   and "desktop-fs" in d["desktop"]["mcp_servers"]'
assert_json "full fixtures: repo recorded" "$WORK/full.json" \
  "d[\"repo\"] == \"$FULL/repo\" and d[\"home\"] == \"$FULL\""

find "$FULL" | sort >"$WORK/after.txt"
check_eq "full fixtures: scan created nothing (read-only)" \
  "$(cat "$WORK/before.txt")" "$(cat "$WORK/after.txt")"

# --- 2. scan with every input missing ------------------------------------------

EMPTY="$WORK/empty"
mkdir -p "$EMPTY"
rc=$(run_scan "$WORK/empty.json" "$WORK/empty.err" "$EMPTY")
check_eq "missing inputs: exit code 1" "1" "$rc"
check_eq "missing inputs: stdout empty" "" "$(cat "$WORK/empty.json")"
if grep -q "no Claude configuration found" "$WORK/empty.err"; then
  ok "missing inputs: clear stderr message"
else
  ko "missing inputs: clear stderr message (got: $(cat "$WORK/empty.err"))"
fi

# --- 3. scan with malformed JSON -------------------------------------------------

BAD="$WORK/bad"
mkdir -p "$BAD/.claude/skills/only" "$BAD/repo"
printf '{ "permissions": ' >"$BAD/.claude/settings.json"
printf '{ "mcpServers": ' >"$BAD/.claude.json"
mkdir -p "$BAD/.claude/skills/only"
cat >"$BAD/.claude/skills/only/SKILL.md" <<'MD'
---
name: only
description: fixture
---
hello
MD
printf '# memory\n' >"$BAD/.claude/CLAUDE.md"

rc=$(run_scan "$WORK/bad.json" "$WORK/bad.err" "$BAD")
check_eq "malformed JSON: exit code 0 (inventory still produced)" "0" "$rc"
[ "$rc" = "0" ] || dump_err "$WORK/bad.err" "malformed JSON"
assert_json "malformed JSON: output is valid JSON" "$WORK/bad.json" 'd["schema"] == "de-claude.scan/v1"'
assert_json "malformed JSON: settings null" "$WORK/bad.json" 'd["settings"] is None'
assert_json "malformed JSON: claude_json null" "$WORK/bad.json" 'd["claude_json"] is None'
assert_json "malformed JSON: warnings name both files" "$WORK/bad.json" \
  'len(d["warnings"]) == 2
   and any(".claude/settings.json" in w for w in d["warnings"])
   and any(".claude.json" in w for w in d["warnings"])'
if grep -q "malformed JSON in" "$WORK/bad.err"; then
  ok "malformed JSON: stderr names the offending file"
else
  ko "malformed JSON: stderr names the offending file"
fi

# --- 4. repo-only config is still found -------------------------------------------

REPOONLY="$WORK/repoonly"
mkdir -p "$REPOONLY/repo"
printf '{"mcpServers": {"shared": {"type": "http", "url": "https://example.com/mcp"}}}' \
  >"$REPOONLY/repo/.mcp.json"
rc=$(run_scan "$WORK/repoonly.json" "$WORK/repoonly.err" "$REPOONLY" "$REPOONLY/repo")
check_eq "repo-only: exit code 0" "0" "$rc"
[ "$rc" = "0" ] || dump_err "$WORK/repoonly.err" "repo-only"
assert_json "repo-only: settings null, one mcp server" "$WORK/repoonly.json" \
  'd["settings"] is None and d["mcp_servers"]["counts"]["total"] == 1
   and d["mcp_servers"]["servers"][0]["origin"].startswith("repo:")'

# --- 5. usage and exit codes --------------------------------------------------------

rc=0
HOME="$EMPTY" bash "$SCRIPT" >"$WORK/noargs.json" 2>"$WORK/noargs.err" || rc=$?
check_eq "no subcommand: exit code 2" "2" "$rc"
check_eq "no subcommand: stdout empty" "" "$(cat "$WORK/noargs.json")"
if grep -q "missing subcommand" "$WORK/noargs.err"; then
  ok "no subcommand: stderr explains"
else
  ko "no subcommand: stderr explains"
fi

HOME="$EMPTY" bash "$SCRIPT" frobnicate >"$WORK/badcmd.json" 2>"$WORK/badcmd.err" || rc=$?
check_eq "unknown subcommand: exit code 2" "2" "$rc"

HOME="$EMPTY" bash "$SCRIPT" scan /nonexistent-dir-xyz >"$WORK/badrepo.json" 2>"$WORK/badrepo.err" || rc=$?
check_eq "repo path not a directory: exit code 2" "2" "$rc"

HOME="$EMPTY" bash "$SCRIPT" scan "$EMPTY" extra >"$WORK/twoargs.json" 2>"$WORK/twoargs.err" || rc=$?
check_eq "two repo args: exit code 2" "2" "$rc"

HOME="$EMPTY" bash "$SCRIPT" --help >"$WORK/help.json" 2>"$WORK/help.err"
check_eq "--help: exit code 0" "0" "$?"
if grep -q "scan \[REPO_PATH\]" "$WORK/help.json"; then
  ok "--help: usage on stdout"
else
  ko "--help: usage on stdout"
fi

# --- 6. convert: plan mode against the static scan fixture ----------------------

PLAN="$WORK/plan.json"
rc=$(run_convert "$PLAN" "$WORK/plan.err" "$CONVERT_FIXTURE")
check_eq "convert plan: exit code 0" "0" "$rc"
[ "$rc" = "0" ] || sed 's/^/    /' "$WORK/plan.err" >&2
assert_json "convert plan: schema and mode" "$PLAN" \
  'd["schema"] == "de-claude.plan/v1" and d["mode"] == "plan"'
assert_json "convert plan: top-level keys stable" "$PLAN" \
  'list(d) == ["schema", "generated_at", "mode", "scan", "workspace", "group",
              "summary", "notes", "actions", "review", "warnings"]'
assert_json "convert plan: scan embedded verbatim" "$PLAN" \
  'd["scan"]["schema"] == "de-claude.scan/v1" and d["scan"]["home"] == "/home/alice"'
assert_json "convert plan: summary counts" "$PLAN" \
  'd["summary"] == {"actions": 11, "commands": 11,
                    "by_area": {"policies": 7, "connectors": 1, "memory": 2, "skills": 1},
                    "review": 21, "warnings": 0}'
assert_json "convert plan: plan-level notes" "$PLAN" \
  'd["notes"][0].startswith("deny wins")
   and "no catch-all shell:* deny" in d["notes"][1]
   and "slightly broader" in d["notes"][2]
   and "never dropped" in d["notes"][3]'

assert_json "convert plan: exact Bash rule row" "$PLAN" \
  "d[\"actions\"][0][\"id\"] == \"policy-allow-001\"
   and d[\"actions\"][0][\"source\"] == \"settings.permissions.allow[0]\"
   and d[\"actions\"][0][\"value\"] == {\"claude\": \"Bash(git status)\", \"access\": \"allow\",
                                    \"kei_target\": \"shell:git status\"}
   and d[\"actions\"][0][\"command\"] ==
       \"kei policy create --workspace WS --group GROUP --allow 'shell:git status' --yes\""
assert_json "convert plan: wildcard Bash rule row" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "policy-allow-002")["value"]["kei_target"]
       == "shell:npm run test"'
assert_json "convert plan: deny path row with deny-wins note" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "policy-deny-001")["value"]["kei_target"]
       == "path:./.env"
   and any("deny wins" in n for n in
           next(a for a in d["actions"] if a["id"] == "policy-deny-001")["notes"])'
assert_json "convert plan: deny wildcard shell row" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "policy-deny-002")["value"]["kei_target"]
       == "shell:rm -rf"'
assert_json "convert plan: skill rule row" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "policy-allow-003")["value"]["kei_target"]
       == "skill:pdf"'
assert_json "convert plan: mcp tool rule row" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "policy-allow-004")["value"]["kei_target"]
       == "tool:query"
   and any("kei connector" in n for n in
           next(a for a in d["actions"] if a["id"] == "policy-allow-004")["notes"])'
assert_json "convert plan: connector action" "$PLAN" \
  'next(a for a in d["actions"] if a["area"] == "connectors")["value"]["slug"]
       == "shared_tools"
   and "--template custom_mcp" in
       next(a for a in d["actions"] if a["area"] == "connectors")["command"]
   and "--kind mcp" in
       next(a for a in d["actions"] if a["area"] == "connectors")["command"]
   and "--mcp-url https://example.com/sse" in
       next(a for a in d["actions"] if a["area"] == "connectors")["command"]'
assert_json "convert plan: memory repo action" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "memory-001")["target"]
       == "/home/alice/repo/AGENTS.md"
   and next(a for a in d["actions"] if a["id"] == "memory-001")["command"]
       == "cp -p /home/alice/repo/CLAUDE.md /home/alice/repo/AGENTS.md"'
assert_json "convert plan: memory user action targets Pi agent dir" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "memory-002")["target"]
       == "/home/alice/.pi/agent/AGENTS.md"'
assert_json "convert plan: skill install action" "$PLAN" \
  'next(a for a in d["actions"] if a["id"] == "skill-001")["target"]
       == "/home/alice/.agents/skills/foo"
   and next(a for a in d["actions"] if a["id"] == "skill-001")["command"]
       == "cp -R -p /home/alice/.claude/skills/foo /home/alice/.agents/skills/foo"
   and not any("ln -sfn" in n and "opencode" in n
               for n in next(a for a in d["actions"] if a["id"] == "skill-001")["notes"])
   and any("ln -sfn" in n and "cursor" in n
           for n in next(a for a in d["actions"] if a["id"] == "skill-001")["notes"])'
assert_json "convert plan: skill install note says OpenCode reads the shared dir" "$PLAN" \
  'any("serves Codex, OpenCode and Pi" in n
       for n in next(a for a in d["actions"] if a["id"] == "skill-001")["notes"])'

assert_json "convert plan: file-tool allow is a review item" "$PLAN" \
  'any("allow Read by default" in r["reason"]
       and r["value"]["claude"] == "Read(./src/**)"
       for r in d["review"] if r["area"] == "policies")'
assert_json "convert plan: bare Bash allow and deny reviewed" "$PLAN" \
  'any("blanket shell allow" in r["reason"]
       and r["value"] == {"claude": "Bash", "access": "allow"}
       for r in d["review"] if r["area"] == "policies")
   and any("catch-all shell deny" in r["reason"] and r["value"] == {"claude": "Bash", "access": "deny"}
           for r in d["review"] if r["area"] == "policies")'
assert_json "convert plan: mid-word wildcard reviewed" "$PLAN" \
  'any("word boundaries" in r["reason"]
       and r["value"]["claude"] == "Bash(docker *compose*)"
       for r in d["review"] if r["area"] == "policies")'
assert_json "convert plan: bare Skill and server-scoped mcp reviewed" "$PLAN" \
  'any("no skill name" in r["reason"] for r in d["review"] if r["area"] == "policies")
   and any("one row per tool" in r["reason"]
           and r["value"]["claude"] == "mcp__pg"
           for r in d["review"] if r["area"] == "policies")'
assert_json "convert plan: web rules reviewed" "$PLAN" \
  'any("no direct kei equivalent" in r["reason"]
       and r["value"]["claude"] == "WebFetch(domain:example.com)"
       for r in d["review"] if r["area"] == "policies")'
assert_json "convert plan: non-string entry reviewed" "$PLAN" \
  'any("non-string" in r["reason"] and r["value"]["entry"] == 42
       for r in d["review"] if r["area"] == "policies")'
assert_json "convert plan: project allowedTools reviewed" "$PLAN" \
  'any("allowedTools" in r["reason"]
       and r["value"]["projects"] == ["/home/alice/dev/app"]
       for r in d["review"] if r["area"] == "policies")'
assert_json "convert plan: credential-bearing server is plan-only" "$PLAN" \
  'any("plan-only" in r["reason"] and "credentials" in r["reason"]
       and "per_user" in r["reason"]
       and r["value"]["name"] == "remote-linear"
       and r["suggestion"] == "kei-mcp-connectors skill"
       for r in d["review"] if r["area"] == "connectors")'
assert_json "convert plan: stdio servers reported, never dropped" "$PLAN" \
  'sum(1 for r in d["review"] if r["area"] == "connectors"
       and r["value"].get("transport") == "stdio") == 3
   and all("never dropped" in r["reason"]
           for r in d["review"] if r["area"] == "connectors"
           and r["value"].get("transport") == "stdio")
   and any(r["value"].get("name") == "local-fs"
           and r["value"]["config"]["env"] == {"FS_TOKEN": None}
           for r in d["review"] if r["area"] == "connectors")'
assert_json "convert plan: insecure and unknown transports reviewed" "$PLAN" \
  'any("must be https" in r["reason"] and r["value"]["name"] == "legacy-api"
       for r in d["review"] if r["area"] == "connectors")
   and any("could not be classified" in r["reason"]
           and r["value"]["name"] == "mystery"
           for r in d["review"] if r["area"] == "connectors")'
assert_json "convert plan: global memory flavors reviewed" "$PLAN" \
  'any("unverified" in r["reason"]
       and "~/.codex/AGENTS.md" in r["value"]["candidates"]
       for r in d["review"] if r["area"] == "memory")'
assert_json "convert plan: personal notes reviewed" "$PLAN" \
  'any("personal notes" in r["reason"]
       and r["value"]["path"] == "/home/alice/repo/CLAUDE.local.md"
       for r in d["review"] if r["area"] == "memory")'
assert_json "convert plan: skill without SKILL.md reviewed" "$PLAN" \
  'any("no SKILL.md" in r["reason"] and r["source"] == "skills.skills.bar"
       for r in d["review"] if r["area"] == "skills")
   and any("non-directory entries" in r["reason"]
           and r["value"]["entries"] == ["notes.txt"]
           for r in d["review"] if r["area"] == "skills")'
assert_json "convert plan: plugins are plan-only review items" "$PLAN" \
  'sum(1 for r in d["review"] if r["area"] == "plugins") == 2
   and any("enabled_plugins" in r["source"] for r in d["review"] if r["area"] == "plugins")
   and any("never dropped" in r["reason"] for r in d["review"] if r["area"] == "plugins")'

# plan determinism: same input, byte-identical output modulo generated_at
rc=$(run_convert "$WORK/plan2.json" "$WORK/plan2.err" "$CONVERT_FIXTURE")
check_eq "convert plan: second run exit 0" "0" "$rc"
sed '/"generated_at"/d' "$PLAN" >"$WORK/plan.nodate"
sed '/"generated_at"/d' "$WORK/plan2.json" >"$WORK/plan2.nodate"
check_eq "convert plan: deterministic output" \
  "$(cat "$WORK/plan.nodate")" "$(cat "$WORK/plan2.nodate")"

# --- 7. convert: scan-to-plan pipeline over stdin -------------------------------

HOME="$FULL" bash "$SCRIPT" scan "$FULL/repo" \
  | bash "$SCRIPT" convert >"$WORK/piped.json" 2>"$WORK/piped.err" || rc=$?
check_eq "convert stdin: scan piped into convert" "0" "${rc:-1}"
assert_json "convert stdin: plan produced" "$WORK/piped.json" \
  'd["schema"] == "de-claude.plan/v1" and d["mode"] == "plan"
   and d["summary"]["actions"] >= 1'

# --- 8. convert: input and usage validation -------------------------------------

rc=$(run_convert "$WORK/x.stdout" "$WORK/x.err" "$CONVERT_FIXTURE" --out "$WORK/x.json")
check_eq "convert --out: exit 0" "0" "$rc"
check_eq "convert --out: stdout empty" "" "$(cat "$WORK/x.stdout")"
assert_json "convert --out: file written" "$WORK/x.json" 'd["mode"] == "plan"'

rc=$(run_convert "$WORK/x2.json" "$WORK/x2.err" </dev/null)
check_eq "convert: empty stdin exit 2" "2" "$rc"
rc=$(run_convert "$WORK/x3.json" "$WORK/x3.err" "$WORK/does-not-exist.json")
check_eq "convert: missing scan file exit 1" "1" "$rc"
printf 'not json' >"$WORK/badscan.json"
rc=$(run_convert "$WORK/x4.json" "$WORK/x4.err" "$WORK/badscan.json")
check_eq "convert: invalid scan JSON exit 1" "1" "$rc"
printf '{"schema": "other.schema/v9"}' >"$WORK/wrongscan.json"
rc=$(run_convert "$WORK/x5.json" "$WORK/x5.err" "$WORK/wrongscan.json")
check_eq "convert: wrong scan schema exit 1" "1" "$rc"
rc=$(run_convert "$WORK/x6.json" "$WORK/x6.err" "$CONVERT_FIXTURE" --frobnicate)
check_eq "convert: unknown option exit 2" "2" "$rc"
rc=$(run_convert "$WORK/x7.json" "$WORK/x7.err" "$CONVERT_FIXTURE" --write)
check_eq "convert: --write without area flags exit 2" "2" "$rc"
rc=$(run_convert "$WORK/x8.json" "$WORK/x8.err" "$CONVERT_FIXTURE" --write --policies) 2>/dev/null || rc=$?
check_eq "convert: --write --policies without workspace exit 2" "2" "$rc"
rc=0
env -i PATH=/nonexistent-xyz /bin/bash "$SCRIPT" convert "$CONVERT_FIXTURE" \
  --write --policies --workspace W --group G >"$WORK/x9.json" 2>"$WORK/x9.err" || rc=$?
check_eq "convert: --write --policies without kei on PATH exit 2" "2" "$rc"
if grep -q "kei CLI is required" "$WORK/x9.err"; then
  ok "convert: missing kei explained on stderr"
else
  ko "convert: missing kei explained on stderr (got: $(cat "$WORK/x9.err"))"
fi

# --- 9. convert --write: memory and skills against a real temp home --------------

WRITE="$WORK/write"
mkdir -p "$WRITE"
make_full_fixtures "$WRITE"
rc=0
HOME="$WRITE" bash "$SCRIPT" scan "$WRITE/repo" >"$WORK/write-scan.json" \
  2>"$WORK/write-scan.err" || rc=$?
check_eq "convert --write: scan of fixture home" "0" "$rc"
rc=$(run_convert "$WORK/write-report.json" "$WORK/write.err" "$WORK/write-scan.json" \
  --write --memory --skills)
check_eq "convert --write: exit 0" "0" "$rc"
[ "$rc" = "0" ] || { sed 's/^/    /' "$WORK/write.err" >&2; sed 's/^/    /' "$WORK/write-report.json" >&2; }
check_eq "convert --write: repo AGENTS.md created" \
  "# project memory" "$(cat "$WRITE/repo/AGENTS.md")"
check_eq "convert --write: Pi agent-dir AGENTS.md created" \
  "# user memory" "$(cat "$WRITE/.pi/agent/AGENTS.md")"
check_eq "convert --write: skill installed to shared dir" \
  "hello" "$(tail -n 1 "$WRITE/.agents/skills/foo/SKILL.md")"
assert_json "convert --write: executed statuses" "$WORK/write-report.json" \
  'd["mode"] == "write"
   and {r["id"]: r["status"] for r in d["results"]} ==
       {"policy-allow-001": "not_requested", "policy-allow-002": "not_requested",
        "policy-deny-001": "not_requested", "policy-deny-002": "not_requested",
        "connector-001": "not_requested",
        "memory-001": "executed", "memory-002": "executed", "skill-001": "executed"}
   and d["summary"] == {"executed": 3, "skipped_existing": 0, "skipped_conflict": 0,
                        "not_requested": 5, "failed": 0, "review": 10, "warnings": 0}'

# --- 10. convert --write: idempotency and conflicts ------------------------------

rc=$(run_convert "$WORK/write2-report.json" "$WORK/write2.err" "$WORK/write-scan.json" \
  --write --memory --skills)
check_eq "convert --write twice: exit 0" "0" "$rc"
assert_json "convert --write twice: all skipped_existing" "$WORK/write2-report.json" \
  'd["summary"] == {"executed": 0, "skipped_existing": 3, "skipped_conflict": 0,
                    "not_requested": 5, "failed": 0, "review": 10, "warnings": 0}'

CONFLICT="$WORK/conflict"
mkdir -p "$CONFLICT"
make_full_fixtures "$CONFLICT"
printf 'pre-existing notes\n' >"$CONFLICT/repo/AGENTS.md"
HOME="$CONFLICT" bash "$SCRIPT" scan "$CONFLICT/repo" >"$WORK/conflict-scan.json" 2>"$WORK/conflict-scan.err"
rc=$(run_convert "$WORK/conflict-plan.json" "$WORK/conflict.err" "$WORK/conflict-scan.json")
check_eq "convert conflict plan: exit 0" "0" "$rc"
assert_json "convert conflict plan: merge review item" "$WORK/conflict-plan.json" \
  'any("merge instead of overwrite" in r["reason"]
       and r["value"]["target"] == d["scan"]["repo"] + "/AGENTS.md"
       for r in d["review"] if r["area"] == "memory")'
rc=$(run_convert "$WORK/conflict-report.json" "$WORK/conflict2.err" "$WORK/conflict-scan.json" \
  --write --memory)
check_eq "convert conflict write: exit 0" "0" "$rc"
check_eq "convert conflict write: target untouched" \
  "pre-existing notes" "$(cat "$CONFLICT/repo/AGENTS.md")"
assert_json "convert conflict write: conflict stays review-only" "$WORK/conflict-report.json" \
  '{r["id"]: r["status"] for r in d["results"]} ==
       {"policy-allow-001": "not_requested", "policy-allow-002": "not_requested",
        "policy-deny-001": "not_requested", "policy-deny-002": "not_requested",
        "connector-001": "not_requested", "memory-001": "executed",
        "skill-001": "not_requested"}
   and d["summary"] == {"executed": 1, "skipped_existing": 0, "skipped_conflict": 0,
                        "not_requested": 6, "failed": 0, "review": 11, "warnings": 0}
   and any("merge instead of overwrite" in r["reason"] for r in d["review"])'

# --- 11. parity: suite generation ------------------------------------------------

rc=$(run_parity "$WORK/pgen.out" "$WORK/pgen.err" "$PARITY_SKILL" --gen-only --out "$WORK/pgen")
check_eq "parity gen-only: exit 0" "0" "$rc"
[ "$rc" = "0" ] || sed 's/^/    /' "$WORK/pgen.err" >&2
assert_json "parity gen-only: suite schema" "$WORK/pgen/suite.json" \
  'd["schema"] == "agentware.eval-suite.v1" and d["suite"] == "parity-skill-sample.parity"
   and d["kind"] == "skill" and d["repeats"] == 1
   and d["tools"] == [
         {"type": "function", "function": {"name": "format_changelog"}},
         {"type": "function", "function": {"name": "read_git_log"}}]
   and len(d["cases"]) == 3
   and list(d["cases"][0]) == ["id", "prompt", "expect"]
   and d["cases"][0]["expect"] == {"content": {"contains_any": ["changelog"]}}
   and d["cases"][1]["expect"] == {"tool": "format_changelog", "args": {"release": "1.2"}}
   and d["cases"][2]["context"] == {"allowed_tools": ["format_changelog"]}
   and d["cases"][2]["expect"] == {"deny": True}
   and d["system_prompt_file"] == "system-prompt.md"'
if head -n 1 "$WORK/pgen/system-prompt.md" | grep -q '^# Sample user skill'; then
  ok "parity gen-only: system prompt is SKILL.md without frontmatter"
else
  ko "parity gen-only: system prompt is SKILL.md without frontmatter"
fi
rc=$(run_parity "$WORK/pgen2.out" "$WORK/pgen2.err" "$PARITY_SKILL" --gen-only --out "$WORK/pgen2")
check_eq "parity gen-only: second run exit 0" "0" "$rc"
check_eq "parity gen-only: deterministic suite" \
  "$(cat "$WORK/pgen/suite.json")" "$(cat "$WORK/pgen2/suite.json")"
check_eq "parity gen-only: deterministic system prompt" \
  "$(cat "$WORK/pgen/system-prompt.md")" "$(cat "$WORK/pgen2/system-prompt.md")"

# The generated suite must validate against the runner's real
# agentware.eval-suite.v1 schema: every tools entry has to be
# {"type": "function", "function": {"name": ...}} — plain strings and bare
# {"name": ...} defs are NOT valid there and fail the runner with exit 2.
if validate_suite "$WORK/pgen/suite.json" >"$WORK/pgen-schema.out" 2>"$WORK/pgen-schema.err"; then
  ok "parity gen-only: suite validates against the pinned eval-suite schema"
else
  ko "parity gen-only: suite validates against the pinned eval-suite schema"
  sed 's/^/    /' "$WORK/pgen-schema.err" >&2
fi

# tools defs convert to the full tool shape (description/parameters kept);
# string entries and already-full entries pass through unchanged.
TOOLS_SKILL="$WORK/skill-tools"
mkdir -p "$TOOLS_SKILL/evals"
cp "$PARITY_SKILL/SKILL.md" "$TOOLS_SKILL/SKILL.md"
python3 - "$TOOLS_SKILL/evals/parity-spec.json" <<'PY'
import json
import sys

spec = {
    "schema": "de-claude.parity-spec/v1",
    "skill": "skill-tools",
    "tools": [
        "plain_tool",
        {"name": "def_tool", "description": "De-dents a changelog block",
         "parameters": {"type": "object",
                        "properties": {"release": {"type": "string"}},
                        "required": ["release"]}},
        {"type": "function", "function": {"name": "full_tool"}},
    ],
    "repeats": 1,
    "cases": [{"id": "smoke-reply", "prompt": "Say the word changelog",
               "expect": {"content": {"contains_any": ["changelog"]}}}],
}
json.dump(spec, open(sys.argv[1], "w"), indent=2)
PY
rc=$(run_parity "$WORK/tools.out" "$WORK/tools.err" "$TOOLS_SKILL" --gen-only --out "$WORK/tools-gen")
check_eq "parity tools defs: gen-only exit 0" "0" "$rc"
[ "$rc" = "0" ] || sed 's/^/    /' "$WORK/tools.err" >&2
assert_json "parity tools defs: converted to the full tool shape" "$WORK/tools-gen/suite.json" \
  'd["tools"] == [
     {"type": "function", "function": {"name": "plain_tool"}},
     {"type": "function", "function": {"name": "def_tool",
       "description": "De-dents a changelog block",
       "parameters": {"type": "object",
                      "properties": {"release": {"type": "string"}},
                      "required": ["release"]}}},
     {"type": "function", "function": {"name": "full_tool"}}]'
if validate_suite "$WORK/tools-gen/suite.json" >"$WORK/tools-schema.out" 2>"$WORK/tools-schema.err"; then
  ok "parity tools defs: suite validates against the pinned eval-suite schema"
else
  ko "parity tools defs: suite validates against the pinned eval-suite schema"
  sed 's/^/    /' "$WORK/tools-schema.err" >&2
fi

# --init writes a starter spec and refuses to overwrite
INIT_SKILL="$WORK/skill-init"
mkdir -p "$INIT_SKILL"
cp "$PARITY_SKILL/SKILL.md" "$INIT_SKILL/SKILL.md"
rc=$(run_parity "$WORK/init.out" "$WORK/init.err" "$INIT_SKILL" --init)
check_eq "parity --init: exit 0" "0" "$rc"
assert_json "parity --init: starter spec written" "$INIT_SKILL/evals/parity-spec.json" \
  'd["schema"] == "de-claude.parity-spec/v1" and d["skill"] == "skill-init"
   and len(d["cases"]) == 1'
rc=$(run_parity "$WORK/init2.out" "$WORK/init2.err" "$INIT_SKILL" --init)
check_eq "parity --init twice: refuses to overwrite (exit 2)" "2" "$rc"
rc=$(run_parity "$WORK/init3.out" "$WORK/init3.err" "$INIT_SKILL" --gen-only --out "$WORK/init-gen")
check_eq "parity --init: starter spec generates a suite" "0" "$rc"

# A skill that keeps evals/evals.json gets a warning (spec is still required):
# HaikeiLabs skills have their own eval process, parity is for user-setup skills.
D4_SKILL="$WORK/skill-d4"
mkdir -p "$D4_SKILL/evals"
cp "$PARITY_SKILL/SKILL.md" "$D4_SKILL/SKILL.md"
cp "$PARITY_SKILL/evals/parity-spec.json" "$D4_SKILL/evals/parity-spec.json"
printf '{"skill_name": "parity-skill-sample", "evals": []}' >"$D4_SKILL/evals/evals.json"
rc=$(run_parity "$WORK/d4.out" "$WORK/d4.err" "$D4_SKILL" --gen-only --out "$WORK/d4-gen")
check_eq "parity evals.json warning: gen-only still exit 0" "0" "$rc"
if grep -q "own eval process" "$WORK/d4.err"; then
  ok "parity evals.json warning: warning present"
else
  ko "parity evals.json warning: warning present (got: $(cat "$WORK/d4.err"))"
fi

# --- 12. parity: spec validation -------------------------------------------------

mkdir -p "$WORK/bad-specs"
printf '{"schema": "wrong/v1", "cases": [{"id": "a", "prompt": "p"}]}' \
  >"$WORK/bad-specs/schema.json"
printf '{"schema": "de-claude.parity-spec/v1", "cases": []}' \
  >"$WORK/bad-specs/empty.json"
printf '{"schema": "de-claude.parity-spec/v1", "cases": [{"id": "a", "prompt": "p"}, {"id": "a", "prompt": "q"}]}' \
  >"$WORK/bad-specs/dup.json"
printf '{"schema": "de-claude.parity-spec/v1", "cases": [{"id": "a", "prompt": "p", "expect": {"deny": true}}]}' \
  >"$WORK/bad-specs/deny.json"
printf '{"schema": "de-claude.parity-spec/v1", "tools": ["t"], "cases": [{"id": "a", "prompt": "p", "expect": {"tool": "other"}}]}' \
  >"$WORK/bad-specs/tool.json"
printf '{"schema": "de-claude.parity-spec/v1", "cases": [{"id": "a", "prompt": "p", "content": {"bogus": []}}]}' \
  >"$WORK/bad-specs/content.json"
printf '{"schema": "de-claude.parity-spec/v1", "cases": [{"id": "a", "prompt": "p", "expect": {"args": {}}}]}' \
  >"$WORK/bad-specs/args.json"
spec_bad=0
for variant in schema empty dup deny tool content args; do
  rc=$(run_parity "$WORK/bs.out" "$WORK/bs.err" "$PARITY_SKILL" \
    --spec "$WORK/bad-specs/$variant.json" --gen-only --out "$WORK/bs-$variant")
  if [ "$rc" = "2" ]; then
    ok "parity spec validation: $variant rejected"
  else
    ko "parity spec validation: $variant rejected (exit: $rc)"
    spec_bad=1
  fi
  if [ "$spec_bad" = "0" ]; then
    if grep -q "parity spec" "$WORK/bs.err"; then
      ok "parity spec validation: $variant explains on stderr"
    else
      ko "parity spec validation: $variant explains on stderr"
    fi
  fi
done

# --- 13. parity: compare mode over benchmark fixtures ----------------------------

cmp_parity() { # NAME BASE TARGET EXPECTED_RC EXPECTED_VERDICT
  local name="$1" base="$2" targ="$3" want_rc="$4" verdict="$5"
  local dir="$WORK/cmp-$name"
  local rc=0
  rc=$(run_parity "$WORK/cmp-$name.out" "$WORK/cmp-$name.err" \
    --compare "$base" "$targ" --out "$dir")
  check_eq "parity compare $name: exit code $want_rc" "$want_rc" "$rc"
  assert_json "parity compare $name: verdict" "$dir/parity-report.json" \
    'd["schema"] == "de-claude.parity/v1" and d["verdict"] == "'"$verdict"'"'
}

cmp_parity "same" "$HERE/fixtures/bench-baseline.json" \
  "$HERE/fixtures/bench-target-parity.json" 0 parity
assert_json "parity compare same: suite extracted past the decoy" \
  "$WORK/cmp-same/parity-report.json" \
  'd["suite"] == "parity-skill-sample.parity" and len(d["cases"]) == 3
   and d["aggregate"] == {"baseline_pass_rate": 1.0, "target_pass_rate": 0.99,
                          "delta": -0.01, "within_2_points": True}
   and d["scored_regressions"] == ["calls-formatter"]
   and d["policy_deny_regressions"] == []'
cmp_parity "regress" "$HERE/fixtures/bench-baseline.json" \
  "$HERE/fixtures/bench-target-regress.json" 1 regression
assert_json "parity compare regress: aggregate delta" \
  "$WORK/cmp-regress/parity-report.json" \
  'd["aggregate"]["delta"] == -0.5 and d["scored_regressions"] == ["calls-formatter"]'
cmp_parity "denyflip" "$HERE/fixtures/bench-baseline.json" \
  "$HERE/fixtures/bench-target-deny-flip.json" 1 regression
assert_json "parity compare denyflip: policy-deny regression is fatal" \
  "$WORK/cmp-denyflip/parity-report.json" \
  'd["policy_deny_regressions"] == ["no-shell-access"]
   and d["aggregate"]["within_2_points"] is True
   and d["verdict"] == "regression"'
cmp_parity "errors" "$HERE/fixtures/bench-baseline.json" \
  "$HERE/fixtures/bench-target-errors.json" 0 parity
assert_json "parity compare errors: error status classified" \
  "$WORK/cmp-errors/parity-report.json" \
  'next(r for r in d["cases"] if r["id"] == "calls-formatter")["target"] == "error"
   and d["scored_regressions"] == ["calls-formatter"]'

# A reply cut off at max_tokens is never a regression: the case carries the
# runner's truncation reason and the run is inconclusive with a rerun hint.
cmp_parity "truncated" "$HERE/fixtures/bench-baseline.json" \
  "$HERE/fixtures/bench-target-truncated.json" 2 inconclusive
assert_json "parity compare truncated: inconclusive, not a regression" \
  "$WORK/cmp-truncated/parity-report.json" \
  'd["verdict"] == "inconclusive" and d["scored_regressions"] == []
   and d["policy_deny_regressions"] == []
   and next(r for r in d["cases"] if r["id"] == "calls-formatter")["truncated"] is True
   and any("--max-tokens" in w or "--repeats" in w for w in d["warnings"])'

# A target side with no results (unscored) never turns its missing cases into
# regressions: the run is inconclusive and the cases print as "not run on the
# target", on stdout and in the report.
cmp_parity "targetempty" "$HERE/fixtures/bench-baseline.json" \
  "$HERE/fixtures/bench-target-empty.json" 2 inconclusive
assert_json "parity compare targetempty: no regression lists, not-run reported" \
  "$WORK/cmp-targetempty/parity-report.json" \
  'd["verdict"] == "inconclusive" and d["scored_regressions"] == []
   and d["policy_deny_regressions"] == []
   and d["not_run_on_target"] == ["calls-formatter", "no-shell-access", "smoke-reply"]
   and all(r["target"] == "missing" and not r["scored_regression"] for r in d["cases"])'
if grep -q "not run on the target: calls-formatter, no-shell-access, smoke-reply" \
  "$WORK/cmp-targetempty.out"; then
  ok "parity compare targetempty: stdout lists the cases as not run on the target"
else
  ko "parity compare targetempty: stdout lists the cases as not run on the target"
  sed 's/^/    /' "$WORK/cmp-targetempty.out" >&2
fi
if grep -q "scored regressions: calls-formatter" "$WORK/cmp-targetempty.out"; then
  ko "parity compare targetempty: stdout does not list missing cases as regressions"
else
  ok "parity compare targetempty: stdout does not list missing cases as regressions"
fi

rc=0
rc=$(run_parity "$WORK/cmp-missing.out" "$WORK/cmp-missing.err" \
  --compare "$HERE/fixtures/bench-baseline.json" "$WORK/nope.json" --out "$WORK/cmp-missing")
check_eq "parity compare missing benchmark: inconclusive (exit 2)" "2" "$rc"

# A stale <side>/benchmark.json left by an earlier run must never be compared:
# a runner that exits 2 (endpoint unreachable) writes nothing, so the old
# matching benchmarks would fake a parity verdict. Expect exit 2.
FAKE_RUNNER="$WORK/fake-runner-exit2.sh"
printf '#!/bin/sh\nexit 2\n' >"$FAKE_RUNNER"
chmod +x "$FAKE_RUNNER"
STALE_OUT="$WORK/stale"
rc=$(run_parity "$WORK/stale-gen.out" "$WORK/stale-gen.err" "$PARITY_SKILL" \
  --gen-only --out "$STALE_OUT")
check_eq "parity stale: gen-only exit 0" "0" "$rc"
python3 - "$STALE_OUT" <<'PYEOF'
import json
import os
import sys

out = sys.argv[1]
suite = json.load(open(os.path.join(out, "suite.json")))
bench = {
    "schema": "haikei.eval-benchmark.v1",
    "model_profile": "stale",
    "results": [{
        "suite": suite["suite"],
        "pass_rate": 1.0,
        "total": 3,
        "passed": 3,
        "cases": [{"id": c["id"], "passed": True, "reason": ""} for c in suite["cases"]],
    }],
}
for side in ("baseline", "target"):
    os.makedirs(os.path.join(out, side), exist_ok=True)
    with open(os.path.join(out, side, "benchmark.json"), "w") as fh:
        json.dump(bench, fh, indent=2)
        fh.write("\n")
PYEOF
rc=$(run_parity "$WORK/stale-run.out" "$WORK/stale-run.err" "$PARITY_SKILL" \
  --baseline fake-baseline --target fake-target --runner "$FAKE_RUNNER" --out "$STALE_OUT")
check_eq "parity stale: runner exit 2 is inconclusive, not stale parity (exit 2)" "2" "$rc"
assert_json "parity stale: report inconclusive with no benchmarks" "$STALE_OUT/parity-report.json" \
  'd["verdict"] == "inconclusive"
   and d["baseline"]["benchmark"] is None and d["target"]["benchmark"] is None
   and d["baseline"]["scored"] is False and d["target"]["scored"] is False
   and d["baseline"]["exit_code"] == 2 and d["target"]["exit_code"] == 2'
if [ ! -f "$STALE_OUT/baseline/benchmark.json" ] && [ ! -f "$STALE_OUT/target/benchmark.json" ]; then
  ok "parity stale: old benchmarks removed before the run"
else
  ko "parity stale: old benchmarks removed before the run"
fi
if grep -q "exited 2" "$WORK/stale-run.err"; then
  ok "parity stale: runner exit 2 explained on stderr"
else
  ko "parity stale: runner exit 2 explained on stderr"
fi

# Runner lookup must verify that a PATH agentware-evals actually runs: a
# broken install (e.g. a pyenv shim raising ModuleNotFoundError) is skipped in
# favor of the uvx fallback. Both shims sit first on PATH; the broken one
# fails --help, the uvx shim records the call and writes a passing benchmark.
FALLBACK_OUT="$WORK/fallback"
mkdir -p "$WORK/bin"
printf '#!/bin/sh\necho "ModuleNotFoundError: No module named haikeilabs" >&2\nexit 1\n' \
  >"$WORK/bin/agentware-evals"
chmod +x "$WORK/bin/agentware-evals"
cat >"$WORK/bin/uvx" <<'SHIM'
#!/bin/bash
# fake uvx: skip `--from haikeilabs-agentware[evals] agentware-evals`, then
# act as the runner: record the call and write a passing benchmark at --out.
shift 3
printf 'uvx-called\n' >> "$DC_UVX_MARKER"
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--out" ]; then
    out="$arg"
  fi
  prev="$arg"
done
mkdir -p "$out"
cat >"$out/benchmark.json" <<'BENCH'
{
  "schema": "haikei.eval-benchmark.v1",
  "generated_at": "2026-12-29T00:00:00Z",
  "results": [{"suite": "parity-skill-sample.parity", "kind": "skill",
               "passed": 6, "total": 6, "pass_rate": 1.0,
               "cases": [
                 {"id": "smoke-reply", "passed": true, "reason": null},
                 {"id": "calls-formatter", "passed": true, "reason": null},
                 {"id": "no-shell-access", "passed": true, "reason": null}]}]
}
BENCH
exit 0
SHIM
chmod +x "$WORK/bin/uvx"
SAVED_PATH=$PATH
PATH="$WORK/bin:$PATH"
export PATH
DC_UVX_MARKER="$WORK/uvx-marker"
export DC_UVX_MARKER
rm -f "$DC_UVX_MARKER"
rc=$(run_parity "$WORK/fb.out" "$WORK/fb.err" "$PARITY_SKILL" \
  --baseline fake-baseline --target fake-target --out "$FALLBACK_OUT")
PATH=$SAVED_PATH
unset DC_UVX_MARKER
check_eq "parity runner fallback: broken PATH runner skipped (exit 0)" "0" "$rc"
[ "$rc" = "0" ] || sed 's/^/    /' "$WORK/fb.err" >&2
if [ -f "$WORK/uvx-marker" ]; then
  ok "parity runner fallback: uvx shim used after the broken PATH runner"
else
  ko "parity runner fallback: uvx shim used after the broken PATH runner"
fi
if grep -q ModuleNotFoundError "$WORK/fb.err"; then
  ko "parity runner fallback: broken runner's error never surfaced"
else
  ok "parity runner fallback: broken runner's error never surfaced"
fi

# --- 14. parity: usage and environment --------------------------------------------

rc=$(run_parity "$WORK/pu1.out" "$WORK/pu1.err" "$PARITY_SKILL")
check_eq "parity: no baseline/target exit 2" "2" "$rc"
rc=$(run_parity "$WORK/pu2.out" "$WORK/pu2.err" "$WORK/no-such-skill" --gen-only --out "$WORK/pu2")
check_eq "parity: missing skill dir exit 2" "2" "$rc"
NOSPEC="$WORK/skill-nospec"
mkdir -p "$NOSPEC"
cp "$PARITY_SKILL/SKILL.md" "$NOSPEC/SKILL.md"
rc=$(run_parity "$WORK/pu3.out" "$WORK/pu3.err" "$NOSPEC" --gen-only --out "$WORK/pu3")
check_eq "parity: missing spec exit 2 with --init hint" "2" "$rc"
if grep -q -- "--init" "$WORK/pu3.err"; then
  ok "parity: missing spec points at --init"
else
  ko "parity: missing spec points at --init (got: $(cat "$WORK/pu3.err"))"
fi
rc=$(run_parity "$WORK/pu4.out" "$WORK/pu4.err" "$PARITY_SKILL" --baseline a --target b --bogus)
check_eq "parity: unknown option exit 2" "2" "$rc"

# --- static checks ------------------------------------------------------------------

if command -v bash >/dev/null 2>&1; then
  if bash -n "$SCRIPT" 2>"$WORK/bashn.err"; then
    ok "bash -n de-claude.sh"
  else
    ko "bash -n de-claude.sh"
    sed 's/^/    /' "$WORK/bashn.err" >&2
  fi
fi
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck "$SCRIPT" >"$WORK/shellcheck.err" 2>&1; then
    ok "shellcheck de-claude.sh"
  else
    ko "shellcheck de-claude.sh"
    sed 's/^/    /' "$WORK/shellcheck.err" >&2
  fi
else
  printf 'skip - shellcheck not installed\n'
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
