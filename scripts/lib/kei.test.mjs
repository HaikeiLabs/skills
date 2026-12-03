import assert from 'node:assert/strict';
import http from 'node:http';
import { after, before, beforeEach, test } from 'node:test';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { resolveKeiModel } from './kei.mjs';

// A fake `kei-proxy serve` on a real Unix socket: GET /v1/model-profiles and
// GET /v1/model-config, behind the runtime token, as serve.go answers them.
const TOKEN = 'kei-runtime-token-do-not-print';
const CREDENTIAL = 'provider-key-do-not-print';
const GEMINI = '11111111-1111-4111-8111-111111111111';
const BEDROCK_A = '22222222-2222-4222-8222-222222222222';
const BEDROCK_B = '33333333-3333-4333-8333-333333333333';
const AGENT = '44444444-4444-4444-8444-444444444444';

let socketDir;
let socketPath;
let daemon;
let models;
let modelsUrl;
let requests = [];
let modelRequests = [];
let override = null;
let configs;

const profileList = () => [
  { profile_id: GEMINI, display_name: 'gemini-flash', default_model: 'gemini-flash', status: 'active' },
  { profile_id: BEDROCK_A, display_name: 'qwen3-coder-480b', default_model: 'qwen.a', status: 'active' },
  { profile_id: BEDROCK_B, display_name: 'qwen3-coder-480b', default_model: 'qwen.b', status: 'active' },
];

function send(res, status, body) {
  res.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(body));
}

before(async () => {
  // A short directory: macOS caps Unix socket paths at 104 bytes.
  socketDir = mkdtempSync(path.join('/tmp', 'kei-'));
  socketPath = path.join(socketDir, 'runtime.sock');
  daemon = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://kei-proxy');
    requests.push({ path: url.pathname, query: Object.fromEntries(url.searchParams), authorization: req.headers.authorization });
    if (req.headers.authorization !== `Bearer ${TOKEN}`) return send(res, 401, { error: { code: 'invalid_runtime_token' } });
    if (override) return send(res, ...override);
    if (url.pathname === '/v1/model-profiles') return send(res, 200, { model_profiles: profileList() });
    if (url.pathname === '/v1/model-config') return send(res, 200, configs[url.searchParams.get('profile_id')] ?? { status: 'no_profile' });
    return send(res, 404, { error: { code: 'not_found' } });
  });
  await new Promise((resolve, reject) => { daemon.once('error', reject); daemon.listen(socketPath, resolve); });
  models = http.createServer((req, res) => {
    modelRequests.push({ url: req.url, authorization: req.headers.authorization });
    if (req.url !== '/v1/models') return res.writeHead(404).end();
    send(res, 200, { data: [{ id: 'models/gemini-flash' }] });
  });
  await new Promise((resolve, reject) => { models.once('error', reject); models.listen(0, '127.0.0.1', resolve); });
  modelsUrl = `http://127.0.0.1:${models.address().port}/v1`;
});

after(async () => {
  for (const server of [daemon, models]) {
    const closed = new Promise((resolve) => server.close(resolve));
    server.closeAllConnections();
    await closed;
  }
  rmSync(socketDir, { recursive: true, force: true });
});

beforeEach(() => {
  requests = [];
  modelRequests = [];
  override = null;
  configs = {
    [GEMINI]: { model: 'gemini-flash', endpoint: `${modelsUrl}/`, credential: CREDENTIAL, is_default: true },
    [BEDROCK_A]: { model: 'qwen.a', endpoint: modelsUrl, credential: CREDENTIAL, is_default: false },
  };
});

const env = () => ({ KEI_RUNTIME_SOCKET_PATH: socketPath, KEI_RUNTIME_TOKEN: TOKEN });

test('a display name is looked up, then its model config is read with the runtime token', async () => {
  const resolved = await resolveKeiModel({ selector: 'gemini-flash', env: env() });
  assert.equal(resolved.endpoint, modelsUrl);
  assert.equal(resolved.model, 'gemini-flash');
  assert.equal(resolved.profileId, GEMINI);
  assert.equal(resolved.credential, CREDENTIAL);
  assert.deepEqual(requests.map((r) => r.path), ['/v1/model-profiles', '/v1/model-config']);
  assert.deepEqual(requests[1].query, { profile_id: GEMINI });
  assert.ok(requests.every((r) => r.authorization === `Bearer ${TOKEN}`));
});

test('the credential never serializes', async () => {
  const resolved = await resolveKeiModel({ selector: GEMINI, env: env() });
  assert.ok(!JSON.stringify(resolved).includes(CREDENTIAL));
  assert.ok(!Object.keys(resolved).includes('credential'));
});

