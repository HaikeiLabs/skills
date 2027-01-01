#!/usr/bin/env bash
#
# de-claude.sh — inventory an existing Claude setup (Claude Code / Claude Desktop).
#
# Layer 1 of the de-claude skill: the `scan` subcommand only. Scan is
# READ-ONLY: it reads Claude config files and prints one JSON inventory on
# stdout. It creates, moves and deletes nothing, so it is safe to run
# against any config state.
#
# Usage:
#   de-claude.sh scan [REPO_PATH]   # inventory; REPO_PATH adds repo-scope files
#                                   # (.mcp.json, CLAUDE.md, CLAUDE.local.md)
#   de-claude.sh help | --help      # usage
#
# Exit codes:
#   0  inventory produced (stdout: JSON only; warnings go to stderr)
#   1  no Claude configuration found at all (stderr message)
#   2  usage or environment error (stderr message)
#
# JSON parsing uses python3 (preinstalled on macOS and most Linux distros).
# MCP server `env` and `headers` values are redacted to null in the output:
# scan output is meant to be shared, and those values often hold secrets.
set -euo pipefail

PROG="de-claude.sh"
SCHEMA="de-claude.scan/v1"

usage() {
  cat <<'USAGE'
Usage: de-claude.sh scan [REPO_PATH]

Inventory an existing Claude setup (Claude Code and Claude Desktop) as one
JSON document on stdout. Scan is read-only and redacts MCP env/header values.

  REPO_PATH   optional repo directory; adds repo-scope inputs:
              .mcp.json, CLAUDE.md and CLAUDE.local.md

Exit codes:
  0  inventory produced
  1  no Claude configuration found at all
  2  usage or environment error
USAGE
}

die() {
  printf 'de-claude: %s\n' "$1" >&2
  exit "${2:-2}"
}

# --- subcommand dispatch ----------------------------------------------------

if [ "$#" -eq 0 ]; then
  printf 'de-claude: missing subcommand (expected: scan). Try: %s --help\n' "$PROG" >&2
  exit 2
fi

CMD="$1"
case "$CMD" in
  scan)
    shift
    ;;
  help | -h | --help)
    usage
    exit 0
    ;;
  *)
    printf 'de-claude: unknown subcommand: %s (this release implements only: scan)\n' "$CMD" >&2
    exit 2
    ;;
esac

REPO=""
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
  die "python3 is required for JSON parsing but was not found on PATH"

if [ -n "$REPO" ]; then
  REPO=$(cd "$REPO" && pwd)
fi

# --- scan (python does the JSON parsing; bash owns exit codes) --------------

rc=0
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
