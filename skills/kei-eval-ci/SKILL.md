---
name: kei-eval-ci
description: Set up agent and skill evals in CI to catch regressions — a copyable GitHub Actions workflow that runs an exported Haikei Playground suite (suite.json + model-profiles.yaml) or a repository's agentware.eval-suite.v1 suites with `uvx --from "haikeilabs-agentware[evals]" agentware-evals` across a matrix of model profiles with a pass threshold (--threshold 0.9), or a skills repository's evals with scripts/run-evals.mjs. Covers when to rerun evals (skill or prompt change, tool change, vendor harness update, model switch or model drift), deterministic sampling (temperature 0, seed, --repeats averaged), runner choices (GitHub-hosted, ephemeral self-hosted Actions Runner Controller (ARC) runners on AWS EKS for a private model server, Cloudflare Workers AI as an OpenAI-compatible model endpoint with backend openai and its HTTP 429 rate limits), secrets handling (repository or environment secrets, base_url_env, never print a key, no pull_request_target), exit codes 0/1/2, and reading benchmark.json in the job summary. Use when someone asks to run evals in GitHub Actions or CI, catch skill or prompt regressions when switching models, set up eval CI on self-hosted runners, or gate pull requests on eval pass rates. Writing the eval cases themselves is test-agents; the offline headless harnesses are kei-headless-evals.
---

# Eval CI: catch skill and prompt regressions

An eval suite only protects you if it runs when something changes. This skill
sets up a CI job that runs your evals on every relevant pull request and on a
schedule, across every model you ship on, and fails below a pass threshold.

