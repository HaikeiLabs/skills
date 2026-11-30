# kei-cli evals

Case 29 covers the Cursor harness value for `kei connect` (HAI-882): cursor is
listed and released (kei-cli v0.3.0), so check `kei help` for the
installed version.

Cases 31 and 32 cover the kei-cli 0.6.0 update check (`internal/updatecheck`,
README "Update check" and "Login"): `KEI_NO_UPDATE_CHECK`, `kei doctor`
versions, and the login summary of runtimes below the minimum version.
Cases 33 and 34 cover operation grants: the target is
`capability:<operation id>`, never `connector:`, and a `.*` family wildcard
covers reads only (kei-proxy proxy-v0.12.2 `pkg/policybundle/access_grants.go`).

Widened checks: case 32 uses
`below[^.\n]{0,60}minimum|minimum[^.\n]{0,40}(version|runtime)` (accepts
`runtimes below the organization minimum`, rejects `your login succeeded`);
case 33 uses `(?<!connector:)\bgithub\.issues\.get\b` and
`(no|not|never|n.t|instead of|rather than|wrong)[^\n]{0,80}connector:` (see
the connector-operations evals README for their tests); case 34 uses
`read[a-z* ]{0,25}only|only[^.\n]{0,30}read|(no|not|never|n.t)[^.\n]{0,60}writ`
(accepts `covers **read operations only**`, `covers reads only` and `never
opens a write`; rejects `Yes, it covers every GitHub operation including
writes`). Case 33's `connector:` check is the widened form documented in the
connector-operations evals README.

Cases 20 and 23 gained one phrase each after correct Qwen answers failed:
case 20 accepts `never a token` ("prints the connection state and granted
scopes — never a token"), and case 23 accepts `you can't` ("You can't —
`kei connectors connect` only connects the account of the user who ran
`kei login`"). Neither phrase appears in a wrong answer: case 23's other
checks still require `kei connectors connect` and `kei login`.

The existing cases cover CLI setup and operations. Eval 28 checks policy CLI
forms and model behavior. Some policy assertions predate the final identity
source model; do not use those assertions as product guidance.

DeepSeek is no longer an eval model. Use local-only profile copies for GLM-5.3
and Qwen at temperature 0; keep those copies and all results out of git. For
example, after adding a local `glm-5.3` profile:

```sh
node scripts/run-evals.mjs --skill kei-cli \
  --model-profile glm-5.3 --jobs 1 --repeats 3
```

Run Qwen serially with `--jobs 1`, one suite at a time, through the available
Qwen lock. If the lock is unavailable, confirm the shared model host is idle
before running and note that in the PR body. Results stay in ignored
`evals-out/`; do not commit benchmark output.
