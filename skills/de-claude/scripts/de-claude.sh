#!/usr/bin/env bash
#
# de-claude.sh — migrate an existing Claude setup to a Kei-governed harness.
#
# Layer 1: `scan` — read-only inventory of the Claude config (Claude Code /
#          Claude Desktop) as one JSON document (de-claude.scan/v1).
# Layer 2: `convert` — turn a scan into a migration plan (de-claude.plan/v1)
#          with the exact kei commands to run; `--write` executes the plan,
#          gated per area (--policies/--connectors/--memory/--skills).
#          `parity` — eval-parity harness for user-authored skills moved from
#          Claude: builds an agentware.eval-suite.v1 suite from the skill's
#          parity spec, runs it against baseline and target model profiles
#          with agentware-evals, and compares per case (fail-closed on
#          policy-deny regressions; the aggregate must stay within 2 points).
#
# The `scan` subcommand is READ-ONLY: it reads Claude config files and prints
# one JSON inventory on stdout. It creates, moves and deletes nothing. The
# `convert` subcommand is plan-only by default; --write is explicit and gated.
#
# Exit codes for scan:      0 inventory, 1 nothing found, 2 usage/environment.
# Exit codes for convert:   0 plan/report written, 1 bad scan document (or a
#                           --write run with failed actions), 2 usage/environment.
# Exit codes for parity:    0 parity, 1 regression, 2 inconclusive or
#                           usage/environment error, 3 unexpected failure.
#
# JSON parsing uses python3 (preinstalled on macOS and most Linux distros).
# MCP server `env` and `headers` values are redacted to null in scan output:
# it is meant to be shared, and those values often hold secrets.
set -euo pipefail

PROG="de-claude.sh"
SCHEMA="de-claude.scan/v1"

usage() {
  cat <<'USAGE'
Usage: de-claude.sh scan [REPO_PATH]
       de-claude.sh convert [SCAN_FILE|-] [options]
       de-claude.sh parity SKILL_DIR [options]

Inventory an existing Claude setup and plan the migration to a Kei-governed
harness (Codex, OpenCode, Pi, Cursor). Scan is read-only and redacts MCP
env/header values. Convert is plan-only by default; --write is explicit.

  scan        inventory as one JSON document (de-claude.scan/v1) on stdout
  convert     turn a scan into a migration plan (de-claude.plan/v1);
              --write executes the plan for the requested areas
  parity      eval-parity harness for a moved user skill (baseline vs target)
  help        this usage

Run `de-claude.sh <subcommand> --help` for subcommand-specific options and
exit codes.
USAGE
}

convert_usage() {
  cat <<'USAGE'
Usage: de-claude.sh convert [SCAN_FILE|-] [options]

Turn a de-claude.scan/v1 document into a migration plan (de-claude.plan/v1).
Plan mode is read-only: it emits one JSON plan with, per action, the source,
the target, the value and the exact kei command. Every decision the plan
cannot make safely is a review item — report, never drop.

  SCAN_FILE     scan JSON file; '-' or piped stdin reads the scan from stdin
  --scan-file FILE
  --plan-file FILE
                same, in flag form
  --workspace NAME
                kei workspace for policy and connector commands (plan shows
                the placeholder WS until you pass one)
  --group NAME  kei group for policy rows (placeholder GROUP until you pass one)
  --out FILE    write the plan/report JSON to FILE instead of stdout
  --write       execute the plan; requires at least one area flag below
  --policies    --write may run kei policy create for the plan's policy rows
  --connectors  --write may run kei connectors create for the plan's connectors
  --memory      --write may copy CLAUDE.md content to AGENTS.md targets
  --skills      --write may copy skills into the shared ~/.agents/skills dir

Write semantics: every action is idempotent (existing identical targets are
skipped, differing targets are skipped and reported); kei create commands
that report "already exists" are treated as skipped, not failures. kei
policy/connector actions run `kei policy create`/`kei connectors create`
with --yes, so nothing prompts.

Exit codes:
  0  plan or report written (stdout: JSON only; warnings go to stderr)
  1  the scan document is missing, invalid or has the wrong schema; or a
     --write run finished with failed actions (see the report's results)
  2  usage or environment error
USAGE
}

parity_usage() {
  cat <<'USAGE'
Usage: de-claude.sh parity SKILL_DIR [options]

Eval parity for a user-authored skill moved from Claude to a Kei-governed
harness. Builds an agentware.eval-suite.v1 suite from the skill's parity spec
(SKILL_DIR/evals/parity-spec.json, or --spec FILE; --init writes a starter),
then runs it with agentware-evals against a baseline and a target model
profile and compares per case. HaikeiLabs skills keep their own eval process
instead; parity targets user-setup skills that move between
harnesses.

  --baseline PROFILE   model profile the skill worked on (e.g. glm-5.3-flash)
  --target PROFILE     model profile the skill must work on after the move
  --profiles FILE      model-profiles.yaml passed through to the runner
  --repeats N          passed through to the runner (default: the spec's)
  --threshold F        passed through to the runner
  --max-tokens N       passed through to the runner
  --out DIR            output directory (default: ./parity-out)
  --spec FILE          parity spec location (default: SKILL_DIR/evals/parity-spec.json)
  --init               write a starter parity spec and exit (never overwrites)
  --gen-only           build suite.json + system-prompt.md and exit
  --compare A B        skip the runner: compare two benchmark.json files
  --suite-name NAME    suite name to extract in --compare mode (default: first)
  --runner CMD         runner command (default: a working agentware-evals on
                       PATH — a broken install falls back to `uvx --from
                       haikeilabs-agentware[evals] agentware-evals`)

Verdict: regression when any policy-deny case regresses (fail-closed) or the
aggregate pass rate drifts more than 2 points from baseline; parity otherwise.
The runner's exit 2 (endpoint unreachable/misconfigured) is never a regression:
it makes the run inconclusive, and so do a reply cut off at max_tokens
(rerun with a higher --max-tokens or more --repeats) and a target side
with no results (its cases are reported as not run on the target).
Per-case scored regressions are reported but the aggregate is the bar.

Exit codes:
  0  parity
  1  regression (report JSON in <out>/parity-report.json)
  2  inconclusive (a side exited 2 or has no benchmark) or usage error
  3  unexpected failure (bug)
USAGE
}

die() {
  printf 'de-claude: %s\n' "$1" >&2
  exit "${2:-2}"
}

# --- scan --------------------------------------------------------------------

cmd_scan() {
  local REPO=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h | --help)
        usage
        exit 0
        ;;
      --repo)
        [ "$#" -ge 2 ] || die "--repo requires a path"
        REPO="$2"
        shift 2
        ;;
      --repo=*)
        REPO="${1#--repo=}"
        shift
        ;;
      --*)
        die "unknown option: $1"
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        [ -z "$REPO" ] || die "unexpected extra argument: $1 (only one REPO_PATH is accepted)"
        REPO="$1"
        shift
        ;;
    esac
  done

  [ -n "${HOME:-}" ] || die "HOME is not set; cannot locate the Claude config directories"
  [ -z "$REPO" ] || [ -d "$REPO" ] || die "repo path is not a directory: $REPO"

  command -v python3 >/dev/null 2>&1 ||
    die "python3 is required but was not found on PATH - install Python 3 and retry"

  if [ -n "$REPO" ]; then
    REPO=$(cd "$REPO" && pwd)
  fi

  # --- scan (python does the JSON parsing; bash owns exit codes) --------------

  local rc=0
  DE_CLAUDE_HOME="$HOME" DE_CLAUDE_REPO="$REPO" DE_CLAUDE_SCHEMA="$SCHEMA" python3 - <<'PY' || rc=$?
import json
import os
import sys
import traceback
from datetime import datetime, timezone


