# Haikei Skills

A collection of [Agent Skills](https://agentskills.io/home) for building and
operating AI assistants with Haikei's Kei platform: the **Kei API** for
organization management, the **kei CLI** for customer-hosted bot runtimes, the
**agentware SDK** for policy and audit on agent tool calls, **kei-agents**
for agent definitions and tool schemas, and the **kei-setup-doctor** for
diagnosing and guiding Kei runtime installation across environments.

## Build an agent or harness

For a custom agent, typed tools, local model integration, or guardrails, install
the router and Agentware SDK guidance for Codex:

```sh
npx skills add HaikeiLabs/skills --skill haikei --skill agentware-sdk -a codex -y
```

Replace `codex` with `claude-code`, `cursor`, `opencode`, or `pi` for your
coding agent. Ask it, for example: “Help me build a local research agent with
typed tools and tests using Agentware.” Skills guide the assistant; they do not
install SDKs, configure Kei, or grant permissions. See the
[Agentware examples](https://github.com/HaikeiLabs/agentware#start-building).

## Source of truth

`HaikeiLabs/skills` is the single canonical repository for these skills
(decision D-001). There is no parallel skills repository: content that was
drafted elsewhere has been reconciled into this repo, and no other copy is
maintained.

The markdown in `skills/` is also the source the web app renders as
documentation at build time (decision D-015) — one source, so what a coding
agent loads as a skill and what a consultant reads as docs cannot drift.
Two consequences for contributors:

- Editing a `SKILL.md` is a documentation change. Do not fork these files into
  the web repo or any other repo.
- Screenshots belong in the docs layer, never in `skills/`.

## Installing

### Recommended: install with `npx skills`

Install the Haikei router skill together with the area skill you need. Replace
`<area-skill>` with a skill name from the table below, such as
`kei-harness-setup` or `kei-cli`:

```sh
npx skills add HaikeiLabs/skills --skill haikei --skill <area-skill> -a codex -y
```

Use the matching agent ID for your harness: `claude-code`, `codex`, `cursor`, `opencode`,
or `pi`. For example, Pi:

```sh
npx skills add HaikeiLabs/skills --skill haikei --skill kei-harness-setup -a pi -y
```

The `haikei` skill routes requests to the right product skill; always install it
alongside the area skill. Plugin marketplace and Pi package installation are
available as alternatives below.

### Copyable setup prompt

Paste this prompt into the coding agent you want to configure. It tells the
agent to fetch the repository and install the same portable skill folders for
the harness it is running in:

```text
Install the Haikei Agent Skills with `npx skills add HaikeiLabs/skills
--skill haikei --skill <area-skill> -a <agent> -y`. Always include the
`haikei` router skill and choose an area skill that fits the task. Supported
agent IDs include `claude-code`, `codex`, `opencode`, and `pi`. For Pi, you may
instead run `pi install git:github.com/HaikeiLabs/skills`.
Preserve existing skills, do not overwrite a same-named skill without asking,
and do not copy .git metadata. After installation, verify that all SKILL.md
files have name and description frontmatter and report the destination and
the installed skill names. Do not print secrets or modify project files
outside the selected skill directory.
```

Preserve existing skills, do not overwrite a same-named skill without asking,
and verify that the harness discovers the installed skill names.

### Claude Code

Install from the plugin marketplace:

```
/plugin marketplace add HaikeiLabs/skills
/plugin install haikei@haikei
```

### Codex

```
codex plugin marketplace add HaikeiLabs/skills
codex plugin add haikei@haikei
```

### opencode

Clone this repo and symlink or copy the skill folders into
`~/.config/opencode/skills/` (or the project's `.opencode/skills/`).

### Pi

Install this repository as a Pi package; Pi discovers its conventional
`skills/` directory:

```sh
pi install git:github.com/HaikeiLabs/skills
# For project-local settings instead of user settings:
pi install -l git:github.com/HaikeiLabs/skills
pi list
```

For Pi tool calls that Kei checks, install the separate adapter package too:
`pi install git:github.com/HaikeiLabs/kei-lime-pi`. See
[`kei-pi-setup`](skills/kei-pi-setup/SKILL.md) for runtime and policy
requirements. Skills and adapter packages are separate; installing either does
not grant policy permissions.

### Cursor

Add via **Settings > Rules > Add Rule > Remote Rule (GitHub)** with
`HaikeiLabs/skills`, or copy the skill folders into `~/.cursor/skills/`.

### Clone / Copy

Clone this repo and copy the skill folders into the appropriate directory for
your agent:

| Agent | Skill Directory | Docs |
|-------|-----------------|------|
| Claude Code | `~/.claude/skills/` | [docs](https://code.claude.com/docs/en/skills) |
| Cursor | `~/.cursor/skills/` | [docs](https://cursor.com/docs/context/skills) |
| opencode | `~/.config/opencode/skills/` | [docs](https://opencode.ai/docs/skills/) |
| Pi | `~/.pi/agent/skills/` or `~/.agents/skills/` | [docs](https://pi.dev/docs/latest/skills) |
| Codex | `~/.codex/skills/` | [docs](https://developers.openai.com/codex/skills/) |

## Skills

Skills are contextual and auto-loaded based on your conversation. When a request
matches a skill's trigger description, the agent loads and applies the relevant
skill.

| Skill | Useful for |
|-------|------------|
| [haikei](skills/haikei/SKILL.md) | Router: "what are you trying to build?" maps a need to the right Haikei product and the skill to load |
| [connector-operations](skills/connector-operations/SKILL.md) | Author connector operation contracts, fixtures, and capability manifests |
| [kei-cli](skills/kei-cli/SKILL.md) | The `kei` CLI (standalone `kei-cli` repo): `setup`, `runtime bootstrap`, `login`/`logout` (OIDC device flow, admin-only, org-bound), `upgrade`, and `bot init/credential/agents/status/bind/delete` for customer-hosted runtimes |
| [kei-mcp-connectors](skills/kei-mcp-connectors/SKILL.md) | Set up a remote MCP connector end to end: create and activate it, connect a user's OAuth account, trigger and approve the tool manifest, sync a harness, and troubleshoot setup failures |
| [kei-proxy](skills/kei-proxy/SKILL.md) | The `kei-proxy` runtime agents use at run time: `authorize` per tool call (exit codes, JSON, `KEI_PROXY_*` identity), credential release, `runtime bootstrap`/`heartbeat`, `collector`, `serve` — and how it differs from the `kei` admin CLI |
| [kei-runtime-setup](skills/kei-runtime-setup/SKILL.md) | Stand up a customer-hosted runtime end to end: login, installation, credential to secret manager, `KEI_RUNTIME_*` env, `kei-proxy runtime bootstrap`/`heartbeat`, bind, and a fail-closed check |
| [kei-model-profiles](skills/kei-model-profiles/SKILL.md) | Model profiles as Kei's model routing: assign a profile to an agent (console Agents page or `kei model-profiles assign`), resolve it at run time (`/v1/model-config`, `/v1/models`, `kei-proxy model profile`, Agentware `model_config`), what a profile change does mid-session, the failures, and what is only proposed (failover, spend watch) |
| [kei-credential-rotation](skills/kei-credential-rotation/SKILL.md) | Rotate or revoke a runtime installation credential (`kei bot credential --rotate`, immediate cutover) and the console-only agent-key rotation |
| [kei-directory-sync](skills/kei-directory-sync/SKILL.md) | Per-org Entra directory sync for customer admins: app roles → Kei groups, users created as org members, the sync app's Graph permissions and federated credential (no secret), `kei directory-sync get\|set\|enable\|disable\|report`, dry run first, and troubleshooting |
| [kei-openwebui](skills/kei-openwebui/SKILL.md) | Open WebUI with Kei policies, using the published `openwebui-kei` image: the `openwebui` installation, credential, model profile and `model:invoke` / `tool:<name>` permits, the image by digest and UID 10001, deployment-provided v4 tool manifest, generated-catalog fallback, installed implementations and boot sync, user linking, verification, and troubleshooting |
| [kei-audit-encryption](skills/kei-audit-encryption/SKILL.md) | Opt-in, customer-held age (X25519) encryption of audit tool-call arguments: `kei audit keys create\|list\|disable`, `kei audit decrypt`, the audit-encryption-keys AIP resource, the keyed `args_digest`, rotation (add-new-then-disable-old), and the escrow setting (off by default). `kei audit` ships in the next kei release |
| [kei-harness-setup](skills/kei-harness-setup/SKILL.md) | Connect Claude Code, Codex, OpenCode, or Cursor to Kei: install these skills, pair with a runtime, pass agent identity to `kei-proxy authorize`, prove denials |
| [kei-harness-policy](skills/kei-harness-policy/SKILL.md) | Kei policies for the commands coding agents run: import native allow/deny rules from Claude Code, Codex, or OpenCode with `kei policies import`, create and manage `shell:`/`skill:`/`path:` policies by group, and register and sync an agent with `kei harness add\|sync` |
| [kei-pi-setup](skills/kei-pi-setup/SKILL.md) | Install the Pi adapter and skills packages, recommend starter Pi policies before setup, use local `shell:` policies for Pi Bash, understand digest-only audit behavior, and verify fail-closed tool calls |
| [kei-api](skills/kei-api/SKILL.md) | The Kei HTTP API (`/api/v1/*`): organizations, workspaces, data connectors, groups, policies, users, invitations, agents, access levels, roles — where org management actually lives today |
| [kei-api-conventions](skills/kei-api-conventions/SKILL.md) | Resource-oriented (AIP-style) HTTP endpoint conventions from ADR-019: collection naming, `:verb` custom methods, pagination, the dual-write migration, and the `aipcheck` CI gate |
| [agentware-first-agent](skills/agentware-first-agent/SKILL.md) | Build your first agent with the open-source Agentware SDK, no Kei account: install, one typed tool, the agent loop, a local allow/deny policy with audit, and run it |
| [agentware-sdk](skills/agentware-sdk/SKILL.md) | The open-source agentware SDK: policy enforcement, audit records, and delegation for agent tool calls, in Go, Python, and TypeScript |
| [kei-agents](skills/kei-agents/SKILL.md) | Agent definitions, tool schemas, semantic mappings, and connector bindings Kei checks from the `kei-agents` package |
| [build-agents-agentware](skills/build-agents-agentware/SKILL.md) | Build an agent with Kei policies end to end with the open-source `kei-agents` package and the agentware SDK: compose it from a system prompt and rendered tools, wrap every tool call with AuditedToolClient and KeiProxyEvaluator so Kei decides and audits it, and shape tool arguments with the Lexicon/Pragmatics/Semantics rule |
| [test-agents](skills/test-agents/SKILL.md) | Test agents and skills with deterministic table-test evals: write an `agentware.eval-suite.v1` suite, run it with the agentware runner and `scripts/run-evals.mjs` on each model profile, and gate pull requests with the agent-evals CI workflow — no LLM grader |
| [kei-eval-ci](skills/kei-eval-ci/SKILL.md) | Run agent and skill evals in CI to catch regressions: a GitHub Actions workflow over a matrix of model profiles with a pass threshold, when to rerun (skill or prompt change, harness update, model switch), runner choices and secrets handling |
| [deploy-agents](skills/deploy-agents/SKILL.md) | Ship an agent with Kei policies: create the runtime installation, deliver its credential (`KEI_RUNTIME_TOKEN`) to a secret manager, run `kei-proxy` as an in-container daemon beside the agent, bind it, connect Claude Code, Codex, OpenCode, or a chat bot, control what it may do with tool-call and command policies, and add connectors whose OAuth is per user |
| [kei-setup-doctor](skills/kei-setup-doctor/SKILL.md) | A diagnosis *workflow* (not a CLI command — there is no `kei setup doctor`) for Kei runtime installations across local, AWS, Azure, or other customer environments |
| [kei-service-ops](skills/kei-service-ops/SKILL.md) | Operating Kei's own platform services from the operator's view (not tenant use): service-owned chart deploys (merge = deploy, ADR-031), helm/kubectl rollbacks, goose migrations on the private RDS, identity signing-key bootstrap/rotate/retire, KMS token re-encryption, east-west service-key auth, and KeiIdentity* alert response |
| [kei-ingress-security](skills/kei-ingress-security/SKILL.md) | A customer assistant's ingress boundary: fail-closed authentication, principal derivation, enrollment gates, pseudonymous audit, idempotency, and the governor pin — security invariants for the Teams/Bot Framework bot that must not be weakened |
| [kei-teams-ingress](skills/kei-teams-ingress/SKILL.md) | Microsoft Teams and Bot Framework integration: activity parsing, Connector JWT auth, SSO signin/tokenExchange, OAuthCards, mention/audience gate, reply routes, outbound Connector sends, and the Teams app manifest |
| [kei-tool-adapters](skills/kei-tool-adapters/SKILL.md) | Tool adapters and the governor tool-lane pattern: schema/client/guard/envelope/renderer/runtime stacks, GovernorClient proposals and stdio protocol, the typed tool-lane registry, and the agentware TS SDK tool formats |
| [kei-headless-evals](skills/kei-headless-evals/SKILL.md) | Headless, deterministic evaluation harnesses: EvalSuite/EvalCase/EvalTrace/EvalReport, ScriptedBackend, golden fixtures, the assistant CLI, and the agentware eval harnesses |
| [kei-openai-backends](skills/kei-openai-backends/SKILL.md) | OpenAI-compatible LLM backend integration: LLM_ENDPOINT/LLM_MODEL wiring, pydantic-ai OpenAIChatModel, agentware per-family tool formats and reasoning fields, and agentware eval model backends |
| [linear-connector](skills/linear-connector/SKILL.md) | Generated reference for the Linear connector tools Kei checks, permissions, request mappings, and credential flow |
| [github-connector](skills/github-connector/SKILL.md) | Generated reference for the GitHub connector tools Kei checks, permissions, request mappings, and credential flow |
| [discord-connector](skills/discord-connector/SKILL.md) | Generated reference for the Discord connector tools Kei checks, permissions, request mappings, and credential flow |
| [google-drive-connector](skills/google-drive-connector/SKILL.md) | Generated reference for the Google Drive connector tools Kei checks, permissions, request mappings, and credential flow |
| [grafana-connector](skills/grafana-connector/SKILL.md) | Generated reference for the Grafana connector tools Kei checks, permissions, request mappings, and credential flow |

## Templates

| Template | Use |
|----------|-----|
| [connector-skill](templates/connector-skill/TUTORIAL.md) | Fork this to create a new connector skill (a connector Kei checks). See the [tutorial](templates/connector-skill/TUTORIAL.md) for the full walkthrough from fork to published PR. |
| [connector-plugin](templates/connector-plugin/plugin.json) | Standalone plugin manifest for a connector skill published outside the monorepo. Fork the `plugin.json` alongside your skill folder. |

## What is deliberately absent

- **No CLI commands that do not exist.** The `kei` CLI — the standalone
  `kei-cli` repository, not `kei/cmd/kei` — has commands for setup and the
  local runtime (`login`, `setup`, `runtime`, `connect`, `harness`), for
  installations (`bot`), and for `workspaces`, `agents`, `groups`, `users`,
  `service-principals`, `policy`, `connectors`, and `invitations` (list and
  revoke only); `kei help` has the full list. There is no `org` command;
  organizations are created through the Kei API (see the `kei-api` skill).
  There is also no `bot install`, `bot deploy`, `bot destroy`, or `kei setup doctor`
  — the setup doctor is a skill workflow, not a subcommand. This repo never
  invents a command that is not in the CLI's usage string.
- **No absolute local paths.** Every reference is product-name- and
  repo-relative so the repo can be published as-is.
- **No public-PyPI install instructions.** `kei-agents` is distributed from the
  internal AWS CodeArtifact index; public PyPI and npm publication are deferred
  to a tracked ticket (decision D-008). Skills document the CodeArtifact path,
  and every documented command must actually work. Go is unaffected — the module
  proxy resolves `pedro-agentware` with no CodeArtifact login.

## Validation

The suite is self-checking and is enforced by CI (`.github/workflows/ci.yml`,
Node 22) on every pull request and on pushes to `main`. Run all three before
opening a PR:

```bash
node scripts/verify-skills.mjs          # frontmatter, name=dir, required sections, no placeholders
node scripts/verify-manifests.mjs       # every plugin manifest parses as JSON with its required shape
node scripts/check-internal-links.mjs   # every internal markdown link resolves to a file
node scripts/verify-evals.mjs           # every skill has portable Aspire-style eval cases
```

The checks above don't call a model. To see whether a skill actually changes
agent behavior, run its evals with and without the skill (needs the harness
CLI logged in; not run in CI):

```bash
node scripts/run-evals.mjs --skill kei-cli                  # one skill, Claude Code
node scripts/run-evals.mjs --skill kei-cli --cases 1-8      # one case range (sharding)
node scripts/run-evals.mjs --harness codex                  # every skill, Codex
node scripts/run-evals.mjs --harness pi --skill kei-cli --model-profile glm-5.3-flash
node scripts/run-evals.mjs --grade-only evals-out/<run>     # re-grade saved answers
```

How the eval systems work — grading, models, the CI gate, and where it runs —
is in [docs/evals.md](docs/evals.md).

### Eval results (owned skills)

Latest pass rates on Qwen 3.8-27b (3 repeats, deterministic checks):

| Skill | Qwen 3.8-27b |
|---|---|
| agentware-sdk | 100% |
| haikei | 100% |
| kei-agents | 100% |
| kei-api | — |
| kei-service-ops | 100% |
| kei-setup-doctor | — |

DeepSeek V4 Flash was removed from the CI eval gate (2026-10); its last
committed pass rates are kept in
[benchmark-results/deepseek-v4-flash.md](benchmark-results/deepseek-v4-flash.md).
GLM-5.3-Flash replaces it in the gate (see `evals/model-profiles.yaml`).

Because the web app renders `skills/` at build time (D-015), a failure here is a
docs build failure too. When adding a skill, also confirm it is listed in the
Skills table above, routed from `skills/haikei/SKILL.md`, and reflected in the
per-harness manifests (`plugin.json`, `.claude-plugin/`, `.codex-plugin/`,
`.cursor-plugin/`, `.agents/plugins/`) — the scripts check shape, not coverage.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Short version: skills document existing
behavior; the code wins; keep `SKILL.md` in the 130-340 line range; no
screenshots, no absolute paths, no invented APIs.

## License

MIT. See [LICENSE](LICENSE).
