import { spawn } from 'node:child_process';
import path from 'node:path';
import { isUuid } from './kei.mjs';

export const DEFAULT_RUN_TIMEOUT_SECONDS = 600;

// Read one profile from evals/model-profiles.yaml. The file is a flat
// two-level map, so each `    key: value` line under `  <name>:` is a field;
// comments and blank lines are skipped.
export function parseModelProfile(yamlText, name) {
  const lines = yamlText.split('\n');
  const start = lines.findIndex((line) => line === `  ${name}:`);
  if (start < 0) return null;
  const fields = {};
  for (const line of lines.slice(start + 1)) {
    if (/^\s*(#.*)?$/.test(line)) continue;
    const match = line.match(/^ {4}([a-z_]+):\s*(\S+)\s*$/);
    if (!match) break;
    fields[match[1]] = match[2];
  }
  const kei = keiFields(fields, name);
  if (!kei && !fields.opencode_model) return null;
  const timeout = fields.run_timeout_seconds;
  return {
    ...(kei ?? {}),
    model: fields.opencode_model,
    baseUrlEnv: fields.base_url_env,
    runTimeoutSeconds: timeout === undefined ? undefined : positiveSeconds(timeout, `${name}.run_timeout_seconds`),
    temperature: fields.temperature === undefined ? undefined : temperature(fields.temperature, `${name}.temperature`),
    topP: fields.top_p === undefined ? undefined : topP(fields.top_p, `${name}.top_p`),
    topK: fields.top_k === undefined ? undefined : topK(fields.top_k, `${name}.top_k`),
    seed: fields.seed === undefined ? undefined : seed(fields.seed, `${name}.seed`),
    thinking: fields.thinking === undefined ? undefined : bool(fields.thinking, `${name}.thinking`),
  };
}

// A `backend: kei` profile names a Kei model profile (id or display name)
// instead of an endpoint; the model, endpoint and key come from kei-proxy at
// run time (lib/kei.mjs). Native profiles have no backend field.
function keiFields(fields, name) {
  const hasKeiField = fields.kei_model_profile !== undefined || fields.kei_agent_id !== undefined;
  if (fields.backend === undefined) {
    if (hasKeiField) throw new Error(`${name}: kei_* fields need backend: kei`);
    return null;
  }
  if (fields.backend !== 'kei') throw new Error(`${name}.backend must be kei (or absent for a native profile)`);
  if (!fields.kei_model_profile) throw new Error(`${name}.kei_model_profile is required with backend: kei`);
  if (fields.base_url_env !== undefined) throw new Error(`${name}: base_url_env is not used with backend: kei (kei-proxy resolves the endpoint)`);
  if (fields.kei_agent_id !== undefined && !isUuid(fields.kei_agent_id)) throw new Error(`${name}.kei_agent_id must be an agent UUID`);
  return { backend: 'kei', keiModelProfile: fields.kei_model_profile, keiAgentId: fields.kei_agent_id };
}

function bool(value, label) {
  if (value === 'true') return true;
  if (value === 'false') return false;
  throw new Error(`${label} must be true or false`);
}

function temperature(value, label) {
  const t = Number(value);
  if (!Number.isFinite(t) || t < 0) throw new Error(`${label} must be a number >= 0`);
  return t;
}

function topP(value, label) {
  const p = Number(value);
  if (!Number.isFinite(p) || p <= 0 || p > 1) throw new Error(`${label} must be a number in (0, 1]`);
  return p;
}

function topK(value, label) {
  const k = Number(value);
  if (!/^\d+$/.test(value) || !Number.isSafeInteger(k) || k < 1) throw new Error(`${label} must be a positive integer`);
  return k;
}

function seed(value, label) {
  const s = Number(value);
  if (!/^\d+$/.test(value) || !Number.isSafeInteger(s)) throw new Error(`${label} must be a non-negative integer`);
  return s;
}

// --run-timeout wins over the profile's run_timeout_seconds, which wins over
// the default.
export function resolveRunTimeoutSeconds({ flag, profile } = {}) {
  if (flag !== undefined && flag !== null) return positiveSeconds(flag, '--run-timeout');
  if (profile !== undefined && profile !== null) return profile;
  return DEFAULT_RUN_TIMEOUT_SECONDS;
}

function positiveSeconds(value, label) {
  const seconds = Number(value);
  if (!Number.isFinite(seconds) || seconds <= 0) throw new Error(`${label} must be a positive number of seconds`);
  return seconds;
}

// Run a harness command. A run still going after timeoutMs gets SIGTERM and
// resolves with timedOut: true (its exit code is then null, killed by signal).
// The command runs in its own process group and the whole group is signalled,
// so subprocesses the harness started cannot hold the output pipes open and
// keep the run alive past the timeout.
export function runCommand(cmd, args, { cwd, timeoutMs, env = {} }) {
  return new Promise((resolve) => {
    const started = Date.now();
    // PWD follows cwd: opencode resolves its project from PWD, so an inherited
    // caller PWD would point the harness at the wrong project and skills.
    const child = spawn(cmd, args, { cwd, env: { ...process.env, PWD: path.resolve(cwd ?? process.cwd()), ...env },
      stdio: ['ignore', 'pipe', 'pipe'],
      detached: process.platform !== 'win32' });
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });
    const timer = setTimeout(() => {
      timedOut = true;
      try {
        process.kill(process.platform === 'win32' ? child.pid : -child.pid, 'SIGTERM');
      } catch {
        child.kill('SIGTERM');
      }
    }, timeoutMs);
    child.on('error', (err) => { clearTimeout(timer); resolve({ code: -1, stdout, stderr: String(err), ms: Date.now() - started, timedOut }); });
    child.on('close', (code) => { clearTimeout(timer); resolve({ code, stdout, stderr, ms: Date.now() - started, timedOut }); });
  });
}