def main():
    home = os.environ["DE_CLAUDE_HOME"]
    repo = os.environ.get("DE_CLAUDE_REPO") or None
    schema = os.environ["DE_CLAUDE_SCHEMA"]
    warnings = []

    def note(msg):
        warnings.append(msg)
        sys.stderr.write("de-claude: warning: %s\n" % msg)

    def load_json(path):
        """Return (data, err). data is None when the file is missing or unparsable."""
        try:
            with open(path, "r", encoding="utf-8") as handle:
                return json.load(handle), None
        except FileNotFoundError:
            return None, None
        except json.JSONDecodeError as exc:
            return None, "malformed JSON in %s: %s" % (path, exc)
        except OSError as exc:
            return None, "cannot read %s: %s" % (path, exc)

    def as_dict(value):
        return value if isinstance(value, dict) else {}

    def as_list(value):
        return list(value) if isinstance(value, list) else []

    def redact(value):
        """Copy a config mapping, blanking secret-bearing values (env, headers)."""
        if not isinstance(value, dict):
            return value
        out = {}
        for key, item in value.items():
            if key in ("env", "headers") and isinstance(item, dict):
                out[key] = {k: None for k in item}
            elif isinstance(item, dict):
                out[key] = redact(item)
            else:
                out[key] = item
        return out

    def detect_transport(cfg):
        if not isinstance(cfg, dict):
            return "unknown"
        if "command" in cfg:
            return "stdio"
        kind = str(cfg.get("type", "")).lower()
        if kind in ("http", "sse"):
            return kind
        if "url" in cfg:
            return "http"  # url without an explicit type: the remote default form
        return "unknown"

    def file_entry(path):
        if os.path.isfile(path):
            return {"path": path, "exists": True, "bytes": os.path.getsize(path)}
        return None

    claude_dir = os.path.join(home, ".claude")
    claude_json_path = os.path.join(home, ".claude.json")

    # --- settings.json ------------------------------------------------------

    settings_path = os.path.join(claude_dir, "settings.json")
    settings_data, err = load_json(settings_path)
    if err:
        note(err)
        settings = None
    elif settings_data is None:
        settings = None
    elif not isinstance(settings_data, dict):
        note("%s: expected a JSON object; ignoring it" % settings_path)
        settings = None
    else:
        perms = as_dict(settings_data.get("permissions"))
        enabled = settings_data.get("enabledPlugins")
        if isinstance(enabled, dict):
            enabled = sorted(enabled)
        elif not isinstance(enabled, list):
            enabled = []
        settings = {
            "path": settings_path,
            "exists": True,
            "permissions": {
                "allow": as_list(perms.get("allow")),
                "deny": as_list(perms.get("deny")),
            },
            "enabled_plugins": as_list(enabled),
            "other_keys": sorted(
                k for k in settings_data if k not in ("permissions", "enabledPlugins")
            ),
        }

    # --- ~/.claude.json -----------------------------------------------------

    claude_json_data, err = load_json(claude_json_path)
    claude_json_file_exists = os.path.isfile(claude_json_path)
    if err:
        note(err)
        claude_json = None
    elif claude_json_data is None:
        claude_json = None
    elif not isinstance(claude_json_data, dict):
        note("%s: expected a JSON object; ignoring it" % claude_json_path)
        claude_json = None
    else:
        projects_raw = as_dict(claude_json_data.get("projects"))
        projects = []
        for project_path in sorted(projects_raw):
            entry = as_dict(projects_raw[project_path])
            projects.append(
                {
                    "path": project_path,
                    "mcp_servers": redact(as_dict(entry.get("mcpServers"))),
                    "enabled_mcpjson_servers": as_list(entry.get("enabledMcpjsonServers")),
                    "disabled_mcpjson_servers": as_list(entry.get("disabledMcpjsonServers")),
                    "allowed_tools": as_list(entry.get("allowedTools")),
                }
            )
        claude_json = {
            "path": claude_json_path,
            "exists": True,
            "mcp_servers": redact(as_dict(claude_json_data.get("mcpServers"))),
            "projects": projects,
            "projects_total": len(projects_raw),
            "other_keys": sorted(
                k for k in claude_json_data if k not in ("mcpServers", "projects")
            ),
        }

    # --- Claude Desktop -----------------------------------------------------

    desktop_dirs = [
        os.path.join(home, "Library", "Application Support", "Claude"),
        os.path.join(home, ".config", "Claude"),
    ]
    appdir = None
    for candidate in desktop_dirs:
        if os.path.isdir(candidate):
            appdir = candidate
            break
    desktop = None
    desktop_memory_dir = None
    desktop_config_file_exists = False
    desktop_config_data = None
    if appdir is not None:
        desktop_config_path = os.path.join(appdir, "claude_desktop_config.json")
        desktop_config_file_exists = os.path.isfile(desktop_config_path)
        desktop_config_data, err = load_json(desktop_config_path)
        if err:
            note(err)
        if desktop_config_data is not None and not isinstance(desktop_config_data, dict):
            note("%s: expected a JSON object; ignoring it" % desktop_config_path)
            desktop_config_data = None
        if desktop_config_data is None:
            desktop_mcp = {}
            desktop_other_keys = []
        else:
            desktop_mcp = redact(as_dict(desktop_config_data.get("mcpServers")))
            desktop_other_keys = sorted(
                k for k in desktop_config_data if k != "mcpServers"
            )
        desktop = {
            "config_dir": appdir,
            "config_path": desktop_config_path,
            "config_exists": desktop_config_file_exists,
            "mcp_servers": desktop_mcp,
            "config_other_keys": desktop_other_keys,
        }
        desktop_memory_dir = {
            "path": os.path.join(appdir, "memory"),
            "exists": os.path.isdir(os.path.join(appdir, "memory")),
        }

    # --- skills ---------------------------------------------------------------

    skills_dir = os.path.join(claude_dir, "skills")
    if not os.path.isdir(skills_dir):
        skills = None
    else:
        skills = {"dir": skills_dir, "exists": True, "skills": [], "other_entries": []}
        for name in sorted(os.listdir(skills_dir)):
            skill_path = os.path.join(skills_dir, name)
            if os.path.isdir(skill_path):
                skills["skills"].append(
                    {
                        "name": name,
                        "path": skill_path,
                        "has_skill_md": os.path.isfile(os.path.join(skill_path, "SKILL.md")),
                    }
                )
            else:
                skills["other_entries"].append(name)

    # --- plugins --------------------------------------------------------------

    plugins_dir = os.path.join(claude_dir, "plugins")
    if not os.path.isdir(plugins_dir):
        plugins = None
    else:
        config_path = os.path.join(plugins_dir, "config.json")
        marketplaces_path = os.path.join(plugins_dir, "known_marketplaces.json")
        config_data, err = load_json(config_path)
        if err:
            note(err)
        installed = sorted(as_dict(as_dict(config_data).get("repositories")))
        marketplaces_data, err = load_json(marketplaces_path)
        if err:
            note(err)
        marketplaces = sorted(as_dict(marketplaces_data))
        plugins = {
            "dir": plugins_dir,
            "exists": True,
            "config_path": config_path,
            "installed_repos": installed,
            "marketplaces_path": marketplaces_path,
            "known_marketplaces": marketplaces,
        }

    # --- memory (CLAUDE.md files and on-disk candidates) ----------------------

    user_claude_md = file_entry(os.path.join(claude_dir, "CLAUDE.md"))
    repo_claude_md = file_entry(os.path.join(repo, "CLAUDE.md")) if repo else None
    repo_claude_local_md = (
        file_entry(os.path.join(repo, "CLAUDE.local.md")) if repo else None
    )
    if (
        user_claude_md is None
        and repo_claude_md is None
        and repo_claude_local_md is None
        and desktop_memory_dir is None
    ):
        memory = None
    else:
        memory = {
            "user_claude_md": user_claude_md,
            "repo_claude_md": repo_claude_md,
            "repo_claude_local_md": repo_claude_local_md,
            "desktop_memory_dir": desktop_memory_dir,
        }

    # --- consolidated mcp_servers ----------------------------------------------

    repo_mcpjson_path = os.path.join(repo, ".mcp.json") if repo else None
    repo_mcpjson_exists = bool(repo_mcpjson_path and os.path.isfile(repo_mcpjson_path))
    any_mcp_source = (
        claude_json_file_exists or desktop_config_file_exists or repo_mcpjson_exists
    )
    mcp_servers = None
    if any_mcp_source:
        consolidated = []

        def add_servers(raw, origin):
            for name, cfg in as_dict(raw).items():
                consolidated.append(
                    {
                        "name": str(name),
                        "origin": origin,
                        "transport": detect_transport(cfg),
                        "config": redact(cfg),
                    }
                )

        if claude_json_data is not None:
            add_servers(claude_json_data.get("mcpServers"), "user-global")
            for project in claude_json.get("projects", []):
                add_servers(
                    project["mcp_servers"], "project-local:%s" % project["path"]
                )
        if desktop_config_data is not None:
            add_servers(desktop_config_data.get("mcpServers"), "desktop")
        if repo_mcpjson_exists:
            repo_mcp_data, err = load_json(repo_mcpjson_path)
            if err:
                note(err)
            elif repo_mcp_data is not None and not isinstance(repo_mcp_data, dict):
                note("%s: expected a JSON object; ignoring it" % repo_mcpjson_path)
            else:
                add_servers(repo_mcp_data.get("mcpServers"), "repo:%s" % repo_mcpjson_path)
        by_transport = {}
        for server in consolidated:
            by_transport[server["transport"]] = by_transport.get(server["transport"], 0) + 1
        mcp_servers = {
            "servers": consolidated,
            "counts": {"total": len(consolidated), "by_transport": by_transport},
        }

    # --- exit / emit ------------------------------------------------------------

    found_any = (
        os.path.isdir(claude_dir)
        or claude_json_file_exists
        or appdir is not None
        or repo_mcpjson_exists
        or (repo is not None and os.path.isfile(os.path.join(repo, "CLAUDE.md")))
    )
    if not found_any:
        sys.stderr.write(
            "de-claude: no Claude configuration found (looked in %s, %s, the Claude "
            "Desktop config dir%s); nothing to migrate\n"
            % (
                claude_dir,
                claude_json_path,
                ", or in repo %s" % repo if repo else "",
            )
        )
        sys.exit(1)

    result = {
        "schema": schema,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "home": home,
        "repo": repo,
        "settings": settings,
        "claude_json": claude_json,
        "mcp_servers": mcp_servers,
        "skills": skills,
        "plugins": plugins,
        "memory": memory,
        "desktop": desktop,
        "warnings": warnings,
    }
    json.dump(result, sys.stdout, indent=2)
    sys.stdout.write("\n")
    sys.exit(0)


try:
    main()
except SystemExit:
    raise
except Exception:
    traceback.print_exc()
    sys.stderr.write("de-claude: scan failed unexpectedly (bug); please report this\n")
    sys.exit(3)
PY

  exit "$rc"
}

# --- convert -----------------------------------------------------------------

