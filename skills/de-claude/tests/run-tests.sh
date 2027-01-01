#!/usr/bin/env bash
#
# run-tests.sh — tests for skills/de-claude/scripts/de-claude.sh (scan).
#
# Usage:   bash skills/de-claude/tests/run-tests.sh
# Needs:   bash, python3, mktemp. ShellCheck and bash -n are run when available.
#
# Fixtures are generated under a temp HOME, so the tests never touch the
# real ~/.claude directory.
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

dump_err() { # ERR_FILE LABEL — show a scan's stderr when it exited unexpectedly
  printf '%s\n' "--- stderr of $2 ---" >&2
  sed 's/^/    /' "$1" >&2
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