Guide for people: [Catch skill regressions](https://docs.haikeilabs.com/guides/catch-skill-regressions/)
and [How to run exported evals](https://docs.haikeilabs.com/guides/run-exported-evals/).

## What every answer must say

- **The command.** Agent suites (including a Playground export) run with
  `uvx --from "haikeilabs-agentware[evals]" agentware-evals --suite … --profiles … --model-profile … --threshold 0.9 --out …`.
  Skill evals run with the skills repository's `node scripts/run-evals.mjs`.
- **A matrix over model profiles**, one job per profile, passed as
  `--model-profile ${{ matrix.profile }}`. A pass on one model says nothing
  about another.
- **Secrets stay secrets.** The endpoint URL and any key come from repository
  or environment secrets. The profile names the variable (`base_url_env`),
  never the URL. Never `echo`, print or log a key.
- **Exit 2 is not a score.** It means the run was blocked (endpoint
  unreachable or profile misconfigured) and was never scored.

## When to rerun evals

Rerun every suite, on every model profile, when any of these change:

| Trigger | Why it regresses |
| --- | --- |
| A skill, system prompt or tool description changes | The text the model reads changed |
| A tool definition or schema changes | Argument names, enums and required keys changed |
| A vendor harness update (a new Claude Code, Codex, OpenCode, Pi or Cursor release) | The harness changes how it loads skills, formats tools and sends requests |
| A model switch (a new model, or a new model profile) | Tool-call formats and instruction following differ between models |
| Model drift: the same model name now serves a new version or quantization | Nothing in your repository changed, but the answers did |

The first three show up in a pull request diff. A harness update or model
drift may not, so run the full sweep on a schedule as well (nightly is
typical) and when you switch models (`workflow_dispatch`).

## Make it deterministic

A CI gate is only useful if an unchanged commit scores the same twice.

- **Fix sampling in the model profile:** `temperature: 0` and a fixed `seed`.
  Some models loop at greedy sampling with thinking on; use the model's
  recommended sampling for those (for example Qwen thinking mode:
  `temperature: 0.6`, `top_p: 0.95`, `top_k: 20`) and keep the seed. A
  provider that rejects `seed` needs a profile without it.
- **Repeat and average.** Run each case 2-3 times (`--repeats 3`) and score
  passed runs / total runs per suite. One miss is then not a regression; the
  same case failing on every run is.
- **No LLM grader.** Every check is deterministic code: the expected tool
  call and arguments, a policy deny, or required content. Writing those
  cases is `test-agents`.

## The model profiles file

The Playground export ships a one-profile `model-profiles.yaml`. Add one
profile per model you want in the matrix:

```yaml
profiles:
  model-a:
    backend: vllm              # vllm, llamacpp, ollama, lmstudio or openai
    model: your-model-a        # the id your server serves (curl $MODEL_A_BASE_URL/models)
    base_url_env: MODEL_A_BASE_URL   # the variable NAME; the URL is a secret
    concurrency: 1
    temperature: 0
    seed: 42
  model-b:
    backend: openai
    model: your-model-b
    base_url_env: MODEL_B_BASE_URL
    concurrency: 1
    temperature: 0
    seed: 42
```

A native profile sends no key itself. With `backend: openai` the runner sends
`OPENAI_API_KEY` from the environment as a bearer token when it is set.

## A copyable workflow (agent suites)

`.github/workflows/agent-evals.yml`, for an exported `suite.json` (or a
directory of suites: `--suite evals/suites`):

```yaml
name: Agent evals
on:
  pull_request:
    paths: ["evals/**", "prompts/**", "tools/**"]
  schedule:
    - cron: "0 9 * * *"        # nightly sweep: catches harness updates and model drift
  workflow_dispatch: {}         # run by hand after a model switch
permissions:
  contents: read
jobs:
  eval:
    # Fork pull requests get no secrets: skip them instead of failing.
    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
    runs-on: ubuntu-latest      # or your self-hosted runner label
    timeout-minutes: 60
    strategy:
      fail-fast: false          # one model failing must not hide the others
      matrix:
        profile: [model-a, model-b]
    env:
      MODEL_A_BASE_URL: ${{ secrets.MODEL_A_BASE_URL }}
      MODEL_B_BASE_URL: ${{ secrets.MODEL_B_BASE_URL }}
      OPENAI_API_KEY: ${{ secrets.MODEL_B_API_KEY }}
    steps:
      - uses: actions/checkout@v4
      - uses: astral-sh/setup-uv@v6
      - name: Run evals
        run: |
          uvx --from "haikeilabs-agentware[evals]" agentware-evals \
            --suite evals/suite.json --profiles evals/model-profiles.yaml \
            --model-profile "${{ matrix.profile }}" \
            --repeats 3 --jobs 1 --timeout 600 \
            --threshold 0.9 --out "eval-out/${{ matrix.profile }}"
      - name: Summary
        if: always()
        run: cat "eval-out/${{ matrix.profile }}/benchmark.md" >> "$GITHUB_STEP_SUMMARY" || true
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: evals-${{ matrix.profile }}
          path: eval-out/${{ matrix.profile }}/
```

- Pin the runner for reproducible results: `haikeilabs-agentware[evals]==<version>`.
- `--threshold` defaults to `0.95` in `agentware-evals`; pass the value you gate on.
- `--repeats` overrides the suite's own `repeats`. Use 1 on pull requests if
  the model is slow, and 3 on the nightly sweep.
- `--case ID` (repeatable) reruns only the failing cases while you fix them.
- Use the `pull_request` trigger. **Never `pull_request_target`** for evals:
  it runs with the base repository's secrets while checking out untrusted fork
  code, which can leak the model key or the private endpoint.

## Skill evals in CI

A skills repository grades `skills/<name>/evals/evals.json` with its own
runner, not `agentware-evals`. The job is the same shape: a matrix over
profiles from `evals/model-profiles.yaml` and the base URL variables from
secrets.

```bash
node scripts/run-evals.mjs --skill <name> --harness opencode \
  --model-profile "${{ matrix.profile }}" --repeats 3 --jobs 1 --out evals-out
```

Its default threshold is 0.9. It needs the harness CLI (`opencode`) on the
runner. Pin the grader by commit SHA (check out the runner repository at a
fixed ref) so a pull request can change its skills but not the code that
grades them.

## Exit codes

Both runners use the same contract:

| Exit | Meaning | CI should |
| --- | --- | --- |
| `0` | Every suite at or above the threshold | Pass |
| `1` | A suite scored below the threshold | Fail, and show the failing cases |
| `2` | Blocked: endpoint unreachable or misconfigured (for example `base_url_env` not set), or the run did not complete | Fail as "not evaluated", **never** as a 0% score |

## Reading results

`--out` gets `benchmark.json` (`haikei.eval-benchmark.v1`: model profile,
git SHA, per suite `passed`/`failed`/`errors`/`pass_rate`, per case the
`reason`) and `benchmark.md`. The workflow above appends `benchmark.md` to the
job summary and uploads the directory as an artifact, so the run page shows a
per-model table. When a case fails, fix the prompt or the tool description,
not the case: the case is the spec. Don't commit CI results; the run is the
record.

## Runner choices

| Runner | Use when | Notes |
| --- | --- | --- |
| GitHub-hosted (`ubuntu-latest`) | The model endpoint is reachable from the internet (a hosted API) | Simplest. The key and URL come from secrets |
| Self-hosted, ephemeral, on AWS | The model server is private (inside your VPC or a private network) | See below |
| Any runner + Cloudflare Workers AI as the model | You want a hosted OpenAI-compatible model without running a server | See below |

### Ephemeral self-hosted runners on AWS

Run GitHub's **Actions Runner Controller (ARC)** on a Kubernetes cluster such
as Amazon EKS, with one runner scale set per model host, and select it with
`runs-on: <scale set name>`.

- **Ephemeral:** ARC scale-set runners take one job each and are deleted
  after it, so no state, cache or credential carries from one pull request to
  the next.
- **Least privilege:** give the runner pods no cloud credentials they do not
  need, and restrict network egress to DNS and the model server's address and
  port. Never run evals on a runner that holds deploy credentials.
- **Endpoint in the runner's environment:** inject the base URL into the
  runner pod (for example from a secret store) or from a GitHub secret; the
  profile still names only the variable.
- **Fork pull requests never get a self-hosted runner.** Keep the fork `if:`
  guard above.
- **Size by the model host, not the runner count.** Concurrent requests are
  runners × `--jobs`; keep that at or below the server's slots, or requests
  queue and hit the timeout. Split a large suite into shards with
  `max-parallel` if a job approaches `timeout-minutes`.
- Keep the short jobs (diff the changed suites, post the report) on
  GitHub-hosted or an unprivileged runner; only the eval jobs need the model.

### Cloudflare Workers AI as the model endpoint

Workers AI serves an OpenAI-compatible route, and `agentware-evals` has run
suites against it with a native `backend: openai` profile:

```yaml
  workers-ai-qwen:
    backend: openai
    model: "@cf/qwen/qwen3.8-27b"            # a Workers AI model id
    base_url_env: WORKERS_AI_BASE_URL         # https://api.cloudflare.com/client/v4/accounts/<ACCOUNT_ID>/ai/v1
    concurrency: 1
    temperature: 0
    seed: 42
```

Set `WORKERS_AI_BASE_URL` from a secret and `OPENAI_API_KEY` to a Cloudflare
API token with Workers AI access, also from a secret. Models it has been run
with include `@cf/qwen/qwen3.8-27b` and `@cf/zai-org/glm-5.3`; check that the
model you pick supports tool calling.

**Rate limits.** Workers AI limits requests per minute, and paid-plan models
have a lower limit. Over the limit, requests fail with HTTP 429, and
`agentware-evals` does not retry. Throttle: `--jobs 1`, one shard at a time
(`max-parallel: 1`), and few repeats on pull requests. Rerun the cases that
hit a 429 with `--case ID` rather than reading them as regressions.

## Secrets

- Store endpoint URLs and keys as **repository or environment secrets**; use
  an environment with required reviewers if the key is costly.
- Map them into `env:` with `${{ secrets.NAME }}`. The profile's
  `base_url_env` names the variable; never commit a URL, host or key.
- **Never print a secret**: no `echo $OPENAI_API_KEY`, no `set -x` around a
  step that uses it, no `env` dump. GitHub masks known secret values in logs,
  but masking is a last line of defense, not a debugging tool. To check that
  a variable is set, test it: `[ -n "${MODEL_A_BASE_URL:-}" ] || exit 2`.
- `agentware-evals` scrubs the base URL and key from its reports and
  transcripts. Keep `--transcripts` output out of commits anyway.
- Give the workflow `permissions: contents: read`, plus only what a report
  step needs (for example `pull-requests: write` to post a comment).

## Validation commands

```bash
# The runner starts and lists its flags (no model needed)
uvx --from "haikeilabs-agentware[evals]" agentware-evals --help
# Without the endpoint variable set, the runner must exit 2, not report 0%
env -u MODEL_A_BASE_URL uvx --from "haikeilabs-agentware[evals]" agentware-evals \
  --suite evals/suite.json --profiles evals/model-profiles.yaml \
  --model-profile model-a --out /tmp/eval-out; echo "exit $?"
# One case first, then the suite, against a real endpoint
uvx --from "haikeilabs-agentware[evals]" agentware-evals --suite evals/suite.json \
  --profiles evals/model-profiles.yaml --model-profile model-a --case <id> --out /tmp/eval-out
# Lint the workflow
actionlint .github/workflows/agent-evals.yml
```

## Realistic usage boundaries

- This skill sets up CI around existing runners. It does not add flags,
  retries or a reusable workflow that the runners do not have: the
  `agentware-evals --help` output and the skills repository's
  `scripts/run-evals.mjs` are the source of truth.
- `agentware-evals` has no built-in retry; a 429 or a timeout fails that run.
- There is no LLM grader, and no stored baseline: the gate compares each
  suite with the threshold, not with the previous run.
- Evals measure model behavior against tool schemas with mocked tools. A
  passing suite is not a policy test of your deployed runtime.
- A pass on one model profile does not cover another; run the whole matrix.
- Rate limits, quotas and prices of a hosted model endpoint change; check the
  provider's current limits before sizing the matrix.

## Related skills

- `test-agents` — write the suite and the skill eval cases, and the case schema.
- `kei-headless-evals` — the offline, scripted harnesses (no model).
- `kei-openai-backends` — wiring an OpenAI-compatible model backend.
- `kei-model-profiles` — Kei model profiles (`backend: kei`) for a runtime.