cmd_convert() {
  local scan_file="" use_stdin=0
  local workspace="" group="" workspace_given=0 group_given=0
  local out_file="" write=0
  local want_policies=0 want_connectors=0 want_memory=0 want_skills=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h | --help)
        convert_usage
        exit 0
        ;;
      --scan-file | --plan-file)
        [ "$#" -ge 2 ] || die "$1 requires a path"
        scan_file="$2"
        shift 2
        ;;
      --scan-file=* | --plan-file=*)
        scan_file="${1#*=}"
        shift
        ;;
      --workspace)
        [ "$#" -ge 2 ] || die "--workspace requires a name"
        workspace="$2"
        workspace_given=1
        shift 2
        ;;
      --workspace=*)
        workspace="${1#*=}"
        workspace_given=1
        shift
        ;;
      --group)
        [ "$#" -ge 2 ] || die "--group requires a name"
        group="$2"
        group_given=1
        shift 2
        ;;
      --group=*)
        group="${1#*=}"
        group_given=1
        shift
        ;;
      --out)
        [ "$#" -ge 2 ] || die "--out requires a path"
        out_file="$2"
        shift 2
        ;;
      --out=*)
        out_file="${1#*=}"
        shift
        ;;
      --write)
        write=1
        shift
        ;;
      --policies)
        want_policies=1
        shift
        ;;
      --connectors)
        want_connectors=1
        shift
        ;;
      --memory)
        want_memory=1
        shift
        ;;
      --skills)
        want_skills=1
        shift
        ;;
      -)
        use_stdin=1
        shift
        ;;
      --*)
        die "unknown option: $1"
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        [ -z "$scan_file" ] || die "unexpected extra argument: $1 (only one SCAN_FILE is accepted)"
        scan_file="$1"
        shift
        ;;
    esac
  done

  if [ "$use_stdin" = 0 ] && [ -z "$scan_file" ] && [ ! -t 0 ]; then
    use_stdin=1 # default: read the scan JSON from piped stdin
  fi

  local areas=""
  [ "$want_policies" = 1 ] && areas="${areas}policies,"
  [ "$want_connectors" = 1 ] && areas="${areas}connectors,"
  [ "$want_memory" = 1 ] && areas="${areas}memory,"
  [ "$want_skills" = 1 ] && areas="${areas}skills,"

  if [ "$write" = 1 ]; then
    [ -n "$areas" ] || die "--write needs at least one area flag: --policies, --connectors, --memory or --skills"
    if [ "$want_policies" = 1 ] || [ "$want_connectors" = 1 ]; then
      [ "$workspace_given" = 1 ] || die "--write --policies/--connectors requires --workspace NAME"
      [ "$group_given" = 1 ] || die "--write --policies/--connectors requires --group NAME"
      command -v kei >/dev/null 2>&1 ||
        die "the kei CLI is required for policy and connector actions but was not found on PATH"
    fi
  else
    if [ -n "$areas" ]; then
      printf 'de-claude: warning: area flags have no effect without --write\n' >&2
    fi
  fi

  if [ "$use_stdin" = 1 ]; then
    DE_CLAUDE_SCAN_DATA="$(cat)"
    [ -n "$DE_CLAUDE_SCAN_DATA" ] || die "empty scan on stdin"
  else
    [ -f "$scan_file" ] || {
      printf 'de-claude: convert: scan file not found: %s\n' "$scan_file" >&2
      exit 1 # input error, not usage — same code as an unreadable scan in python
    }
  fi

  command -v python3 >/dev/null 2>&1 ||
    die "python3 is required but was not found on PATH - install Python 3 and retry"

  local rc=0
  DE_CLAUDE_SCAN_FILE="$scan_file" \
    DE_CLAUDE_SCAN_DATA="${DE_CLAUDE_SCAN_DATA:-}" \
    DE_CLAUDE_WORKSPACE="${workspace:-WS}" \
    DE_CLAUDE_GROUP="${group:-GROUP}" \
    DE_CLAUDE_OUT="$out_file" \
    DE_CLAUDE_WRITE="$write" \
    DE_CLAUDE_AREAS="${areas%,}" \
    python3 - <<'PY' || rc=$?
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import traceback
from datetime import datetime, timezone

SCHEMA = "de-claude.plan/v1"
SCAN_SCHEMA = "de-claude.scan/v1"

DENY_WINS_NOTE = (
    "deny wins: for the same target, kei applies --deny over --allow"
)
NO_CATCH_ALL_NOTE = (
    "no catch-all shell:* deny row is ever emitted: a blanket shell deny "
    "would block every Bash call for everyone"
)
EXACT_BROADENS_NOTE = (
    "a Claude exact-match Bash rule maps to a kei shell: prefix match, which "
    "is slightly broader than Claude's exact matching"
)
STDIO_NOTE = (
    "stdio MCP servers are never dropped: they stay in the target harness's "
    "own MCP config (the plan reports them as review items)"
)


def fail(msg, code):
    sys.stderr.write("de-claude: convert: %s\n" % msg)
    sys.exit(code)


