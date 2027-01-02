# de-claude mapping tables

How each piece of a Claude setup (Claude Code, Claude Desktop) maps onto the
Kei-governed harnesses — Codex, OpenCode, Cursor CLI, and Pi. `scan`
inventories the Claude side; these tables say what each inventoried item
becomes. `scripts/de-claude.sh convert` implements them as code
(`de-claude.plan/v1`) — read the tables as the reference for the mapping
and for the review items the converter reports.

How to read this file:

- **Source of truth wins.** Kei commands and flags here mirror the repo's
  skills (`../kei-harness-policy/SKILL.md`, `../kei-cli/SKILL.md`,
  `../kei-mcp-connectors/SKILL.md`, `../kei-harness-setup/SKILL.md`,
  `../kei-pi-setup/SKILL.md`, `../kei-model-profiles/SKILL.md`). Run
  `kei help` on the installed binary first; if a flag differs, the binary
  wins and this table needs updating.
- **`TODO(verify)`** marks a Claude-side or harness-side path or format that
  could not be confirmed against a checked-in source when this table was
  written. Verify it before relying on it; never guess past it.
- **Report, never drop.** An entry that has no Kei equivalent is surfaced to
  the user as a review item, never silently skipped.

Claude-side file shapes below were confirmed by inspecting live configs:
`~/.claude/settings.json` (`permissions.allow`, `permissions.deny`,
`enabledPlugins`, plus other keys), `~/.claude.json` (top-level `mcpServers`,
`projects.<path>` with `mcpServers`, `enabledMcpjsonServers`,
`disabledMcpjsonServers`, `allowedTools`), `~/.claude/plugins/config.json`
(`repositories` map), `~/.claude/plugins/known_marketplaces.json`,
`~/.claude/CLAUDE.md`, and Claude Desktop's `claude_desktop_config.json`
(`mcpServers`). Scan emits all of these (see [§6](#6-scan-output-schema-de-claudescanv1)).

---

## 1. Permissions: `settings.json` rules → kei policy rows

Kei policy is the single permission layer after migration: zero native
permission duplication in the target harness. Two layers exist
(`../kei-harness-policy/SKILL.md`):

1. **Tool-call policies** — decided at run time by kei-proxy
   (`tool:<name>` targets).
2. **Harness command policies** — synced into each harness's native
   permission config by `kei harness sync` (`shell:`, `skill:`, `path:`
   targets).

Claude's `permissions.allow` / `permissions.deny` in
`~/.claude/settings.json` are the layer-2 source. Each entry becomes a kei
policy row targeting the user's group:

```sh
kei policy create --workspace WS --group GROUP --allow shell:git status
kei policy create --workspace WS --group GROUP --deny shell:rm
kei policy test shell:git status --workspace WS --as group:GROUP   # verify before sync
kei harness sync           # dry-run first; backs up native config (kei 0.1.7+)
```

Conversion table (Claude rule forms as observed in real `settings.json`
files; the exact Claude grammar is Anthropic-documented — `TODO(verify)`
against the Claude Code docs before writing converters):

| Claude entry | kei policy row | Notes |
|---|---|---|
| `Bash(git status)` | `shell:git status` | kei `shell:` matches an argv prefix: `shell:git status` permits `git status --short` too. A Claude exact-match rule becomes slightly broader — flag for review. |
| `Bash(npm run test:*)` | `shell:npm run test` | The `:*` wildcard ≈ kei's "begins `<prefix>` " match. Only the words before `:*` carry over. |
| `Bash(git)` | `shell:git` | Permits all `git ...` subcommands. |
| `Bash(rm -rf:*)` (deny) | `--deny shell:rm -rf` | Deny wins over allow; test with `kei policy test`. |
| `Read(./.env)` / `Edit(path)` (deny) | `--deny path:./.env` | `path:` renders natively on OpenCode only — Claude Code, Codex and Cursor do not render `path:` policies, so the deny is not enforced natively there (`../kei-harness-policy/SKILL.md`). |
| `Skill(name)` | `skill:name` | Claude Code and OpenCode render `skill:`; **Cursor fails closed** when its scope contains `skill:` — Cursor users must be in a Cursor-renderable policy group (`../kei-harness-setup/SKILL.md`). |
| `mcp__<server>__<tool>` | `tool:<tool>` on the connector | Applies once `<server>` is a kei connector (§2). Tool-call policies are decided by kei-proxy at run time, not rendered into the harness. |
| `WebFetch(domain:example.com)` | no direct equivalent — review item | Harness command policies have no web-domain target scheme. Report it; the closest fallback is the target harness's own native permission token (Cursor renders `WebFetch(domain)`). |
| `Bash(*foo*)`, mid-word wildcards | no equivalent — review item | kei `shell:` matches at word boundaries only. Report, never approximate. |

Anti-patterns to carry over from `../kei-harness-policy/SKILL.md`:

- **No catch-all `shell:*` deny** — it kills every Bash call for everyone.
- **Deny wins**: a `--deny` row beats every `--allow` row for the same
  target.
- Bindings only wire resources; `kei policy create` needs an explicit
  `--group` (or `autogroup:member` / `autogroup:admin` as the policy source).

Sequence that keeps D1 honest:

1. Create the kei rows from the table above.
2. `kei policy test` each deny row (and a sample of allows) as the group.
3. `kei harness sync` on each target harness (dry-run first; it backs up the
   native config it edits).
4. Delete the Claude-native `permissions` block from the target harness's
   config only after Kei is the sole source — the "Making Kei the only
   source" section of `../kei-harness-policy/SKILL.md`.
5. Remove the rows from `~/.claude/settings.json` last, when the Claude
   harness itself is retired.

## 2. MCP servers → kei connectors

Sources scan inventories, each labeled with an `origin`:

| Origin | Claude source | Scope |
|---|---|---|
| `user-global` | `~/.claude.json` → `mcpServers` | every Claude session for the user |
| `project-local:<path>` | `~/.claude.json` → `projects.<path>.mcpServers` | one project |
| `repo:<path>/.mcp.json` | `.mcp.json` at a repo root | shared with the repo; per-project enable/disable state lives in `enabledMcpjsonServers` / `disabledMcpjsonServers` |
| `desktop` | `claude_desktop_config.json` → `mcpServers` | Claude Desktop only |

Transport decides the migration path (scan reports `stdio`, `http`, `sse`
or `unknown`):

| Transport | Kei path | Why |
|---|---|---|
| `http` / `sse` (remote) | kei MCP connector | "An MCP connector is a remote MCP server (streamable HTTP or SSE, never stdio)" — `../kei-cli/references/mcp-connectors.md`. |
| `stdio` (local command) | **cannot become a connector** — report, never drop | Kei connectors govern remote MCP only. Keep the server in the target harness's own MCP config (Pi: the agent dir's `mcp.json` or the repo's `.pi/mcp.json`, per the Pi docs' configuration page; Codex/OpenCode/Cursor paths `TODO(verify)`), and/or re-expose it later behind a governed tool adapter (`../kei-tool-adapters/SKILL.md`). |
| `unknown` | review item | Scan could not classify the config; inspect it by hand. |

Remote MCP server → connector (kei 0.1.32+; workspace is the workspace
**name**, not a UUID — `../kei-mcp-connectors/SKILL.md`):

```sh
kei connectors create --workspace WS --template custom_mcp --kind mcp \
  --label "Linear (work)" --slug linear --mcp-url https://mcp.linear.app/mcp
kei connectors connect <connector-id> --workspace WS    # each user connects their own account
kei connectors manifests list <connector-id> --workspace WS
kei connectors manifests approve <manifest-id> --workspace WS
kei harness sync                                        # point the harnesses at the connector
```

Notes:

- `--slug` must match `^[a-z][a-z0-9_]{1,47}$` and cannot change later; the
  create command prints it.
- `--mcp-url` must be `https`. `--expected-issuer` pins the OAuth
  authorization server when the server publishes one.
- Tools fail closed until the manifest is approved; approve, then sync.
- Hosted provider MCP endpoints sometimes have a catalog template instead —
  `kei connectors create --provider PROVIDER --name NAME --workspace WS`
  (`--account-model per_user` is the OAuth default; `../kei-cli/SKILL.md`,
  `../deploy-agents/SKILL.md`).
- `env` and `headers` values in Claude MCP configs often hold API keys.
  Scan redacts them (`null`) and so does this table: credentials belong in
  the Kei credential store / kei-proxy credential sync
  (`../kei-runtime-setup/SKILL.md`), never re-typed into a harness config.

## 3. Memory: CLAUDE.md → AGENTS.md and per-harness rules

Claude memory sources scan inventories under `memory`:

| Claude source | Scope |
|---|---|
| `~/.claude/CLAUDE.md` | user memory, all projects |
| `<repo>/CLAUDE.md` | project memory, checked in |
| `<repo>/CLAUDE.local.md` | project memory, personal (`TODO(verify)`: current Claude Code form) |
| Claude Desktop on-disk memory | none found on disk beyond the config file; the Desktop `memory/` dir scan checks for was absent. `TODO(verify)` whether Desktop exposes a documented on-disk memory file. |

Targets, in preference order (preserve content, dedupe
overlap, one shared file where possible):

| Target harness | Where memory lives | Status |
|---|---|---|
| Pi | `AGENTS.md` at the repo root and in parent directories; agent-dir `AGENTS.md` (default `~/.pi/agent/AGENTS.md`); `AGENTS.override.md` beats `AGENTS.md` at the same level | verified against the Pi docs' configuration page |
| Codex | `AGENTS.md` at the repo root; global memory file under the Codex home (`TODO(verify)` exact path) | repo-root form is the ecosystem default |
| OpenCode | `AGENTS.md` at the repo root; global under the OpenCode config dir (`TODO(verify)` exact path) | repo-root form is the ecosystem default |
| Cursor | `.cursor/rules/*.mdc` project rules; global rules in the Cursor config dir (`TODO(verify)` exact path) | `TODO(verify)` rule-file format |

Conversion rules:

- Repo `CLAUDE.md` → repo `AGENTS.md` (rename, keep content; drop
  Claude-specific instructions). If the repo already has an `AGENTS.md`,
  merge instead of overwrite and flag the overlap for review.
- User `~/.claude/CLAUDE.md` → the target harness's global memory file
  (agent-dir `AGENTS.md` for Pi). Keep it small: project-specific content
  belongs in the repo file.
- `CLAUDE.local.md` → the target harness's personal/ignored memory location
  (never commit it). If the harness has no equivalent, report it as a
  review item rather than folding personal notes into a shared file.

## 4. Skills and plugins → shared locations + harness sync

Scan inventories `~/.claude/skills/*` (name, `has_skill_md`) and the
plugins state (`~/.claude/plugins/config.json` → `repositories`,
`known_marketplaces.json`). Skill directories are portable — the same
`SKILL.md` layout every harness reads (`../kei-harness-setup/SKILL.md`):

| Harness | Project skill dir | User skill dir |
|---|---|---|
| Claude Code | `.claude/skills/` | `~/.claude/skills/` |
| Codex | `.agents/skills/` | `~/.agents/skills/` (older builds: `~/.codex/skills/`) |
| OpenCode | `.opencode/skills/` | `~/.agents/skills/` (compatibility) and `~/.config/opencode/skills/` |
| Pi | `.pi/skills/` | `~/.pi/agent/skills/` or the shared `~/.agents/skills/` |
| Cursor | — | `~/.cursor/skills/` |

Migration rules:

- **One copy, many harnesses.** Move user skills into `~/.agents/skills/`
  (serves Codex, OpenCode and Pi; OpenCode's skills docs list the shared
  dir as a global compatibility source alongside its native
  `~/.config/opencode/skills`, plus `~/.claude/skills`). Add per-harness
  links only where a harness cannot see the shared dir. Claude reads
  `~/.claude/skills/` — during a staged migration, link rather than move
  until Claude is retired. OpenCode precedence: `~/.config/opencode/skills`
  (and project `.opencode/skills/`) beats the shared dir, so a stale copy
  there shadows the migrated skill — clear it.
  Source: https://opencode.ai/docs/skills/ (Discovery and Precedence).
- **The Haikei plugin replaces itself.** The HaikeiLabs skills ship as a
  plugin with per-harness install paths (`../kei-harness-setup/SKILL.md`):
  Claude `/plugin marketplace add HaikeiLabs/skills`, Codex
  `codex plugin add HaikeiLabs/skills`, Cursor Remote Rule, clone+link for
  OpenCode, and for Pi `pi install git:github.com/HaikeiLabs/skills` plus
  the `kei-lime-pi` package (`../kei-pi-setup/SKILL.md`).
- **One command does most of it:** `kei connect claude-code|codex|opencode|pi|cursor`
  installs the skill set and wires the harness (`../kei-harness-setup/SKILL.md`).
- Claude plugin entries in `settings.json` → `enabledPlugins` (scan emits
  them as `settings.enabled_plugins`) map to the same plugin installed in
  the target harness; a plugin with no target-harness equivalent is a
  review item.

## 5. Harness config targets and kei-proxy wiring

Where each migrated piece lands, and how the new harness reaches Kei:

| | Claude Code (leaving) | Codex | OpenCode | Cursor CLI | Pi |
|---|---|---|---|---|---|
| Native config | `~/.claude/settings.json` | `~/.codex/config.toml` `TODO(verify)` | `opencode.json` | `~/.cursor/cli-config.json` | agent dir `~/.pi/agent` (`PI_CODING_AGENT_DIR`), `.pi/settings.json` |
| Command policies (synced) | `permissions.allow/deny` | `~/.codex/rules/kei.rules` (`prefix_rule`; Kei-owned file, `default.rules` untouched) | `permission.bash` (+ `OPENCODE_CONFIG_DIR`) | `permissions` with `Shell`/`Read`/`Write`/`WebFetch(domain)`/`Mcp` tokens; deny beats allow; fails closed on `skill:` | extension decides at call time; sync renders nothing |
| Policies render | `shell:`, `skill:` | `shell:` | `shell:`, `skill:`, `path:` | native tokens | `shell:` evaluated by the kei-lime-pi extension |
| Skills dir | `~/.claude/skills/` | `~/.agents/skills/` | `~/.agents/skills/` (compat) + `~/.config/opencode/skills/` (higher precedence) | `~/.cursor/skills/` | `~/.pi/agent/skills/` / `~/.agents/skills/` |
| Memory / rules | `~/.claude/CLAUDE.md` | `AGENTS.md` (global path `TODO(verify)`) | `AGENTS.md` (global path `TODO(verify)`) | `.cursor/rules/` `TODO(verify)` | `AGENTS.md` (agent dir + project + parents), `AGENTS.override.md` |
| MCP config | being migrated away | `TODO(verify)` | `TODO(verify)` | `TODO(verify)` | agent-dir `mcp.json`, repo `.pi/mcp.json` (verified) |

Runtime wiring — one chain per machine, from `../kei-harness-setup/SKILL.md`
and `../kei-runtime-setup/SKILL.md`:

```sh
kei login                                       # admin, once; a person approves in the browser
kei bot init --platform cli --name "my laptop"  # prints INSTALLATION_ID
<secret-manager read> | kei setup --control-plane-url https://app.haikeilabs.com
kei runtime bootstrap                           # runs the bundled kei-proxy to verify + heartbeat
kei bot bind --installation ID
```

Then per harness: `kei connect <harness>` (skills + kei-proxy wiring in one
step). Identity on protected calls comes from `KEI_PROXY_FRAMEWORK`
(`claude|codex|opencode|pi`) and `KEI_PROXY_INVOKING_SUBJECT` (the human);
kei-proxy listens on an owner-only Unix socket, `KEI_RUNTIME_SOCKET_PATH`
(macOS default under `$TMPDIR`, Linux `/run/kei-proxy/runtime.sock`).
Pi's adapter details: `../kei-pi-setup/SKILL.md`.

**Models are not part of the move**: a Kei model profile
assigned to the agent decides the model, and Claude models remain available
through it:

```sh
kei model-profiles assign PROFILE --workspace WS --agent AGENT_ID
kei-proxy model profile          # what the harness resolves at run time
```

Details and failure modes: `../kei-model-profiles/SKILL.md`.

## 6. Scan output schema (`de-claude.scan/v1`)

`scripts/de-claude.sh scan` prints one JSON document (stdout only; warnings
go to stderr and into `warnings`). Exit codes: `0` inventory, `1` no Claude
config found at all, `2` usage/environment error. Scan mutates nothing and
redacts MCP `env` / `headers` values to `null` (they often hold secrets;
`args` and `url` values are kept verbatim). This schema section is the
normative copy.

| Key | Shape | Notes |
|---|---|---|
| `schema` | string | constant `de-claude.scan/v1` |
| `generated_at` | string | UTC ISO-8601 |
| `home` / `repo` | string / string\|null | scanned home; repo arg if given |
| `settings` | object\|null | `~/.claude/settings.json`: `permissions.allow`, `permissions.deny` (entries verbatim), `enabled_plugins`, `other_keys` (top-level key names) |
| `claude_json` | object\|null | `~/.claude.json`: `mcp_servers` (redacted), `projects[]` (`path`, `mcp_servers`, `enabled_mcpjson_servers`, `disabled_mcpjson_servers`, `allowed_tools`), `projects_total`, `other_keys` |
| `mcp_servers` | object\|null | consolidated: `servers[]` (`name`, `origin`, `transport`, `config`), `counts.total`, `counts.by_transport` |
| `skills` | object\|null | `~/.claude/skills`: `skills[]` (`name`, `path`, `has_skill_md`), `other_entries` |
| `plugins` | object\|null | `installed_repos`, `known_marketplaces`, config paths |
| `memory` | object\|null | `user_claude_md`, `repo_claude_md`, `repo_claude_local_md` (`path`, `exists`, `bytes` or null), `desktop_memory_dir` |
| `desktop` | object\|null | Claude Desktop: `config_dir`, `config_path`, `config_exists`, `mcp_servers` (redacted), `config_other_keys` |
| `warnings` | array | malformed-JSON and read-error notes (also printed to stderr) |

Missing sources are explicit `null` (or empty containers when the root
exists but holds nothing) — never errors, never absent keys. A malformed
JSON file becomes `null` for its section plus a warning naming the file.
`mcp_servers.origins`: `user-global`, `project-local:<path>`,
`repo:<path>/.mcp.json`, `desktop`.

## 7. Migration plan schema (`de-claude.plan/v1`)

`scripts/de-claude.sh convert [SCAN_FILE|-]` turns a `de-claude.scan/v1`
document into one JSON plan on stdout (`--out FILE` writes it to a file
instead). Plan mode is read-only. Exit codes: `0` plan written, `1` the scan
document is missing/invalid/has the wrong schema (or a `--write` run
finished with failed actions), `2` usage or environment error.

Top-level keys in fixed order: `schema`, `generated_at`, `mode` (`plan` or
`write`), `scan` (the input document, verbatim — the plan is the audit
trail), `workspace`, `group`, `summary`, `notes`, `actions`, `review`,
`warnings` (`results` when `mode` is `write`).

- **`actions[]`** — decisions the converter made. Each action has `id`
  (`policy-allow-001`…), `area` (`policies`, `connectors`, `memory`,
  `skills`), `kind` (`policy_create`, `connector_create`, `memory_write`,
  `skill_install`), `source` (the scan location it came from), `target`,
  `value` (the payload), `command` (the exact kei/shell command `--write`
  runs, or the `cp` it performs) and `notes`.
- **`review[]`** — items the plan refuses to decide: catch-all shell rules,
  mid-word Bash wildcards, bare tool rules, web rules, `unknown`
  transports, stdio servers (report, never drop), credential-bearing
  remote servers (plan-only + per-user pointer), memory conflicts, skills
  without `SKILL.md`, plugins, `CLAUDE.local.md` and Desktop memory. Each
  has `id`, `area`, `source`, `reason`, `value`, `suggestion`.
- **`summary`** — action and review counts per area.
- **`notes[]`** — plan-level semantics: deny wins over allow; no catch-all
  `shell:*` deny; exact-match Bash rules broaden to `shell:` prefix
  matches; stdio servers are never dropped.

`--write` executes the plan and needs at least one area flag
(`--policies`, `--connectors`, `--memory`, `--skills`); untouched areas are
reported as `not_requested`. Policy and connector areas require
`--workspace NAME` and `--group NAME` and the `kei` CLI on PATH. Every
action is idempotent: an existing identical memory/skill target is
`skipped_existing`; a memory target with different content is never
overwritten — the plan turns it into a review item and no action runs (the
review carries the merge decision); a differing skill tree is
`skipped_conflict`; and a kei create that answers "already
exists" counts as `skipped_existing`, not a failure. The report (same
schema, `mode: write`, plus `results[]` with per-action
`executed`/`skipped_existing`/`skipped_conflict`/`not_requested`/`failed`)
exits `1` when any action failed, `0` otherwise. `--write` never prompts:
kei commands run with `--yes`.

