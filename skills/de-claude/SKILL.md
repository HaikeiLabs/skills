---
name: de-claude
description: "Migrate a Claude setup (Claude Code or Claude Desktop) to a Kei-governed harness: Codex, OpenCode, Cursor CLI, or Pi. Covers inventorying the existing Claude config (settings.json permissions, mcpServers, CLAUDE.md memory, skills, plugins), mapping each piece onto Kei policy rows, connectors and per-harness config, and verifying the result. Use when someone is moving off Claude to another harness, switching harnesses under Kei, converting Claude permissions, MCP servers, memory or skills into Kei policies and connectors, or asking what a Claude setup would look like under Kei. Claude models stay available through Kei model profiles; this skill moves the harness, not the model."
---

# de-claude

Move a person's agent setup off the Claude harness (Claude Code, Claude
Desktop) onto a Kei-governed harness — Codex, OpenCode, Cursor CLI, or Pi —
without losing permissions, MCP servers, memory, or skills. Permissions
become Kei policies: one source of truth, synced into whichever native
permission format each harness renders (no parallel native
permission lists). Models are not part of the move: a Kei model profile
routes the model, and Claude models remain selectable through it — a
harness move, not a model exile.

## Prerequisites

- The **kei CLI** is installed and signed in (`kei login`). Policy and
  connector creation, the harness sync and the model-profile assignment all
  run through it.
- **Python 3** (`python3`) is on PATH — `scan`, `convert` and `parity`
  parse and emit JSON with it. Preinstalled on macOS and most Linux
  distributions; otherwise install Python 3 and retry.
- The **Haikei skills** are installed, including the `haikei` router skill
  and this skill. From the repository README's recommended install command:

  ```sh
  npx skills add HaikeiLabs/skills --skill haikei --skill de-claude -a <agent> -y
  ```

  Replace `<agent>` with your harness ID: `claude-code`, `codex`,
  `cursor`, `opencode`, or `pi`.

  Run it from your **home folder** (`cd ~` first): `npx skills add`
  installs into `./.agents/skills` of the current directory — from home
  that is the shared `~/.agents/skills`, which Codex, OpenCode and Pi
  read (per `references/mappings.md` §4).

What works without the kei CLI: `scan` (read-only inventory) and
`convert` in plan mode (the plan is JSON output; it calls nothing). The
kei CLI is required for `convert --write --policies` and
`convert --write --connectors`; `--write --memory` and `--skills` only
copy files. `parity` needs an agentware-evals runner, not the kei CLI.

## The migration flow

| Step | What happens | How |
|---|---|---|
| 1. Scan | Inventory the Claude setup: permission rules, MCP servers, memory files, skills, plugins | `scripts/de-claude.sh scan` |
| 2. Review | Walk the inventory against the mapping tables; collect review items for anything without an equivalent | `references/mappings.md` |
| 3. Convert | Turn the scan into a migration plan; create kei policy rows and connectors, write `AGENTS.md` memory, install skills with `--write`; then `kei harness sync` | `scripts/de-claude.sh convert` (plan-only by default) and the tables in `references/mappings.md` |
| 4. Verify | Deny rows enforced, connectors approved, eval parity for user-authored skills | the verify checklist in `references/mappings.md`; `scripts/de-claude.sh parity` |

The script ships three commands:

- **`scan`** — read-only inventory of the Claude setup, one JSON document
  on stdout (`de-claude.scan/v1`).
- **`convert`** — turns a scan document into a migration plan
  (`de-claude.plan/v1`): kei policy rows, connectors, memory and skill
  actions, plus review items for anything the plan refuses to decide
  (report, never drop). Plan mode is read-only. `--write` executes the
  plan and needs at least one area flag: `--policies`, `--connectors`,
  `--memory` or `--skills`.
- **`parity`** — eval parity for a user-authored skill that moved
  harnesses: builds a deterministic eval suite from the skill's parity
  spec, runs it with agentware-evals against the baseline and target
  model profiles, and compares per case — a policy-deny case regressing
  is always a regression; otherwise the aggregate pass rate is the bar;
  a reply cut off at `max_tokens` is inconclusive, not a regression, and
  so is a target side with no results (its cases are "not run on the
  target").

`references/mappings.md` is the reference for what each inventoried item
becomes; §7 documents the plan schema, §8 the parity verdict rules.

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
bash skills/de-claude/tests/run-tests.sh                # scan/convert/parity script test suite
bash -n skills/de-claude/scripts/de-claude.sh           # script syntax
shellcheck skills/de-claude/scripts/de-claude.sh        # script lint (when installed)
```

The test suite builds its fixtures under a temp `HOME`, so it never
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
- Convert is **plan-only by default** and writes nothing. `--write` touches
  only the areas you flag, is idempotent (existing identical targets are
  skipped), never prompts, and never overwrites a memory file with
  different content — that stays a review item for the person. The evals
  in `evals/evals.json` check the guidance in this skill (deterministic
  string/regex checks, no LLM grader); the scan, convert and parity
  script surface is covered by `tests/run-tests.sh`.
- Kei-governed MCP connectors cover remote servers only; local `stdio`
  servers are reported as review items, not converted.