def main():
    # --- load the scan document ------------------------------------------

    scan_file = os.environ.get("DE_CLAUDE_SCAN_FILE") or None
    scan_data = os.environ.get("DE_CLAUDE_SCAN_DATA")
    if scan_file:
        try:
            with open(scan_file, "r", encoding="utf-8") as handle:
                scan = json.load(handle)
        except OSError as exc:
            fail("cannot read scan file %s: %s" % (scan_file, exc), 1)
        except json.JSONDecodeError as exc:
            fail("%s is not valid JSON: %s" % (scan_file, exc), 1)
    elif scan_data is not None:
        try:
            scan = json.loads(scan_data)
        except json.JSONDecodeError as exc:
            fail("scan JSON on stdin is not valid JSON: %s" % exc, 1)
    else:
        fail("no scan input: pass a scan file, '-' for stdin, or pipe the scan output", 2)

    if not isinstance(scan, dict) or scan.get("schema") != SCAN_SCHEMA:
        fail(
            "unsupported scan document: expected schema %r "
            "(produce one with: de-claude.sh scan)" % SCAN_SCHEMA,
            1,
        )

    workspace = os.environ.get("DE_CLAUDE_WORKSPACE") or "WS"
    group = os.environ.get("DE_CLAUDE_GROUP") or "GROUP"
    out_file = os.environ.get("DE_CLAUDE_OUT") or None
    write_mode = os.environ.get("DE_CLAUDE_WRITE") == "1"
    areas = set(
        a for a in (os.environ.get("DE_CLAUDE_AREAS") or "").split(",") if a
    )

    warnings = []
    actions = []
    review = []
    counters = {
        "policy-allow": 0,
        "policy-deny": 0,
        "connector": 0,
        "memory": 0,
        "skill": 0,
        "review": 0,
    }

    def next_id(kind):
        counters[kind] += 1
        return "%s-%03d" % (kind, counters[kind])

    def review_item(area, source, reason, value=None, suggestion=None):
        review.append(
            {
                "id": next_id("review"),
                "area": area,
                "source": source,
                "reason": reason,
                "value": value,
                "suggestion": suggestion,
            }
        )

    # --- permissions -> kei policy rows -----------------------------------

    def policy_row(target, access, source, claude_entry, notes):
        aid = next_id("policy-" + access)
        flag = "--allow" if access == "allow" else "--deny"
        all_notes = list(notes)
        if access == "deny":
            all_notes.append(DENY_WINS_NOTE)
        actions.append(
            {
                "id": aid,
                "area": "policies",
                "kind": "policy_create",
                "source": source,
                "target": "kei policy row",
                "value": {"claude": claude_entry, "access": access, "kei_target": target},
                "command": "kei policy create --workspace %s --group %s %s %s --yes"
                % (shlex.quote(workspace), shlex.quote(group), flag, shlex.quote(target)),
                "notes": all_notes,
            }
        )

    def catch_all_review(access, source, claude_entry):
        if access == "deny":
            reason = (
                "catch-all shell deny: no catch-all shell:* deny row is ever "
                "emitted — a blanket deny would block every Bash call for "
                "everyone; inspect by hand if you really want that"
            )
        else:
            reason = (
                "blanket shell allow: defeats governance — review by hand before "
                "creating any equivalent"
            )
        review_item("policies", source, reason, {"claude": claude_entry, "access": access})

    converted_exact = False
    settings = scan.get("settings")
    if settings:
        perms = settings.get("permissions") or {}
        for access in ("allow", "deny"):
            for i, raw_entry in enumerate(perms.get(access) or []):
                source = "settings.permissions.%s[%d]" % (access, i)
                if not isinstance(raw_entry, str) or not raw_entry.strip():
                    review_item(
                        "policies", source,
                        "non-string permission entry; inspect by hand",
                        {"entry": raw_entry},
                    )
                    continue
                entry = raw_entry.strip()
                m = re.match(r"^([A-Za-z][A-Za-z0-9_]*)\((.*)\)$", entry, re.S)
                if m:
                    tool, spec = m.group(1), m.group(2).strip()
                elif re.match(r"^[A-Za-z][A-Za-z0-9_]*$", entry):
                    tool, spec = entry, None
                else:
                    review_item(
                        "policies", source,
                        "unrecognized permission entry; inspect by hand",
                        {"claude": entry},
                    )
                    continue
                if tool == "Bash":
                    if spec is None:
                        catch_all_review(access, source, entry)
                    elif spec.endswith(":*"):
                        prefix = spec[:-2].strip()
                        if prefix in ("", "*"):
                            catch_all_review(access, source, entry)
                        else:
                            policy_row(
                                "shell:" + prefix, access, source, entry,
                                ["Claude '%s:*' wildcard maps to kei's prefix match" % prefix],
                            )
                    elif "*" in spec:
                        review_item(
                            "policies", source,
                            "mid-word Bash wildcard has no kei equivalent: kei shell: "
                            "matches at word boundaries, not substrings (mappings.md §1)",
                            {"claude": entry},
                        )
                    else:
                        policy_row("shell:" + spec, access, source, entry, [EXACT_BROADENS_NOTE])
                        converted_exact = True
                elif tool in ("Read", "Edit", "Write"):
                    if spec is None:
                        review_item(
                            "policies", source,
                            "bare %s rule has no path target; inspect by hand" % tool,
                            {"claude": entry},
                        )
                    elif access == "deny":
                        policy_row(
                            "path:" + spec, access, source, entry,
                            ["file-tool deny renders natively on OpenCode; the row is "
                             "still created so other harnesses can mirror it"],
                        )
                    else:
                        review_item(
                            "policies", source,
                            "harnesses allow %s by default; a Claude allow rule needs no "
                            "command-policy equivalent (mappings.md §1)" % tool,
                            {"claude": entry},
                        )
                elif tool == "Skill":
                    if spec is None:
                        review_item(
                            "policies", source,
                            "bare Skill rule has no skill name; inspect by hand",
                            {"claude": entry},
                        )
                    else:
                        policy_row("skill:" + spec, access, source, entry, [])
                elif tool in ("WebFetch", "WebSearch"):
                    review_item(
                        "policies", source,
                        "no direct kei equivalent for web rules (mappings.md §1); "
                        "inspect by hand",
                        {"claude": entry},
                    )
                elif tool.startswith("mcp__"):
                    parts = tool.split("__")
                    if spec is not None:
                        review_item(
                            "policies", source,
                            "unexpected specifier on an mcp permission rule",
                            {"claude": entry},
                        )
                    elif len(parts) >= 3:
                        server_name = "__".join(parts[1:-1])
                        policy_row(
                            "tool:" + parts[-1], access, source, entry,
                            ["tool:<name> applies once the %r server is a kei "
                             "connector; see the connector actions in this plan"
                             % server_name],
                        )
                    else:
                        review_item(
                            "policies", source,
                            "server-scoped mcp rule (%s): create one row per tool "
                            "after the connector's manifest is approved" % tool,
                            {"claude": entry},
                        )
                else:
                    review_item(
                        "policies", source,
                        "no mapping in mappings.md for tool %r; inspect by hand" % tool,
                        {"claude": entry},
                    )
        allowed_tools_projects = [
            p["path"]
            for p in ((scan.get("claude_json") or {}).get("projects") or [])
            if p.get("allowed_tools")
        ]
        if allowed_tools_projects:
            review_item(
                "policies", "claude_json.projects[*].allowed_tools",
                "per-project allowedTools lists are Claude-side allowlists; kei policy "
                "rows are group-scoped — create equivalent allow rows by hand if you "
                "want them group-wide",
                {"projects": allowed_tools_projects},
            )

    # --- mcp servers -> kei connectors --------------------------------------

    def make_slug(name, used):
        slug = re.sub(r"[^a-z0-9_]+", "_", str(name).lower()).strip("_")
        if not slug:
            slug = "mcp"
        if not slug[0].isalpha():
            slug = "mcp_" + slug
        slug = slug[:48]
        if len(slug) < 2:
            slug = slug + "_mcp"
        base, n = slug, 2
        while slug in used:
            slug = "%s_%d" % (base, n)
            n += 1
        used.add(slug)
        return slug

    stdio_present = False
    servers = ((scan.get("mcp_servers") or {}).get("servers")) or []
    used_slugs = set()
    for idx, server in enumerate(servers):
        name = server.get("name") or "unnamed"
        transport = server.get("transport")
        origin = server.get("origin")
        config = server.get("config") or {}
        source = "mcp_servers.servers[%d] (%s)" % (idx, name)
        if transport in ("http", "sse"):
            url = config.get("url")
            cred_keys = sorted(
                list((config.get("headers") or {}).keys())
                + list((config.get("env") or {}).keys())
            )
            if not url:
                review_item(
                    "connectors", source,
                    "no url recorded in the scan; inspect by hand",
                    {"name": name, "origin": origin},
                )
            elif not str(url).startswith("https://"):
                review_item(
                    "connectors", source,
                    "--mcp-url must be https and this URL is not; inspect by hand",
                    {"name": name, "url": url},
                )
            elif cred_keys:
                review_item(
                    "connectors", source,
                    "plan-only: this remote MCP server carries credentials (headers/env "
                    "keys: %s) and the plan never re-types secrets. Create it per user "
                    "instead: `kei connectors create --account-model per_user ...` for "
                    "account-scoped providers, or create the MCP connector and run "
                    "`kei connectors connect <connector-id> --workspace WS` for the "
                    "per-user OAuth flow. See the kei-mcp-connectors skill."
                    % ", ".join(cred_keys),
                    {"name": name, "origin": origin, "transport": transport, "url": url},
                    "kei-mcp-connectors skill",
                )
            else:
                slug = make_slug(name, used_slugs)
                notes = [
                    "after create: `kei connectors connect <connector-id> --workspace WS` "
                    "connects accounts (per-user OAuth where the provider needs it)",
                    "tools fail closed until the connector's tool manifest is approved; "
                    "then `kei harness sync`",
                ]
                if origin != "user-global":
                    notes.append(
                        "claude source was %s; a kei connector is workspace-wide" % origin
                    )
                disabled_in = [
                    p["path"]
                    for p in ((scan.get("claude_json") or {}).get("projects") or [])
                    if name in (p.get("disabled_mcpjson_servers") or [])
                ]
                if disabled_in:
                    notes.append(
                        "claude had this repo .mcp.json server disabled in: %s"
                        % ", ".join(disabled_in)
                    )
                actions.append(
                    {
                        "id": next_id("connector"),
                        "area": "connectors",
                        "kind": "connector_create",
                        "source": source,
                        "target": "kei connector %s" % slug,
                        "value": {"name": name, "slug": slug, "url": url},
                        "command": (
                            "kei connectors create --workspace %s --template custom_mcp "
                            "--kind mcp --label %s --slug %s --mcp-url %s --yes"
                            % (
                                shlex.quote(workspace),
                                shlex.quote(name),
                                shlex.quote(slug),
                                shlex.quote(url),
                            )
                        ),
                        "notes": notes,
                    }
                )
        elif transport == "stdio":
            stdio_present = True
            review_item(
                "connectors", source,
                "stdio MCP server: not supported — runs locally, never dropped. Kei "
                "connectors govern remote MCP only; keep it in the target harness's own "
                "MCP config (Pi: the agent dir's mcp.json or the repo's .pi/mcp.json) or "
                "re-expose it behind a governed tool adapter (kei-tool-adapters skill)",
                {"name": name, "origin": origin, "transport": "stdio", "config": config},
            )
        else:
            review_item(
                "connectors", source,
                "transport %r could not be classified; inspect by hand" % transport,
                {"name": name, "origin": origin, "config": config},
            )

    # --- memory: CLAUDE.md flavors -> AGENTS.md ------------------------------

    def memory_action(source, source_label, target, scope, notes):
        conflict = None
        if os.path.exists(target):
            same = False
            try:
                with open(source, "rb") as a, open(target, "rb") as b:
                    same = a.read() == b.read()
            except OSError:
                same = False
            conflict = "identical" if same else "differs"
        if conflict == "differs":
            review_item(
                "memory", source_label,
                "%s already exists with different content — merge instead of overwrite "
                "(mappings.md §3)" % target,
                {"target": target},
            )
            return
        all_notes = list(notes)
        if conflict == "identical":
            all_notes.append(
                "target already matches the source; --write will skip it (idempotent)"
            )
        actions.append(
            {
                "id": next_id("memory"),
                "area": "memory",
                "kind": "memory_write",
                "source": source,
                "target": target,
                "value": {"scope": scope, "conflict": conflict},
                "command": "cp -p %s %s" % (shlex.quote(source), shlex.quote(target)),
                "notes": all_notes,
            }
        )

    memory = scan.get("memory") or {}
    home = scan.get("home")
    repo = scan.get("repo")
    repo_md = memory.get("repo_claude_md")
    if repo and repo_md and repo_md.get("exists"):
        memory_action(
            repo_md["path"], "memory.repo_claude_md",
            os.path.join(repo, "AGENTS.md"), "repo",
            [
                "repo CLAUDE.md becomes AGENTS.md next to it (mappings.md §3); "
                "CLAUDE.md stays as the Claude flavor and both are kept in sync",
            ],
        )
    user_md = memory.get("user_claude_md")
    if user_md and user_md.get("exists") and home:
        memory_action(
            user_md["path"], "memory.user_claude_md",
            os.path.join(home, ".pi", "agent", "AGENTS.md"), "user (Pi agent dir)",
            ["user CLAUDE.md becomes the Pi agent-dir AGENTS.md (mappings.md §3)"],
        )
        review_item(
            "memory", "memory.user_claude_md",
            "Codex, OpenCode and Cursor also read global memory files, but their exact "
            "paths are unverified (mappings.md §3): copy the user CLAUDE.md content by "
            "hand after checking the target path",
            {"candidates": ["~/.codex/AGENTS.md", "~/.config/opencode/AGENTS.md",
                            "~/.cursor/CLAUDE.md"]},
        )
    local_md = memory.get("repo_claude_local_md")
    if local_md and local_md.get("exists"):
        review_item(
            "memory", "memory.repo_claude_local_md",
            "personal notes: no shared-file equivalent — never fold personal notes into "
            "a shared AGENTS.md (mappings.md §3); copy them to the target harness's "
            "personal memory location by hand",
            {"path": local_md["path"]},
        )
    desktop_md = memory.get("desktop_memory_dir")
    if desktop_md and desktop_md.get("exists"):
        review_item(
            "memory", "memory.desktop_memory_dir",
            "Claude Desktop on-disk memory dir found; no documented equivalent — "
            "inspect by hand (mappings.md §3)",
            {"path": desktop_md["path"]},
        )

    # --- skills -> the shared ~/.agents/skills dir ----------------------------

    skills = scan.get("skills")
    if skills and skills.get("exists") and home:
        for entry in skills.get("skills") or []:
            name = entry.get("name") or "unnamed"
            if not entry.get("has_skill_md"):
                review_item(
                    "skills", "skills.skills.%s" % name,
                    "skill directory has no SKILL.md — not a portable skill; "
                    "inspect by hand",
                    {"path": entry.get("path")},
                )
                continue
            target = os.path.join(home, ".agents", "skills", name)
            notes = [
                "shared dir ~/.agents/skills serves Codex, OpenCode and Pi "
                "(mappings.md §4); Claude keeps reading ~/.claude/skills until it is "
                "retired; OpenCode reads the shared dir too, but its native "
                "~/.config/opencode/skills takes precedence — clear stale copies "
                "there or they shadow the migrated skill",
                "plan-only links for harnesses that do not read the shared dir: "
                "cursor: `ln -sfn %s ~/.cursor/skills/%s`"
                % (shlex.quote(target), name),
            ]
            actions.append(
                {
                    "id": next_id("skill"),
                    "area": "skills",
                    "kind": "skill_install",
                    "source": entry.get("path"),
                    "target": target,
                    "value": {"skill": name, "has_skill_md": True},
                    "command": "cp -R -p %s %s"
                    % (shlex.quote(entry.get("path") or ""), shlex.quote(target)),
                    "notes": notes,
                }
            )
        other = skills.get("other_entries") or []
        if other:
            review_item(
                "skills", "skills.other_entries",
                "non-directory entries in ~/.claude/skills; inspect by hand",
                {"entries": other},
            )

    # --- plugins: plan-only ---------------------------------------------------

    plugins = scan.get("plugins") or {}
    enabled = (scan.get("settings") or {}).get("enabled_plugins") or []
    installed = plugins.get("installed_repos") or []
    marketplaces = plugins.get("known_marketplaces") or []
    if enabled:
        review_item(
            "plugins", "settings.enabled_plugins",
            "enabled plugins map to per-harness installs: the HaikeiLabs skills ship "
            "as a plugin — `kei connect <harness>` installs the skill set and wires "
            "the harness (mappings.md §4); any other plugin needs a target-harness "
            "equivalent",
            {"enabled": enabled},
        )
    if installed or marketplaces:
        review_item(
            "plugins", "plugins.*",
            "plugin repositories and marketplaces have no kei converter in v1 "
            "(plan-only, never dropped) — reinstall the ones you keep in the target "
            "harness",
            {"installed_repos": installed, "known_marketplaces": marketplaces},
        )

    # --- plan-level notes and summary -----------------------------------------

    notes = [DENY_WINS_NOTE, NO_CATCH_ALL_NOTE]
    if converted_exact:
        notes.append(EXACT_BROADENS_NOTE)
    if stdio_present:
        notes.append(STDIO_NOTE)
    if not actions and not review:
        notes.append("nothing to convert: the scan shows no permissions, connectors, "
                     "memory, skills or plugins")

    def summarize_actions():
        by_area = {}
        for act in actions:
            by_area[act["area"]] = by_area.get(act["area"], 0) + 1
        return {
            "actions": len(actions),
            "commands": sum(1 for act in actions if act["command"]),
            "by_area": {
                k: by_area.get(k, 0) for k in ("policies", "connectors", "memory", "skills")
            },
            "review": len(review),
            "warnings": len(warnings),
        }

    plan = {
        "schema": SCHEMA,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "mode": "plan",
        "scan": scan,
        "workspace": workspace,
        "group": group,
        "summary": summarize_actions(),
        "notes": notes,
        "actions": actions,
        "review": review,
        "warnings": warnings,
    }

    # --- write mode -------------------------------------------------------------

    if write_mode:

        def run_kei(cmd_string):
            argv = shlex.split(cmd_string)
            try:
                proc = subprocess.run(argv, capture_output=True, text=True, timeout=180)
            except FileNotFoundError:
                return "failed", "kei CLI not found on PATH"
            except subprocess.TimeoutExpired:
                return "failed", "kei command timed out"
            combined = (proc.stderr or "") + (proc.stdout or "")
            lines = [
                ln
                for ln in (proc.stderr or proc.stdout or "").strip().splitlines()
                if ln.strip()
            ]
            detail = lines[-1] if lines else "exit %d" % proc.returncode
            if proc.returncode == 0:
                return "executed", detail
            if re.search(r"already exists|ALREADY_EXISTS|409|conflict", combined, re.I):
                return "skipped_existing", detail
            return "failed", "exit %d: %s" % (proc.returncode, detail)

        def tree_signature(root):
            sig = []
            for base, dirs, files in os.walk(root):
                dirs.sort()
                for fname in sorted(files):
                    path = os.path.join(base, fname)
                    rel = os.path.relpath(path, root)
                    try:
                        with open(path, "rb") as handle:
                            data = handle.read()
                    except OSError:
                        data = None
                    sig.append((rel, data))
            return sig

        def memory_copy(source, target):
            if not os.path.isfile(source):
                return "failed", "source file is missing: %s" % source
            if os.path.exists(target):
                try:
                    with open(source, "rb") as a, open(target, "rb") as b:
                        if a.read() == b.read():
                            return "skipped_existing", "target already matches the source"
                except OSError as exc:
                    return "failed", "cannot compare %s: %s" % (target, exc)
                return "skipped_conflict", "target exists with different content (review item)"
            try:
                os.makedirs(os.path.dirname(target), exist_ok=True)
                shutil.copy2(source, target)
            except OSError as exc:
                return "failed", str(exc)
            return "executed", "copied to %s" % target

        def skill_copy(source, target):
            if not source or not os.path.isdir(source):
                return "failed", "source directory is missing: %s" % source
            if os.path.exists(target):
                if not os.path.isdir(target):
                    return "skipped_conflict", "target exists and is not a directory"
                try:
                    same = tree_signature(source) == tree_signature(target)
                except OSError as exc:
                    return "failed", "cannot compare trees: %s" % exc
                if same:
                    return "skipped_existing", "target already matches the source"
                return "skipped_conflict", "target differs from the source (review item)"
            try:
                shutil.copytree(source, target)
            except OSError as exc:
                return "failed", str(exc)
            return "executed", "installed at %s" % target

        results = []
        for act in actions:
            area = act["area"]
            if area not in areas:
                results.append(
                    {"id": act["id"], "area": area, "kind": act["kind"],
                     "status": "not_requested", "detail": ""}
                )
                continue
            if act["kind"] in ("policy_create", "connector_create"):
                status, detail = run_kei(act["command"])
            elif act["kind"] == "memory_write":
                status, detail = memory_copy(act["source"], act["target"])
            elif act["kind"] == "skill_install":
                status, detail = skill_copy(act["source"], act["target"])
            else:
                status, detail = "failed", "unknown action kind %r" % act["kind"]
            results.append(
                {"id": act["id"], "area": area, "kind": act["kind"],
                 "status": status, "detail": detail}
            )
            if status == "failed":
                warnings.append("%s failed: %s" % (act["id"], detail))

        counts = {}
        for res in results:
            counts[res["status"]] = counts.get(res["status"], 0) + 1
        plan["mode"] = "write"
        plan["summary"] = {
            "executed": counts.get("executed", 0),
            "skipped_existing": counts.get("skipped_existing", 0),
            "skipped_conflict": counts.get("skipped_conflict", 0),
            "not_requested": counts.get("not_requested", 0),
            "failed": counts.get("failed", 0),
            "review": len(review),
            "warnings": len(warnings),
        }
        plan["results"] = results

    # --- emit ---------------------------------------------------------------------

    payload = json.dumps(plan, indent=2) + "\n"
    if out_file:
        try:
            with open(out_file, "w", encoding="utf-8") as handle:
                handle.write(payload)
        except OSError as exc:
            fail("cannot write %s: %s" % (out_file, exc), 2)
        sys.stderr.write("de-claude: convert: wrote %s\n" % out_file)
    else:
        sys.stdout.write(payload)

    if write_mode:
        sys.exit(1 if plan["summary"].get("failed", 0) else 0)
    sys.exit(0)