## 8. Eval parity for user skills

A user-authored skill that moves from Claude to a Kei-governed harness must
keep working on the harness's model profile. `scripts/de-claude.sh parity
SKILL_DIR` proves it with deterministic evals — no LLM grader
(`../test-agents/SKILL.md` for the assertion vocabulary). It is the parity
lane only: HaikeiLabs skills keep their own `evals/evals.json` process;
parity warns when it sees one.

Flow:

1. **Spec** — `SKILL_DIR/evals/parity-spec.json`, schema
   `de-claude.parity-spec/v1`: `skill`, `repeats` (default 3), `tools`
   (declared tool names or defs), and `cases[]` with `id`, `prompt`,
   optional `allowed_tools`, and assertions under `expect` (`tool`, `args`,
   `required_arg_keys`, `forbidden_arg_keys`, `forbidden_tools`, `deny`)
   and `content` (`contains_all`, `contains_any`, `regex`,
   `not_contains`). A `deny` case requires `allowed_tools`; every
   `expect.tool` and `allowed_tools` entry must be declared in `tools`.
   `--init` writes a starter spec; `--spec FILE` points elsewhere.
2. **Suite** — the spec becomes an `agentware.eval-suite.v1` document
   (`<out>/suite.json`): one case per spec case, `context.allowed_tools`
   from the spec, `system-prompt.md` from the skill's `SKILL.md` with its
   frontmatter stripped (or the spec's `system_prompt_file`). The runner's
   schema requires every tools entry in the full OpenAI shape
   `{"type": "function", "function": {"name": ...}}` — plain names and
   `{"name": ...}` defs are normalized to that shape when the suite is
   built (a plain string copied verbatim fails runner validation with
   exit 2). Suite generation is deterministic: same spec and SKILL.md,
   byte-identical `suite.json`. `--gen-only` stops here.
3. **Run** — `agentware-evals --suite suite.json --model-profile PROFILE
   --out <out>/<side> --jobs 1` runs once per side (`--baseline`,
   `--target`), passing through `--profiles`, `--repeats`, `--threshold`,
   `--max-tokens`. The runner is a working `agentware-evals` on PATH (the
   lookup probes `--help`, so a broken install — for example a pyenv shim
   raising `ModuleNotFoundError` — falls through), else
   `uvx --from haikeilabs-agentware[evals] agentware-evals`, else
   `--runner CMD`.
4. **Compare** — per-case diff of the two `benchmark.json` files
   (`haikei.eval-benchmark.v1`): pass/fail/error/missing per case, with the
   target's failure reason. Written to `<out>/parity-report.json`
   (`de-claude.parity/v1`) and summarized on stdout.

Verdict rules (the point of the lane):

- **Policy-deny regressions fail closed.** A spec `deny` case that passed
  on baseline and fails on target — or any target failure whose reason says
  a call was denied / disallowed calls were not denied — is a hard
  regression, regardless of the aggregate.
- **The aggregate is the bar for everything else.** Per-case scored
  regressions are reported, but the verdict regresses only when the target
  suite's pass rate (runs, repeats averaged) drops more than **2 points**
  below baseline. At baseline or above (and anything within 2 points below)
  is parity — an improvement never regresses.
- **Exit 2 is never a regression.** The runner's exit 2 (endpoint
  unreachable or misconfigured) or a missing `benchmark.json` makes the run
  **inconclusive** — fix the endpoint and rerun; never read it as a target
  failure.
- **A truncated reply is inconclusive.** A case whose reason says the reply
  was cut off at `max_tokens` (`finish_reason == "length"`) says nothing
  about the skill on either side: it is excluded from regression scoring
  and the run is **inconclusive** with a warning to rerun with a higher
  `--max-tokens` or more `--repeats`.
- **A case the target never ran is not a regression.** When the target
  side has no results (unscored), the cases it is missing are reported as
  `not_run_on_target` and printed as "not run on the target" — the run
  stays **inconclusive**; fix the target endpoint and rerun.

Parity exit codes: `0` parity, `1` regression, `2` inconclusive or usage
error, `3` unexpected failure (bug).