test('a profile id skips the list; an agent id scopes both requests', async () => {
  await resolveKeiModel({ selector: BEDROCK_A, agentId: AGENT, env: env() });
  assert.deepEqual(requests.map((r) => [r.path, r.query]), [['/v1/model-config', { profile_id: BEDROCK_A, agent_id: AGENT }]]);
  requests = [];
  await resolveKeiModel({ selector: 'gemini-flash', agentId: AGENT, env: env() });
  assert.deepEqual(requests.map((r) => r.query), [{ agent_id: AGENT }, { profile_id: GEMINI, agent_id: AGENT }]);
});

test('two assigned profiles with one name need the profile id', async () => {
  await assert.rejects(resolveKeiModel({ selector: 'qwen3-coder-480b', env: env() }),
    (err) => err.message.includes('2 assigned profiles') && err.message.includes(BEDROCK_A) && err.message.includes(BEDROCK_B));
});

test('an unknown name lists the assigned profiles', async () => {
  await assert.rejects(resolveKeiModel({ selector: 'glm-5.3-flash', env: env() }),
    (err) => err.message.includes('not assigned') && err.message.includes('gemini-flash'));
});

test('every daemon refusal fails closed without a secret in the message', async () => {
  const cases = [
    [[200, { status: 'no_profile' }], 'no_profile'],
    [[200, { status: 'profile_revoked' }], 'profile_revoked'],
    [[200, { model: 'm' }], 'malformed'],
    [[500, { error: { code: 'credential_unavailable' } }], 'credential_unavailable'],
  ];
  for (const [answer, needle] of cases) {
    override = answer;
    await assert.rejects(resolveKeiModel({ selector: GEMINI, env: env() }),
      (err) => err.message.includes(needle) && !err.message.includes(TOKEN));
  }
});

test('missing settings, a wrong token and a down daemon fail closed', async () => {
  await assert.rejects(resolveKeiModel({ selector: GEMINI, env: { KEI_RUNTIME_TOKEN: TOKEN } }), /KEI_RUNTIME_SOCKET_PATH/);
  await assert.rejects(resolveKeiModel({ selector: GEMINI, env: { KEI_RUNTIME_SOCKET_PATH: socketPath } }), /KEI_RUNTIME_TOKEN/);
  await assert.rejects(resolveKeiModel({ selector: GEMINI, env: { KEI_RUNTIME_SOCKET_PATH: socketPath, KEI_RUNTIME_TOKEN: 'wrong-token' } }),
    (err) => err.message.includes('invalid_runtime_token') && !err.message.includes('wrong-token'));
  await assert.rejects(resolveKeiModel({ selector: GEMINI, env: { KEI_RUNTIME_SOCKET_PATH: '/tmp/kei-missing/runtime.sock', KEI_RUNTIME_TOKEN: TOKEN } }),
    /unreachable/);
});

test('an auth_type none profile has no credential', async () => {
  configs[GEMINI] = { model: 'qwen3.8-27b', endpoint: modelsUrl, credential: '', is_default: false };
  assert.equal((await resolveKeiModel({ selector: GEMINI, env: env() })).credential, '');
});

