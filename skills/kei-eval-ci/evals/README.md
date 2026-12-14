# kei-eval-ci evals

Deterministic eval cases for the kei-eval-ci skill: the GitHub Actions
workflow (agentware-evals across a matrix of model profiles with
`--threshold 0.9`), when to rerun evals, secrets handling, exit codes, ARC
self-hosted runners, Cloudflare Workers AI as the model endpoint, deterministic
sampling and repeats, reading results, fork safety, and skill evals in CI.

Each case is a table test: a prompt and the commands or settings the answer
must contain, checked by code. Each expectation has exactly one check
(`contains_all`, `contains_any`, `regex` or `not_contains`, case-insensitive).
There is no LLM grader.

| Case | Asserts |
| --- | --- |
| 1 | Workflow: `agentware-evals`, `matrix`, `--model-profile ${{ matrix.… }}`, `--threshold 0.9` |
| 2 | Rerun triggers: harness update, model switch, skill or prompt change, a scheduled run |
| 3 | Secrets: GitHub secrets, `base_url_env`, never print or echo the key |
| 4 | Exit codes: 2 is unreachable or misconfigured and never a 0%, 1 is below threshold |
| 5 | AWS self-hosted: Actions Runner Controller, ephemeral, `runs-on`, no fork pull requests |
| 6 | Workers AI: `backend: openai`, `OPENAI_API_KEY`, HTTP 429 rate limits, throttle or retry |
| 7 | Determinism: `temperature: 0`, a fixed `seed`, `--repeats` |
| 8 | Results: `benchmark.json`/`benchmark.md`, artifact or job summary |
| 9 | Fork safety: not `pull_request_target`, it exposes secrets to untrusted code |
| 10 | Skill evals: `run-evals.mjs`, `--model-profile`, `matrix` |

## Running

Run both model profiles at `--repeats 3` and reach at least 90% on each before
opening a pull request (see the Evals section of `AGENTS.md`):

```bash
node scripts/run-evals.mjs --skill kei-eval-ci --model-profile glm-5.3-flash --jobs 1 --repeats 3
node scripts/run-evals.mjs --skill kei-eval-ci --model-profile qwen3.8-27b --jobs 1 --repeats 3
```

Set `EVAL_DEEPSEEK_BASE_URL` / `EVAL_QWEN_BASE_URL` in your environment. Never
commit endpoint addresses. Results go to `evals-out/` and are not committed:
the agent-evals CI gate and its sticky pull request comment are the record.