try:
    main()
except SystemExit:
    raise
except Exception:
    traceback.print_exc()
    sys.stderr.write("de-claude: convert failed unexpectedly (bug); please report this\n")
    sys.exit(3)
PY

  exit "$rc"
}

# --- parity --------------------------------------------------------------------

cmd_parity() {
  local skill_dir="" baseline="" target="" profiles="" out_dir="" repeats=""
  local spec="" gen_only=0 init=0 compare_a="" compare_b="" runner="" threshold=""
  local suite_name="" max_tokens=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h | --help)
        parity_usage
        exit 0
        ;;
      --baseline)
        [ "$#" -ge 2 ] || die "--baseline requires a model profile"
        baseline="$2"
        shift 2
        ;;
      --baseline=*)
        baseline="${1#*=}"
        shift
        ;;
      --target)
        [ "$#" -ge 2 ] || die "--target requires a model profile"
        target="$2"
        shift 2
        ;;
      --target=*)
        target="${1#*=}"
        shift
        ;;
      --profiles)
        [ "$#" -ge 2 ] || die "--profiles requires a file"
        profiles="$2"
        shift 2
        ;;
      --profiles=*)
        profiles="${1#*=}"
        shift
        ;;
      --repeats)
        [ "$#" -ge 2 ] || die "--repeats requires a number"
        repeats="$2"
        shift 2
        ;;
      --repeats=*)
        repeats="${1#*=}"
        shift
        ;;
      --threshold)
        [ "$#" -ge 2 ] || die "--threshold requires a number"
        threshold="$2"
        shift 2
        ;;
      --threshold=*)
        threshold="${1#*=}"
        shift
        ;;
      --max-tokens)
        [ "$#" -ge 2 ] || die "--max-tokens requires a number"
        max_tokens="$2"
        shift 2
        ;;
      --max-tokens=*)
        max_tokens="${1#*=}"
        shift
        ;;
      --out)
        [ "$#" -ge 2 ] || die "--out requires a directory"
        out_dir="$2"
        shift 2
        ;;
      --out=*)
        out_dir="${1#*=}"
        shift
        ;;
      --spec)
        [ "$#" -ge 2 ] || die "--spec requires a file"
        spec="$2"
        shift 2
        ;;
      --spec=*)
        spec="${1#*=}"
        shift
        ;;
      --init)
        init=1
        shift
        ;;
      --gen-only)
        gen_only=1
        shift
        ;;
      --compare)
        [ "$#" -ge 3 ] || die "--compare requires two benchmark.json files"
        compare_a="$2"
        compare_b="$3"
        shift 3
        ;;
      --suite-name)
        [ "$#" -ge 2 ] || die "--suite-name requires a name"
        suite_name="$2"
        shift 2
        ;;
      --suite-name=*)
        suite_name="${1#*=}"
        shift
        ;;
      --runner)
        [ "$#" -ge 2 ] || die "--runner requires a command"
        runner="$2"
        shift 2
        ;;
      --runner=*)
        runner="${1#*=}"
        shift
        ;;
      --*)
        die "unknown option: $1"
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        [ -z "$skill_dir" ] || die "unexpected extra argument: $1 (only one SKILL_DIR is accepted)"
        skill_dir="$1"
        shift
        ;;
    esac
  done

  if [ "$gen_only" = 0 ] && [ "$init" = 0 ] && [ -z "$compare_a" ]; then
    [ -n "$baseline" ] || die "parity requires --baseline PROFILE (or --gen-only / --compare)"
    [ -n "$target" ] || die "parity requires --target PROFILE (or --gen-only / --compare)"
  fi
  [ -n "$skill_dir" ] || [ -n "$compare_a" ] ||
    die "parity requires a SKILL_DIR argument (or --compare A B)"

  command -v python3 >/dev/null 2>&1 ||
    die "python3 is required but was not found on PATH - install Python 3 and retry"

  local rc=0
  DE_CLAUDE_SKILL_DIR="$skill_dir" \
    DE_CLAUDE_BASELINE="$baseline" \
    DE_CLAUDE_TARGET="$target" \
    DE_CLAUDE_PROFILES="$profiles" \
    DE_CLAUDE_OUT="$out_dir" \
    DE_CLAUDE_REPEATS="$repeats" \
    DE_CLAUDE_SPEC="$spec" \
    DE_CLAUDE_GEN_ONLY="$gen_only" \
    DE_CLAUDE_INIT="$init" \
    DE_CLAUDE_COMPARE_A="$compare_a" \
    DE_CLAUDE_COMPARE_B="$compare_b" \
    DE_CLAUDE_RUNNER="$runner" \
    DE_CLAUDE_THRESHOLD="$threshold" \
    DE_CLAUDE_SUITE_NAME="$suite_name" \
    DE_CLAUDE_MAX_TOKENS="$max_tokens" \
    python3 - <<'PY' || rc=$?
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import traceback
from datetime import datetime, timezone