test('the runner resolves a Kei profile, preflights it with the key, and keeps the key out of env, outputs and logs', async () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'eval-kei-runner-'));
  const skillDir = path.join(dir, 'skills', 'fixture');
  const binDir = path.join(dir, 'bin');
  const record = path.join(dir, 'harness.json');
  const runEvals = fileURLToPath(new URL('../run-evals.mjs', import.meta.url));
  mkdirSync(path.join(skillDir, 'evals'), { recursive: true });
  mkdirSync(binDir, { recursive: true });
  writeFileSync(path.join(skillDir, 'SKILL.md'), 'Fixture skill.\n');
  writeFileSync(path.join(skillDir, 'evals', 'evals.json'), JSON.stringify({ evals: [{
    id: 1, prompt: 'Say fake answer.', expectations: ['Includes fake answer'],
    checks: [{ text: 'Includes fake answer', contains_any: ['fake answer'] }],
  }] }));
  const profiles = path.join(dir, 'model-profiles.yaml');
  writeFileSync(profiles, 'profiles:\n  gemini-flash:\n    backend: kei\n    kei_model_profile: gemini-flash\n    temperature: 0\n');
  // The fake harness records what it was given, then echoes the key, which the
  // runner must scrub from the saved response and stderr.
  writeFileSync(path.join(binDir, 'opencode'), `#!/usr/bin/env node
const fs = require('node:fs');
if (process.argv.includes('--help')) { console.log('  --standalone  private server'); process.exit(0); }
const file = process.env.OPENCODE_CONFIG;
const stat = fs.statSync(file);
fs.writeFileSync(process.env.FAKE_RECORD, JSON.stringify({ file, mode: stat.mode & 0o777, dirMode: fs.statSync(require('node:path').dirname(file)).mode & 0o777,
  config: JSON.parse(fs.readFileSync(file, 'utf8')), inline: process.env.OPENCODE_CONFIG_CONTENT ?? null,
  envHasKey: JSON.stringify(process.env).includes(${JSON.stringify(CREDENTIAL)}), model: process.argv[process.argv.indexOf('-m') + 1] }));
process.stdout.write('fake answer ' + JSON.parse(fs.readFileSync(file, 'utf8')).provider.eval.options.apiKey + '\\n');
process.stderr.write('debug key=' + JSON.parse(fs.readFileSync(file, 'utf8')).provider.eval.options.apiKey + '\\n');
`);
  chmodSync(path.join(binDir, 'opencode'), 0o755);
  const out = path.join(dir, 'out');
  const childEnv = { ...process.env, ...env(), PATH: `${binDir}${path.delimiter}${process.env.PATH}`, FAKE_RECORD: record };
  const result = await new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [runEvals, '--skill', 'fixture', '--skills-dir', path.join(dir, 'skills'),
      '--profiles', profiles, '--model-profile', 'gemini-flash', '--jobs', '1', '--no-baseline', '--threshold', '0', '--out', out],
    { env: childEnv });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8').on('data', (c) => { stdout += c; });
    child.stderr.setEncoding('utf8').on('data', (c) => { stderr += c; });
    child.on('error', reject);
    child.on('close', (status) => resolve({ status, stdout, stderr }));
  });
  try {
    assert.equal(result.status, 0, result.stderr);
    const seen = JSON.parse(readFileSync(record, 'utf8'));
    assert.equal(seen.model, 'eval/gemini-flash');
    assert.equal(seen.inline, null, 'the key-bearing config is a file, never OPENCODE_CONFIG_CONTENT');
    assert.equal(seen.envHasKey, false, 'the key is never in the harness environment');
    assert.equal(seen.mode, 0o600);
    assert.equal(seen.dirMode, 0o700);
    assert.ok(!seen.file.startsWith(dir), 'the config file is outside the scratch project and the output');
    assert.deepEqual(seen.config.provider.eval.options, { baseURL: modelsUrl, apiKey: CREDENTIAL });
    assert.equal(existsSync(seen.file), false, 'the config file is removed after the run');
    assert.equal(existsSync(path.dirname(seen.file)), false, 'its private directory is removed too');
    assert.deepEqual(modelRequests, [{ url: '/v1/models', authorization: `Bearer ${CREDENTIAL}` }]);
    const written = (function walk(p) {
      return statSync(p).isDirectory() ? readdirSync(p).map((n) => walk(path.join(p, n))).join('') : readFileSync(p, 'utf8');
    })(out);
    for (const text of [result.stdout, result.stderr, written]) {
      assert.ok(!text.includes(CREDENTIAL), 'no provider key in logs or outputs');
      assert.ok(!text.includes(TOKEN), 'no runtime token in logs or outputs');
    }
    assert.ok(written.includes('fake answer'));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('the runner blocks (exit 2) when the Kei profile cannot be resolved', async () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'eval-kei-blocked-'));
  const profiles = path.join(dir, 'model-profiles.yaml');
  writeFileSync(profiles, 'profiles:\n  glm:\n    backend: kei\n    kei_model_profile: glm-5.3-flash\n');
  mkdirSync(path.join(dir, 'skills'));
  const runEvals = fileURLToPath(new URL('../run-evals.mjs', import.meta.url));
  const result = await new Promise((resolve) => {
    const child = spawn(process.execPath, [runEvals, '--skills-dir', path.join(dir, 'skills'), '--profiles', profiles,
      '--model-profile', 'glm', '--out', path.join(dir, 'out')], { env: { ...process.env, ...env() } });
    let stderr = '';
    child.stderr.setEncoding('utf8').on('data', (c) => { stderr += c; });
    child.on('close', (status) => resolve({ status, stderr }));
  });
  try {
    assert.equal(result.status, 2);
    assert.match(result.stderr, /not assigned/);
    assert.ok(!existsSync(path.join(dir, 'out')));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
