---
name: de-claude
description: "Migrate a Claude setup (Claude Code or Claude Desktop) to a Kei-governed harness: Codex, OpenCode, Cursor CLI, or Pi. Covers inventorying the existing Claude config (settings.json permissions, mcpServers, CLAUDE.md memory, skills, plugins), mapping each piece onto Kei policy rows, connectors and per-harness config, and verifying the result. Use when someone is moving off Claude to another harness, switching harnesses under Kei, converting Claude permissions, MCP servers, memory or skills into Kei policies and connectors, or asking what a Claude setup would look like under Kei. Claude models stay available through Kei model profiles; this skill moves the harness, not the model."
---

# de-claude

Move a person's agent setup off the Claude harness (Claude Code, Claude
Desktop) onto a Kei-governed harness — Codex, OpenCode, Cursor CLI, or Pi —
without losing permissions, MCP servers, memory, or skills. Permissions
become Kei policies: one source of truth, synced into whichever native
permission format each harness renders (plan decision D1: no parallel native
permission lists). Models are not part of the move: a Kei model profile
routes the model, and Claude models remain selectable through it (decision
D2 — this is a harness move, not a model exile).

## The migration flow

| Step | What happens | How |
|---|---|---|
| 1. Scan | Inventory the Claude setup: permission rules, MCP servers, memory files, skills, plugins | `scripts/de-claude.sh scan` |
| 2. Review | Walk the inventory against the mapping tables; collect review items for anything without an equivalent | `references/mappings.md` |
| 3. Convert | Create kei policy rows and connectors; write `AGENTS.md` and per-harness memory; install skills; `kei harness sync` | the tables and commands in `references/mappings.md` |
| 4. Verify | Deny rows enforced, connectors approved, eval parity for user-authored skills | the verify checklist in `references/mappings.md` |

This release ships **scan** and the mapping tables. Converters and the
verify/eval tooling arrive in later layers of plan P-0013; until then,
apply the mapping tables by hand with the kei commands shown in them.

## Scan

```sh
bash scripts/de-claude.sh scan                    # user-scope config only
bash scripts/de-claude.sh scan /path/to/repo      # adds .mcp.json, CLAUDE.md, CLAUDE.local.md
```

Scan reads (never writes):

- `~/.claude/settings.json` — `permissions.allow`, `permissions.deny`,
  `enabledPlugins`, plus the names of any other keys present
- `~/.claude.json` — top-level `mcpServers`, and per-project
  `mcpServers`, `enabledMcpjsonServers`, `disabledMcpjsonServers`,
  `allowedTools`
- a repo's `.mcp.json` when the repo path is given
- `~/.claude/skills/*` — each skill directory and whether it has a
  `SKILL.md`
- `~/.claude/plugins/` — installed repos and known marketplaces
- memory: `~/.claude/CLAUDE.md`, repo `CLAUDE.md` and `CLAUDE.local.md`,
  and the Claude Desktop config dir

Output: one JSON document on stdout, schema `de-claude.scan/v1` (see
[§6 of mappings.md](references/mappings.md)). Warnings go to stderr and
into the JSON's `warnings` array. Exit codes: `0` inventory produced, `1`
no Claude config found at all, `2` usage or environment error. Scan
mutates nothing and is safe against malformed config: a file it cannot
parse becomes an explicit `null` section plus a warning naming the file.
MCP `env` and `headers` values are redacted to `null` because they often
hold secrets — scan output is meant to be shared.

## Review and convert

`references/mappings.md` holds the conversion tables, one per migrated
surface:

1. **Permissions** — `settings.json` allow/deny rules → kei policy rows
   (`shell:`, `skill:`, `path:`, `tool:` targets; deny wins; no catch-all
   `shell:*` deny), then `kei harness sync` and removal of the native
   entries once Kei is the only source.
2. **MCP servers** — remote `http`/`sse` servers → `kei connectors create`
   (create, connect, approve the tool manifest, sync); local `stdio`
   servers cannot become connectors — they are reported, never silently
   dropped, and stay in the target harness's own MCP config.
3. **Memory** — `CLAUDE.md` files → `AGENTS.md` and per-harness rules
   files, with dedupe guidance.
4. **Skills and plugins** — one shared skill copy, per-harness install
   paths, `kei connect <harness>`.
5. **Harness config targets** — where each piece lands per harness and the
   kei-proxy runtime wiring chain.

Working rules while converting:

- Create policies against the user's group, test with
  `kei policy test <target> --workspace WS --as group:GROUP`, and sync
  per harness with a dry run first.
- Anything without a Kei equivalent (web-domain allows, mid-word
  wildcards, unclassifiable MCP configs) becomes an explicit review item
  for the person — never an approximation, never a silent skip.
- Workspace arguments take the workspace **name**, not a UUID.
- Run `kei help` on the installed binary first: the binary wins over any
  flag shown here.

## Adjacent skills

- `../kei-harness-policy/SKILL.md` — the two policy layers, `kei harness
  sync`, native-config rendering per harness
- `../kei-mcp-connectors/SKILL.md` — the end-to-end MCP connector flow
- `../kei-harness-setup/SKILL.md` — harness setup, skill locations,
  `kei connect`
- `../kei-pi-setup/SKILL.md` — the Pi adapter and its Bash policy behavior
- `../kei-model-profiles/SKILL.md` — model routing after the move
- `../kei-cli/SKILL.md` — kei command reference

## Validation commands

```sh
node scripts/verify-skills.mjs                          # frontmatter + required sections
node scripts/lint-frontmatter.mjs                       # frontmatter lint
node scripts/verify-evals.mjs                           # eval fixtures (evals/evals.json) schema
yamllint -c .yamllint.yml --no-warnings .               # yaml lint incl. SKILL.md frontmatter
bash skills/de-claude/tests/run-tests.sh                # scan script test suite (43 checks)
bash -n skills/de-claude/scripts/de-claude.sh           # script syntax
shellcheck skills/de-claude/scripts/de-claude.sh        # script lint (when installed)
```

The scan test suite builds its fixtures under a temp `HOME`, so it never
touches the real `~/.claude` directory.

## Realistic usage boundaries

- Scan is **read-only and decision-free**: it inventories and reports; it
  does not create policies, connectors, or files, and it does not decide
  what a rule should become — the mapping tables and the person do.
- Scan covers **one user's config on one machine** (macOS or Linux paths).
  Windows Claude Desktop paths and fleet-wide rollouts are out of scope;
  run it per person.
- Claude-side rule grammar (`Bash(...)`, `mcp__server__tool`, domain
  allows) is described as observed in real configs; confirm exact forms
  against the Claude Code docs before writing converters.
- This release does not write any config: the `convert` and `verify`
  steps run by hand through `references/mappings.md` until later layers of
  plan P-0013 land. The evals in `evals/evals.json` check the guidance in
  this skill (deterministic string/regex checks, no LLM grader); the scan
  script itself is covered by `tests/run-tests.sh`.
- Kei-governed MCP connectors cover remote servers only; local `stdio`
  servers are reported as review items, not converted.