REPORT_SCHEMA = "de-claude.parity/v1"
SPEC_SCHEMA = "de-claude.parity-spec/v1"
SUITE_SCHEMA = "agentware.eval-suite.v1"

ERROR_REASON_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(Error|Exception|Interrupt|Exit)\b")
DENY_REASON_RE = re.compile(r"denied by policy|not denied|was denied", re.I)
# the runner appends this to a case's reason when the reply was cut off at
# max_tokens (finish_reason == "length"); a truncated reply says nothing about
# the skill, so it must never be scored as a regression
TRUNCATED_REASON_RE = re.compile(r"reply truncated at max_tokens", re.I)
CASE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
CONTENT_KEYS = ("contains_all", "contains_any", "regex", "not_contains")
EXPECT_KEYS = ("tool", "args", "required_arg_keys", "forbidden_arg_keys",
               "forbidden_tools", "deny")


def fail(msg, code):
    sys.stderr.write("de-claude: parity: %s\n" % msg)
    sys.exit(code)


def warn(warnings, msg):
    warnings.append(msg)
    sys.stderr.write("de-claude: parity: warning: %s\n" % msg)


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return handle.read()
    except OSError as exc:
        fail("cannot read %s: %s" % (path, exc), 2)


def strip_frontmatter(text):
    m = re.match(r"\A---\s*\r?\n.*?\r?\n---\s*\r?\n?", text, re.S)
    return text[m.end():] if m else text


