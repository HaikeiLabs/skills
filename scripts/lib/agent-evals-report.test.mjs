// Tests for the agent-evals report step: the script between
// "BEGIN agent-evals report" and "END agent-evals report" in
// .github/workflows/agent-evals.yaml, run here against fixture shard results
// the way actions/github-script runs it.
//
// The cases of interest: report-only profiles (REPORT_ONLY_PROFILES) are
// shown but never fail the check, and serial profiles (EVAL_SERIAL_PROFILES)
// run as their own matrix whose shards the report counts the same way.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;
const workflow = fs.readFileSync(path.join(root, '.github/workflows/agent-evals.yaml'), 'utf8');

function reportScript() {
  const lines = workflow.split('\n');
  const start = lines.findIndex((l) => l.includes('// BEGIN agent-evals report'));
  const end = lines.findIndex((l) => l.includes('// END agent-evals report'));
  assert.ok(start >= 0 && end > start, 'report markers not found in agent-evals.yaml');
  const indent = lines[start].match(/^ */)[0].length;
  return lines.slice(start, end + 1).map((l) => l.slice(indent)).join('\n');
}

// One shard's artifact: status.json and a benchmark with one suite result.
function shard(dir, profile, k, { passed, total, status = 'ok' }) {
  const d = path.join(dir, `agent-evals-skill-${profile}-shard-${k}`);
  fs.mkdirSync(d, { recursive: true });
  fs.writeFileSync(path.join(d, 'status.json'), JSON.stringify({ profile, kind: 'skill', status }));
  if (total !== undefined) {
    fs.writeFileSync(path.join(d, 'benchmark.json'), JSON.stringify({ schema: 'haikei.eval-benchmark.v1',
      results: [{ suite: 'skills/a', passed, total, errors: 0, cases: [] }] }));
  }
}

async function runReport({ profiles, reportOnly, shards, results }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'agent-evals-report-'));
  for (const [profile, list] of Object.entries(results)) list.forEach((r, i) => shard(dir, profile, i + 1, r));
  const env = {
    EVAL_KIND: 'skill', EVAL_THRESHOLD: '0.90', EVAL_REPEATS: '1', RESULTS_DIR: dir,
    SCOPE_RESULT: 'success', SCOPE_MODE: 'all', SCOPE_SUITES: 'skills/a', SCOPE_REASON: 'nightly',
    SCOPE_SHARDS: JSON.stringify(shards), SAME_REPO: 'true', PROFILES: JSON.stringify(profiles),
    ...(reportOnly ? { REPORT_ONLY_PROFILES: JSON.stringify(reportOnly) } : {}),
  };
  const saved = { ...process.env };
  Object.assign(process.env, env);
  const out = { failed: null, outputs: {} };
  const core = {
    setOutput: (k, v) => { out.outputs[k] = v; },
    setFailed: (m) => { out.failed = m; },
    summary: { addRaw() { return this; }, async write() {} },
  };
  const context = { serverUrl: 'https://github.com', repo: { owner: 'HaikeiLabs', repo: 'skills' },
    runId: 1, sha: 'deadbeefcafe', payload: {} };
  try {
    await new AsyncFunction('github', 'context', 'core', 'require', reportScript())(
      {}, context, core, createRequire(import.meta.url));
  } finally {
    for (const k of Object.keys(env)) delete process.env[k];
    Object.assign(process.env, saved);
  }
  return out;
}

test('report: a report-only profile below the threshold is shown but does not fail the check', async () => {
  const { failed, outputs } = await runReport({
    profiles: ['gate', 'info'], reportOnly: ['info'], shards: { gate: 1, info: 1 },
    results: { gate: [{ passed: 10, total: 10 }], info: [{ passed: 5, total: 10 }] },
  });
  assert.equal(failed, null);
  assert.equal(outputs.passed, 'true');
  assert.match(outputs.body, /`info` \(informational\)/);
  assert.match(outputs.body, /ℹ️ 50\.0%/);
  assert.match(outputs.body, /Informational \(report-only, does not fail the check\)/);
});

test('report: a report-only profile whose job produced nothing does not fail the check', async () => {
  const { failed } = await runReport({
    profiles: ['gate', 'info'], reportOnly: ['info'], shards: { gate: 1, info: 2 },
    results: { gate: [{ passed: 10, total: 10 }], info: [{ status: 'error' }] },
  });
  assert.equal(failed, null);
});

test('report: a gating profile below the threshold still fails', async () => {
  const { failed } = await runReport({
    profiles: ['gate', 'info'], reportOnly: ['info'], shards: { gate: 1, info: 1 },
    results: { gate: [{ passed: 5, total: 10 }], info: [{ passed: 10, total: 10 }] },
  });
  assert.match(failed, /`skills_a` is below 90\.0% on `gate`/);
});

test('report: every profile report-only fails, so the gate is never empty', async () => {
  const { failed } = await runReport({
    profiles: ['info'], reportOnly: ['info'], shards: { info: 1 },
    results: { info: [{ passed: 10, total: 10 }] },
  });
  assert.match(failed, /no gating profile/);
});

test('report: the workflow names the report-only and serial profiles', () => {
  const list = (name) => JSON.parse(workflow.match(new RegExp(`^  ${name}: '(.*)'$`, 'm'))[1]);
  const profiles = list('EVAL_PROFILES');
  for (const name of ['REPORT_ONLY_PROFILES', 'EVAL_SERIAL_PROFILES']) {
    assert.ok(list(name).every((p) => profiles.includes(p)), `${name} names only EVAL_PROFILES`);
  }
  assert.deepEqual(list('REPORT_ONLY_PROFILES'), ['kei-cf-bedrock-glm', 'kei-cf-bedrock-qwen']);
  // The self-hosted GLM and Qwen left CI: its runners have no access to them.
  assert.deepEqual(profiles.filter((p) => !list('REPORT_ONLY_PROFILES').includes(p)),
    ['kei-gemini-flash', 'kei-bedrock-qwen3-coder'], 'the profiles that gate');
  assert.deepEqual(list('EVAL_SERIAL_PROFILES'), ['kei-cf-bedrock-glm']);
});
