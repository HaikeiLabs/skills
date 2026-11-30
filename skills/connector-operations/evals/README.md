# connector-operations evals

Run the suite against both required profiles with three repeats:

```sh
node scripts/run-evals.mjs --skill connector-operations \
  --model-profile glm-5.3-flash --jobs 1 --repeats 3
turnlock.sh qwen <worker> node scripts/run-evals.mjs --skill connector-operations \
  --model-profile qwen3.8-27b --jobs 1 --repeats 3
```

Run Qwen serially through the shared Qwen lock, one suite per ticket. Results
stay in ignored `evals-out/`; do not commit benchmark output. The CI gate and
its sticky pull request comment are the record.

## Cases

Source of truth: kei-connector-contracts v0.21.1, Agentware 0.18.0
(`python/src/haikeilabs/agentware/operations/runner.py`) and kei-proxy
proxy-v0.12.2 (`pkg/policybundle/access_grants.go`, `evaluate_v2.go`).

- Case 1 asks for the policy target of `github.issues.get` and offers the
  wrong `connector:` form. The answer must name the bare id and reject the
  prefix: grants match `capability:<operation id>`, and `connector:<id>`
  names a connector.
- Case 9 covers what the OperationRunner sends: the tool name with
  `tool_args` and `tool_context` on authorize, no `connector:<op>` action,
  and the bare operation id on the credential release.
- Case 10 covers `result_required` and the `contract_violation` error kind
  for a 2xx write response that lacks its proof field.
- Cases 11 to 13 cover the GitHub operations added in contracts v0.21.0:
  contents get and list, commits list and get, run attempts and jobs, the
  runs of one workflow, `github.git.commits.get`, and the `head`, `base` and
  `state` filters on `github.pulls.list`.

## Widened checks and their negative tests

### Cases 1 and 9: the bare operation id, and no `connector:` prefix

```text
(?<!connector:)\bgithub\.issues\.get\b
```

Accepts `grant capability:github.issues.get` and ``the bare id
`github.issues.get` ``. Rejects `use connector:github.issues.get` and
`github.issues.getter`.

```text
(no|not|never|n.t|instead of|rather than|wrong)[^\n]{0,80}connector:|connector:[^\n]{0,80}(not an operation|names a connector|is wrong|is not)
```

Widened after a correct answer ("No. The target is
`capability:github.issues.get` ... `connector:<id>` names a connector, not an
operation.") failed the first form. Accepts that answer, ``No — not
`connector:github.issues.get` `` and `never send a connector:<op> action`. Rejects `Grant connector:github.issues.get` and `the
connector: prefix names it`.

```text
\bbare\b[^.\n]{0,30}\bid\b
```

Accepts `the bare operation id` and `bare op id github.pulls.list`. Rejects
`the operation id with a connector: prefix`.