export function timingRecord(res, timeoutSeconds) {
  return { total_duration_seconds: res.ms / 1000, exit_code: res.code,
    timed_out: Boolean(res.timedOut), timeout_seconds: timeoutSeconds };
}

// Terminal escape sequences (opencode colours its step lines).
const ANSI = /\u001b\[[0-9;?]*[ -\/]*[@-~]/g;

export function stripAnsi(text) {
  return String(text ?? '').replace(ANSI, '');
}

// How much of a failed run's stderr the run log keeps: enough for an error
// dump (opencode prints a provider error as multi-line JSON).
export const STDERR_TAIL_LINES = 20;

// The last `lines` non-blank stderr lines, colour codes removed.
export function stderrTail(text, lines = STDERR_TAIL_LINES) {
  return stripAnsi(text).split('\n').map((line) => line.trimEnd()).filter((line) => line.trim()).slice(-lines);
}

// The last line that says something: a JSON dump ends in a lone "]" or "}",
// so prefer the last line with a letter or digit, else the last non-blank one.
function lastLine(text) {
  const lines = stripAnsi(text).split('\n').map((line) => line.trim()).filter(Boolean);
  return lines.findLast((line) => /[\p{L}\p{N}]/u.test(line)) ?? lines.at(-1) ?? null;
}

// The error to report for a run that did not finish: killed at the timeout
// (exactly "timeout") or a non-zero exit (the exit code and stderr's last
// line). null when the harness exited cleanly, even with an empty answer:
// that is the model's outcome, which noAnswer() grades as a failed run.
export function runError(res) {
  if (res.timedOut) return 'timeout';
  if (res.code !== 0) {
    const line = lastLine(res.stderr);
    return line ? `exit ${res.code}: ${line}` : `exit ${res.code}`;
  }
  return null;
}

// The failure reason for a clean exit with no answer text, or null when there
// is an answer. stderr's last line is opencode's last step, e.g. the skill it
// loaded before the model stopped.
export function noAnswer(res, response) {
  if (res.timedOut || res.code !== 0 || response.trim()) return null;
  const line = lastLine(res.stderr);
  return line ? `no answer (the run ended after: ${line})` : 'no answer';
}

export function timeoutSummary(results, timeoutSeconds) {
  const count = results.filter((r) => r.timedOut).length;
  if (!count) return null;
  return `${count} run${count === 1 ? '' : 's'} timed out after ${timeoutSeconds}s`;
}