def sanitize_name(raw):
    name = re.sub(r"[^a-z0-9_-]+", "-", (raw or "").lower()).strip("-")
    return name or "skill"


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def load_spec(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            spec = json.load(handle)
    except OSError as exc:
        fail("cannot read parity spec %s: %s" % (path, exc), 2)
    except json.JSONDecodeError as exc:
        fail("%s is not valid JSON: %s" % (path, exc), 2)
    if not isinstance(spec, dict) or spec.get("schema") != SPEC_SCHEMA:
        fail("parity spec must declare schema %r (see --init for a starter)" % SPEC_SCHEMA, 2)
    cases = spec.get("cases")
    if not isinstance(cases, list) or not cases:
        fail("parity spec needs a non-empty cases list", 2)
    tools = spec.get("tools") or []
    if not isinstance(tools, list):
        fail("parity spec: tools must be a list", 2)
    tool_names = []
    for tool in tools:
        if isinstance(tool, str):
            tool_names.append(tool)
        elif isinstance(tool, dict) and isinstance(tool.get("name"), str):
            tool_names.append(tool["name"])
        elif (isinstance(tool, dict) and tool.get("type") == "function"
              and isinstance(tool.get("function"), dict)
              and isinstance(tool["function"].get("name"), str)):
            tool_names.append(tool["function"]["name"])
        else:
            fail("parity spec: every tools entry needs a name", 2)
    ids = set()
    for i, case in enumerate(cases):
        if not isinstance(case, dict):
            fail("parity spec: case %d must be an object" % i, 2)
        cid = case.get("id")
        if not isinstance(cid, str) or not CASE_ID_RE.match(cid):
            fail("parity spec: case %d: id must match [a-z0-9][a-z0-9._-]{0,63}" % i, 2)
        if cid in ids:
            fail("parity spec: duplicate case id %r" % cid, 2)
        ids.add(cid)
        if not isinstance(case.get("prompt"), str) or not case["prompt"].strip():
            fail("parity spec: case %s: prompt is required" % cid, 2)
        expect = case.get("expect") or {}
        if not isinstance(expect, dict):
            fail("parity spec: case %s: expect must be an object" % cid, 2)
        content = case.get("content") or {}
        if not isinstance(content, dict):
            fail("parity spec: case %s: content must be an object" % cid, 2)
        for key in content:
            if key not in CONTENT_KEYS:
                fail("parity spec: case %s: unknown content check %r" % (cid, key), 2)
        allowed = case.get("allowed_tools")
        if allowed is not None and not isinstance(allowed, list):
            fail("parity spec: case %s: allowed_tools must be a list" % cid, 2)
        if expect.get("deny") and not allowed:
            fail("parity spec: case %s: deny cases need allowed_tools (a deny case "
                 "asserts that calls outside the allowlist are refused)" % cid, 2)
        if expect.get("tool") and expect["tool"] not in tool_names:
            fail("parity spec: case %s: expect.tool %r is not declared in spec.tools"
                 % (cid, expect["tool"]), 2)
        for name in allowed or []:
            if name not in tool_names:
                fail("parity spec: case %s: allowed_tools %r is not declared in "
                     "spec.tools" % (cid, name), 2)
        if expect.get("args") is not None and not expect.get("tool"):
            fail("parity spec: case %s: expect.args requires expect.tool" % cid, 2)
    return spec


def starter_spec(skill_name):
    return {
        "schema": SPEC_SCHEMA,
        "doc": "One case per behavior the skill must keep after the harness move. "
               "Checks are deterministic: expect.tool/args/required_arg_keys/"
               "forbidden_arg_keys/forbidden_tools/deny, and content.contains_all/"
               "contains_any/regex/not_contains. Deny cases need allowed_tools. "
               "See skills/de-claude/references/mappings.md (eval parity section).",
        "skill": skill_name,
        "repeats": 3,
        "cases": [
            {
                "id": "smoke-reply",
                "prompt": "Summarize in one sentence what the %s skill is for." % skill_name,
                "content": {"contains_any": [skill_name]},
            }
        ],
    }


def suite_tools(tools):
    # the runner's eval-suite schema requires the full OpenAI tool shape
    # {"type": "function", "function": {"name": ...}}: plain strings and bare
    # {"name": ...} defs fail validation there, so normalize while building
    built = []
    for tool in tools:
        if isinstance(tool, str):
            built.append({"type": "function", "function": {"name": tool}})
        elif (isinstance(tool, dict) and tool.get("type") == "function"
              and isinstance(tool.get("function"), dict)):
            built.append(tool)  # already full shape — pass through
        elif isinstance(tool, dict) and isinstance(tool.get("name"), str):
            fn = {"name": tool["name"]}
            if "description" in tool:
                if not isinstance(tool["description"], str):
                    fail("parity spec: tool %s: description must be a string"
                         % tool["name"], 2)
                fn["description"] = tool["description"]
            if "parameters" in tool:
                if not isinstance(tool["parameters"], dict):
                    fail("parity spec: tool %s: parameters must be an object"
                         % tool["name"], 2)
                fn["parameters"] = tool["parameters"]
            built.append({"type": "function", "function": fn})
        else:
            fail("parity spec: every tools entry needs a name", 2)
    return built


def build_suite(spec, skill_dir, spec_path, out_dir, suite_name):
    os.makedirs(out_dir, exist_ok=True)
    prompt_rel = "system-prompt.md"
    source_prompt = spec.get("system_prompt_file")
    if source_prompt:
        prompt = read_text(os.path.join(os.path.dirname(os.path.abspath(spec_path)), source_prompt))
    else:
        prompt = read_text(os.path.join(skill_dir, "SKILL.md"))
        prompt = strip_frontmatter(prompt)
    if not prompt.endswith("\n"):
        prompt += "\n"
    with open(os.path.join(out_dir, prompt_rel), "w", encoding="utf-8") as handle:
        handle.write(prompt)
    cases = []
    for case in spec["cases"]:
        expect = {}
        raw = case.get("expect") or {}
        for key in EXPECT_KEYS:
            if key in raw:
                expect[key] = raw[key]
        content = case.get("content") or {}
        if content:
            expect["content"] = {k: content[k] for k in CONTENT_KEYS if k in content}
        built = {"id": case["id"], "prompt": case["prompt"]}
        if case.get("allowed_tools"):
            built["context"] = {"allowed_tools": list(case["allowed_tools"])}
        built["expect"] = expect
        cases.append(built)
    return {
        "schema": SUITE_SCHEMA,
        "suite": suite_name,
        "kind": "skill",
        "system_prompt_file": prompt_rel,
        "tools": suite_tools(spec.get("tools") or []),
        "repeats": int(spec.get("repeats", 3)),
        "cases": cases,
    }


def runner_runs(cmd):
    # a PATH candidate must actually run: a broken install (e.g. a pyenv shim
    # raising ModuleNotFoundError) must fall through to the uvx fallback
    try:
        proc = subprocess.run(cmd + ["--help"], capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return proc.returncode == 0


def runner_cmd():
    if os.environ.get("DE_CLAUDE_RUNNER"):
        return shlex.split(os.environ["DE_CLAUDE_RUNNER"])
    path = shutil.which("agentware-evals")
    if path and runner_runs([path]):
        return [path]
    uvx = shutil.which("uvx")
    if uvx:
        return [uvx, "--from", "haikeilabs-agentware[evals]", "agentware-evals"]
    return None


def run_side(side, profile, suite_path, out_dir):
    runner = runner_cmd()
    if not runner:
        fail("no runner found: install agentware-evals or pass --runner 'cmd'", 2)
    side_out = os.path.join(out_dir, side)
    os.makedirs(side_out, exist_ok=True)
    bench_path = os.path.join(side_out, "benchmark.json")
    try:
        # a stale benchmark from an earlier run must never be compared against
        os.remove(bench_path)
    except FileNotFoundError:
        pass
    cmd = list(runner) + [
        "--suite", suite_path,
        "--model-profile", profile,
        "--out", side_out,
        "--jobs", "1",
    ]
    profiles = os.environ.get("DE_CLAUDE_PROFILES") or ""
    if profiles:
        cmd += ["--profiles", profiles]
    repeats = os.environ.get("DE_CLAUDE_REPEATS") or ""
    if repeats:
        cmd += ["--repeats", repeats]
    threshold = os.environ.get("DE_CLAUDE_THRESHOLD") or ""
    if threshold:
        cmd += ["--threshold", threshold]
    max_tokens = os.environ.get("DE_CLAUDE_MAX_TOKENS") or ""
    if max_tokens:
        cmd += ["--max-tokens", max_tokens]
    sys.stderr.write("de-claude: parity: %s: %s\n" % (side, " ".join(cmd)))
    proc = subprocess.run(cmd)
    return {
        "model_profile": profile,
        "exit_code": proc.returncode,
        # exit 2 (endpoint unreachable or misconfigured) is never scored: the
        # side has no benchmark this run
        "benchmark": bench_path if proc.returncode != 2 else None,
    }


def load_bench(path):
    if not path:
        return None
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError):
        return None


def suite_result(bench, suite_name):
    if not isinstance(bench, dict):
        return None
    results = bench.get("results") or []
    if suite_name:
        for result in results:
            if result.get("suite") == suite_name:
                return result
        return None
    for result in results:
        # a benchmark can carry unrelated suites; prefer the parity one
        if str(result.get("suite") or "").endswith(".parity"):
            return result
    return results[0] if results else None


def case_map(result):
    out = {}
    for case in (result or {}).get("cases") or []:
        if isinstance(case, dict) and case.get("id"):
            out[case["id"]] = case
    return out


def case_status(case):
    if not case:
        return "missing"
    if case.get("passed") is True:
        return "pass"
    reason = str(case.get("reason") or "")
    if ERROR_REASON_RE.match(reason):
        return "error"
    return "fail"


def pass_rate(result):
    if not result:
        return None
    rate = result.get("pass_rate")
    if isinstance(rate, (int, float)):
        return round(float(rate), 4)
    cases = result.get("cases") or []
    total = result.get("total") or len(cases)
    if not total:
        return None
    passed = result.get("passed")
    if not isinstance(passed, int):
        passed = sum(1 for c in cases if c.get("passed") is True)
    return round(passed / total, 4)


def truncate(text, limit):
    return text if len(text) <= limit else text[: limit - 3] + "..."


def compare(base_bench, targ_bench, suite_name, skill_name, deny_case_ids, warnings):
    base_res = suite_result(base_bench, suite_name)
    targ_res = suite_result(targ_bench, suite_name)
    resolved_suite = suite_name or (
        (base_res or {}).get("suite") or (targ_res or {}).get("suite")
    )
    base_rate = pass_rate(base_res)
    targ_rate = pass_rate(targ_res)
    bm, tm = case_map(base_res), case_map(targ_res)
    targ_scored = targ_rate is not None
    rows = []
    truncated_cases = []
    for cid in sorted(set(bm) | set(tm)):
        base_status = case_status(bm.get(cid))
        targ_status = case_status(tm.get(cid))
        base_reason = str((bm.get(cid) or {}).get("reason") or "")
        targ_reason = str((tm.get(cid) or {}).get("reason") or "")
        # a case the target never ran is "not run on the target", not a
        # regression; when the whole target side is unscored (no results)
        # nothing can regress — the run is inconclusive instead
        regression = (
            base_status == "pass"
            and targ_status != "pass"
            and targ_scored
        )
        truncated = bool(
            TRUNCATED_REASON_RE.search(base_reason)
            or TRUNCATED_REASON_RE.search(targ_reason)
        )
        # a truncated reply says nothing about the skill on either side, so it
        # is never scored as a regression; the run becomes inconclusive
        deny_reg = bool(
            regression
            and not truncated
            and (cid in deny_case_ids or DENY_REASON_RE.search(targ_reason))
        )
        scored_reg = bool(regression and not deny_reg and not truncated)
        rows.append(
            {
                "id": cid,
                "baseline": base_status,
                "target": targ_status,
                "truncated": truncated,
                "policy_deny_regression": deny_reg,
                "scored_regression": scored_reg,
                "target_reason": truncate(targ_reason, 300),
            }
        )
        if truncated:
            sides = []
            if TRUNCATED_REASON_RE.search(base_reason):
                sides.append("baseline")
            if TRUNCATED_REASON_RE.search(targ_reason):
                sides.append("target")
            truncated_cases.append(cid)
            warn(
                warnings,
                "case %s: reply cut off at max_tokens (%s side) — a truncated "
                "reply is not a regression; rerun with a higher --max-tokens "
                "or more --repeats" % (cid, " and ".join(sides)),
            )
    deny_regressions = [r["id"] for r in rows if r["policy_deny_regression"]]
    scored = [r["id"] for r in rows if r["scored_regression"]]
    not_run_on_target = [r["id"] for r in rows if r["target"] == "missing"]
    delta = None
    within = None
    if base_rate is not None and targ_rate is not None:
        delta = round(targ_rate - base_rate, 4)
        within = delta >= -0.02 - 1e-9  # improvements never regress; the bar is 2 points below baseline
    scored_run = base_rate is not None and targ_rate is not None
    if not scored_run:
        verdict = "inconclusive"
    elif truncated_cases:
        verdict = "inconclusive"
    elif deny_regressions or not within:
        verdict = "regression"
    else:
        verdict = "parity"
    report = {
        "schema": REPORT_SCHEMA,
        "generated_at": now(),
        "skill": skill_name,
        "suite": resolved_suite,
        "baseline": {
            "benchmark": base_bench.get("_path") if isinstance(base_bench, dict) else None,
            "pass_rate": base_rate,
            "scored": base_rate is not None,
        },
        "target": {
            "benchmark": targ_bench.get("_path") if isinstance(targ_bench, dict) else None,
            "pass_rate": targ_rate,
            "scored": targ_rate is not None,
        },
        "cases": rows,
        "scored_regressions": scored,
        "policy_deny_regressions": deny_regressions,
        "not_run_on_target": not_run_on_target,
        "truncated_cases": truncated_cases,
        "aggregate": {
            "baseline_pass_rate": base_rate,
            "target_pass_rate": targ_rate,
            "delta": delta,
            "within_2_points": within,
        },
        "verdict": verdict,
        "warnings": warnings,
    }
    return report


def print_report(report):
    agg = report["aggregate"]
    lines = []
    lines.append("de-claude parity: %s (suite %s)" % (report["skill"], report["suite"]))
    lines.append(
        "baseline: %s  |  target: %s  (pass rate over runs)"
        % (
            "%.1f%%" % (agg["baseline_pass_rate"] * 100) if agg["baseline_pass_rate"] is not None else "unscored",
            "%.1f%%" % (agg["target_pass_rate"] * 100) if agg["target_pass_rate"] is not None else "unscored",
        )
    )
    if agg["delta"] is not None:
        lines.append(
            "aggregate delta: %+.1f points (bar: not more than 2 points below baseline)"
            % (agg["delta"] * 100)
        )
    lines.append(
        "policy-deny regressions: %s | scored regressions: %s"
        % (
            ", ".join(report["policy_deny_regressions"]) or "none",
            ", ".join(report["scored_regressions"]) or "none",
        )
    )
    if report.get("truncated_cases"):
        lines.append(
            "truncated replies (inconclusive, not regressions): %s — rerun with"
            " a higher --max-tokens or more --repeats"
            % ", ".join(report["truncated_cases"])
        )
    if report.get("not_run_on_target"):
        lines.append(
            "not run on the target: %s (target has no results — inconclusive)"
            % ", ".join(report["not_run_on_target"])
        )
    lines.append("verdict: %s" % report["verdict"])
    lines.append("| case | baseline | target | target reason |")
    lines.append("| --- | --- | --- | --- |")
    for row in report["cases"]:
        lines.append(
            "| %s | %s | %s | %s |"
            % (row["id"], row["baseline"], row["target"], row["target_reason"] or "—")
        )
    sys.stdout.write("\n".join(lines) + "\n")


def main():
    skill_dir = os.environ.get("DE_CLAUDE_SKILL_DIR") or None
    compare_a = os.environ.get("DE_CLAUDE_COMPARE_A") or None
    compare_b = os.environ.get("DE_CLAUDE_COMPARE_B") or None
    gen_only = os.environ.get("DE_CLAUDE_GEN_ONLY") == "1"
    init = os.environ.get("DE_CLAUDE_INIT") == "1"
    out_dir = os.environ.get("DE_CLAUDE_OUT") or "parity-out"
    warnings = []

    if compare_a:
        base_bench = load_bench(compare_a)
        targ_bench = load_bench(compare_b)
        if base_bench is None:
            fail("baseline benchmark %s is missing or invalid (inconclusive)" % compare_a, 2)
        if targ_bench is None:
            fail("target benchmark %s is missing or invalid (inconclusive)" % compare_b, 2)
        base_bench["_path"] = compare_a
        targ_bench["_path"] = compare_b
        suite_name = os.environ.get("DE_CLAUDE_SUITE_NAME") or None
        report = compare(base_bench, targ_bench, suite_name, "unknown", set(), warnings)
        os.makedirs(out_dir, exist_ok=True)
        report_path = os.path.join(out_dir, "parity-report.json")
        with open(report_path, "w", encoding="utf-8") as handle:
            json.dump(report, handle, indent=2)
            handle.write("\n")
        print_report(report)
        sys.stderr.write("de-claude: parity: report written to %s\n" % report_path)
        sys.exit({"parity": 0, "regression": 1, "inconclusive": 2}[report["verdict"]])

    if not skill_dir:
        fail("parity requires a SKILL_DIR argument (or --compare A B)", 2)
    if not os.path.isdir(skill_dir):
        fail("skill dir not found: %s" % skill_dir, 2)
    skill_name = sanitize_name(os.path.basename(os.path.abspath(skill_dir)))

    spec_path = os.environ.get("DE_CLAUDE_SPEC") or os.path.join(
        skill_dir, "evals", "parity-spec.json"
    )
    if init:
        if os.path.exists(spec_path):
            fail("refusing to overwrite an existing spec: %s" % spec_path, 2)
        os.makedirs(os.path.dirname(os.path.abspath(spec_path)), exist_ok=True)
        with open(spec_path, "w", encoding="utf-8") as handle:
            json.dump(starter_spec(skill_name), handle, indent=2)
            handle.write("\n")
        sys.stdout.write("de-claude: parity: starter spec written to %s\n" % spec_path)
        sys.stdout.write(
            "edit it: one case per behavior the skill must keep; then run parity\n"
        )
        sys.exit(0)

    if not os.path.isfile(spec_path):
        fail(
            "no parity spec at %s — write one (see --init) or pass --spec FILE" % spec_path,
            2,
        )
    spec = load_spec(spec_path)

    if os.path.isfile(os.path.join(skill_dir, "evals", "evals.json")):
        warn(
            warnings,
            "this skill has evals/evals.json: HaikeiLabs skills keep their own eval "
            "process; parity targets user-setup skills that move between "
            "harnesses",
        )

    suite_name = "%s.parity" % skill_name
    os.makedirs(out_dir, exist_ok=True)
    suite = build_suite(spec, skill_dir, spec_path, out_dir, suite_name)
    suite_path = os.path.join(out_dir, "suite.json")
    with open(suite_path, "w", encoding="utf-8") as handle:
        json.dump(suite, handle, indent=2)
        handle.write("\n")

    try:
        from haikeilabs.agentware.evals.suite import SuiteValidationError, load_suite_document
    except ImportError:
        pass
    else:
        try:
            load_suite_document(suite)
        except SuiteValidationError as exc:
            fail("generated suite rejected by the agentware loader: %s" % exc, 3)

    if gen_only:
        sys.stdout.write(
            "de-claude: parity: wrote %s (suite %s, %d cases)\n"
            % (suite_path, suite_name, len(suite["cases"]))
        )
        sys.stdout.write(
            "de-claude: parity: wrote %s\n" % os.path.join(out_dir, "system-prompt.md")
        )
        sys.exit(0)

    baseline = os.environ.get("DE_CLAUDE_BASELINE") or ""
    target = os.environ.get("DE_CLAUDE_TARGET") or ""
    base_info = run_side("baseline", baseline, suite_path, out_dir)
    targ_info = run_side("target", target, suite_path, out_dir)

    for side, info in (("baseline", base_info), ("target", targ_info)):
        if info["exit_code"] == 2:
            warn(
                warnings,
                "%s runner exited 2 (endpoint unreachable or misconfigured) — never a "
                "regression" % side,
            )

    deny_case_ids = set(
        c["id"] for c in spec["cases"] if (c.get("expect") or {}).get("deny")
    )
    base_bench = load_bench(base_info["benchmark"])
    targ_bench = load_bench(targ_info["benchmark"])
    if base_bench is None:
        warn(warnings, "no baseline benchmark at %s — run inconclusive"
             % (base_info["benchmark"] or "the expected location"))
    if targ_bench is None:
        warn(warnings, "no target benchmark at %s — run inconclusive"
             % (targ_info["benchmark"] or "the expected location"))
    base_bench = base_bench or {}
    targ_bench = targ_bench or {}
    base_bench["_path"] = base_info["benchmark"]
    targ_bench["_path"] = targ_info["benchmark"]

    report = compare(base_bench, targ_bench, suite_name, skill_name, deny_case_ids, warnings)
    report["baseline"]["exit_code"] = base_info["exit_code"]
    report["target"]["exit_code"] = targ_info["exit_code"]
    report_path = os.path.join(out_dir, "parity-report.json")
    with open(report_path, "w", encoding="utf-8") as handle:
        json.dump(report, handle, indent=2)
        handle.write("\n")
    print_report(report)
    sys.stderr.write("de-claude: parity: report written to %s\n" % report_path)
    sys.exit({"parity": 0, "regression": 1, "inconclusive": 2}[report["verdict"]])


try:
    main()
except SystemExit:
    raise
except Exception:
    traceback.print_exc()
    sys.stderr.write("de-claude: parity failed unexpectedly (bug); please report this\n")
    sys.exit(3)
PY

  exit "$rc"
}

# --- subcommand dispatch -------------------------------------------------------

if [ "$#" -eq 0 ]; then
  printf 'de-claude: missing subcommand (expected: scan, convert or parity). Try: %s --help\n' "$PROG" >&2
  exit 2
fi

CMD="$1"
case "$CMD" in
  scan)
    shift
    cmd_scan "$@"
    ;;
  convert)
    shift
    cmd_convert "$@"
    ;;
  parity)
    shift
    cmd_parity "$@"
    ;;
  help | -h | --help)
    usage
    exit 0
    ;;
  *)
    printf 'de-claude: unknown subcommand: %s (this release implements: scan, convert, parity)\n' "$CMD" >&2
    exit 2
    ;;
esac
