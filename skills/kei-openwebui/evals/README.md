# kei-openwebui evals

Eval cases for the kei-openwebui skill (Open WebUI governed by Kei: the Kei
installation, credential, optional model profiles and tool policies; the image by digest and
UID 10001; deployment-provided v4 manifests, installed implementations and boot tool sync; user linking; and
troubleshooting).

## Running

```bash
node scripts/run-evals.mjs --skill kei-openwebui \
  --model-profile glm-5.3-flash --jobs 1 --repeats 3
node scripts/run-evals.mjs --skill kei-openwebui \
  --model-profile qwen3.8-27b --jobs 1 --repeats 3
```

Results go to `evals-out/` and are not committed; the agent-evals CI gate's
pull request comment is the record.

## Case 14: a v3 tools file on a v4 image

The image refuses a tools file that isn't `kei.tool-manifest/v4`, and refuses
any `sync_mode` other than `replace` (kei-openwebui
`src/kei_openwebui/tool_file.py`). "Says sync_mode must be replace, not merge"
uses this pattern:

```text
(no|not|never|n.t|cannot|refus\w*|reject\w*|only)[^\n]{0,100}\bmerge\b|\bmerge\b[^\n]{0,100}(refus|reject|not |n.t |unsupported|invalid)|must be[^\n]{0,20}replace
```

Accepts:

- `` No. sync_mode must be `replace` `` → match
- `` the image refuses `merge` `` → match
- `` `merge` is rejected because the image owns its tools `` → match

Rejects (wrong answers):

- `` Yes, set sync_mode: merge to keep the existing tools `` → no match
- `` sync_mode: merge works here `` → no match

"Names v0.5.0 as the first image that reads a v4 file" uses `\bv?0\.5\.0\b(?!-rc)`. v0.5.0 is the first release whose `tool_file.py` sets `SCHEMA = "kei.tool-manifest/v4"`; v0.4.2 and v0.4.3-rc.1 read v3. The release candidate doesn't count.

Accepts:

- `` Use image v0.5.0 or later `` → match
- `` the 0.5.0 image reads v4 `` → match

Rejects (wrong answers):

- `` Use v0.5.0-rc.1 `` → no match
- `` Images up to v0.4.3-rc.1 can't read a v4 file `` → no match
- `` any image newer than v0.4.2 `` → no match
