#!/usr/bin/env node
/**
 * Run each skill's eval cases with and without the skill, grade them, and
 * write a benchmark.
 *
 * For every eval in skills/<skill>/evals/evals.json this:
 *   1. creates two scratch projects: one with the skill installed in the
 *      harness's project skill directory, one without. Only the skill's
 *      teaching content is installed: never evals/ (the answer key), results,
 *      benchmarks or dotfiles;
 *   2. runs the eval prompt headlessly in each with the chosen harness;
 *   3. applies the fixture's deterministic check for each expectation; each
 *      repeat is one run, and a skill's pass rate is passed runs / total runs
 *      (the average over repeats, as for tool-call evals);
 *   4. writes response.md + grading.json per run and benchmark.{json,md}, in
 *      the skill-creator layout (eval-N/<config>/run-N/) so its eval viewer
 *      can open the results directly.
 *
 * With --model-profile, the profile's sampling (EV-C1 §3: temperature, and
 * top_p, top_k and seed when set) and its `thinking` switch are sent with
 * every model request.
 * Profiles with `base_url_env` are preflighted with GET <base>/models before
 * evals run; the served id (the model id without its leading `eval/` provider)
 * must be advertised. An endpoint without a models listing (GET /models
 * answers 405, as Workers AI's does) gets a one-token chat completion of the
 * model instead. Use --no-preflight for scripted or fake harnesses that
 * do not have a live model endpoint.
 *
 * A `backend: kei` profile names a Kei model profile (kei_model_profile: id or
 * display name, optional kei_agent_id) instead of an endpoint. The runner
 * resolves its model, endpoint and provider key once, from `kei-proxy serve`
 * over KEI_RUNTIME_SOCKET_PATH with KEI_RUNTIME_TOKEN (lib/kei.mjs), and runs
 * as that runtime's Kei agent. The key goes only into a 0600 opencode config
 * file in a private temp directory, removed after each run; it is scrubbed
 * from every saved response and stderr and never printed. A profile that
 * cannot be resolved blocks the run (exit 2). Keyed profiles need
 * --harness opencode. --profiles reads another model-profiles.yaml.
 *
 * Unlike the verify-* scripts this calls models, so it is not run in CI.
 * It needs the harness CLI on PATH and logged in.
 *
 * An eval with no checks is not run: it is recorded as a benchmark error
 * "missing_checks" and the other evals still run.
 *
 * Each harness run is killed after --run-timeout seconds (default: the model
 * profile's run_timeout_seconds, else 600). A killed run is recorded as
 * timed_out in its timing.json and counted as a benchmark error "timeout".
 *
 * On Linux each harness run is also killed when its process group's resident
 * memory passes --memory-limit-mb (default 2048; 0 = off), counted as a
 * benchmark error "memory: ...", and named in one line on the container's
 * PID 1 stdout, which the cluster keeps even when the runner dies. One run
 * that keeps growing then costs one case, not the whole eval job.
 *
 * --cases selects which cases run: eval ids, not positions, as a list and/or
 * an inclusive range ("1-8", "3,7", "1-5,9"). The filter is applied before
 * repeats are counted, so N selected cases at R repeats are N x R runs; a
 * suite too big for one eval job can be split by case range and each shard's
 * benchmark.json merged. The canonical selection is written to benchmark.json
 * as case_filter. An unknown id, an empty or malformed spec, or a spec that
 * selects nothing is an error.
 * --skip-long removes cases marked long before --cases and repeats; suites
 * with only long cases are reported as skipped.
 *
 * Usage:
 *   node scripts/run-evals.mjs [--skill NAME ...] [--harness claude|codex|opencode|pi]
 *                              [--skills-dir DIR] [--out DIR] [--no-baseline]
 *                              [--jobs N] [--model M] [--cases SPEC] [--skip-long]
 *                              [--model-profile NAME] [--threshold N] [--repeats N]
 *                              [--run-timeout SECONDS] [--memory-limit-mb MB] [--no-preflight] [--profiles FILE]
 *   node scripts/run-evals.mjs --grade-only DIR    # (re)grade existing DIR/<eval>/<config>/outputs/response.md
 */
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { preflightModel } from './lib/preflight.mjs';
import { dropLongCases, formatCaseIds, parseCaseSpec, selectCases } from './lib/cases.mjs';
import { gradeChecks, hasChecks, MISSING_CHECKS, missingChecksSummary } from './lib/checks.mjs';
import { makeBenchmark, belowThreshold } from './lib/benchmark.mjs';
import { resolveSkillsDir } from './lib/paths.mjs';
import { HARNESSES } from './lib/harnesses.mjs';
import { currentModelKey, resolveKeiModel } from './lib/kei.mjs';
import { stageSkill } from './lib/stage.mjs';
import { resolveMemoryLimitBytes } from './lib/memory.mjs';
import { noAnswer, parseModelProfile, resolveRunTimeoutSeconds, runCommand, runError, stderrTail, timeoutSummary, timingRecord } from './lib/run.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function parseArgs(argv) {
  const opts = { skills: [], skillsDir: null, harness: 'opencode', out: null, baseline: true, jobs: 4, model: null, modelProfile: null, profiles: null, threshold: 0.9, repeats: 1, repeatsProvided: false, gradeOnly: null, runTimeout: null, memoryLimitMb: undefined, cases: null, caseFilter: null, preflight: true, skipLong: false, skippedSuites: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--skill') opts.skills.push(argv[++i]);
    else if (a === '--skills-dir') opts.skillsDir = argv[++i];
    else if (a === '--harness') opts.harness = argv[++i];
    else if (a === '--out') opts.out = argv[++i];
    else if (a === '--no-baseline') opts.baseline = false;
    else if (a === '--no-preflight') opts.preflight = false;
    else if (a === '--skip-long') opts.skipLong = true;
    else if (a === '--jobs') opts.jobs = Number(argv[++i]);
    else if (a === '--model') opts.model = argv[++i];
    else if (a === '--model-profile') opts.modelProfile = argv[++i];
    else if (a === '--profiles') opts.profiles = argv[++i];
    else if (a === '--threshold') opts.threshold = Number(argv[++i]);
    else if (a === '--repeats') { opts.repeats = Number(argv[++i]); opts.repeatsProvided = true; }
    else if (a === '--grade-only') opts.gradeOnly = argv[++i];
    else if (a === '--run-timeout') opts.runTimeout = argv[++i];
    else if (a === '--memory-limit-mb') opts.memoryLimitMb = argv[++i];
    else if (a === '--cases') {
      opts.cases = argv[++i];
      if (opts.cases === undefined) throw new Error('--cases needs a case list such as 1-8 or 3,7');
    } else if (a === '-h' || a === '--help') {
      console.log(fs.readFileSync(fileURLToPath(import.meta.url), 'utf8').split('*/')[0]);
      process.exit(0);
    } else throw new Error(`unknown argument ${a}`);
  }
  if (!HARNESSES[opts.harness]) throw new Error(`--harness must be one of ${Object.keys(HARNESSES).join(', ')}`);
  opts.skillsDir = resolveSkillsDir(opts.skillsDir, { root: ROOT });
  if (!Number.isFinite(opts.threshold) || opts.threshold < 0 || opts.threshold > 1) throw new Error('--threshold must be between 0 and 1');
  if (!Number.isInteger(opts.repeats) || opts.repeats < 1) throw new Error('--repeats must be a positive integer');
  if (opts.model && opts.modelProfile) throw new Error('use either --model or --model-profile');
  if (opts.modelProfile && !['opencode', 'pi'].includes(opts.harness)) throw new Error('--model-profile requires --harness opencode or pi');
  let profile = null;
  if (opts.modelProfile) {
    profile = parseModelProfile(fs.readFileSync(path.resolve(opts.profiles ?? path.join(ROOT, 'evals/model-profiles.yaml')), 'utf8'), opts.modelProfile);
    if (!profile) throw new Error(`unknown model profile ${opts.modelProfile}`);
    opts.model = profile.model;
    if (profile.backend === 'kei') opts.kei = { selector: profile.keiModelProfile, agentId: profile.keiAgentId };
    opts.baseUrlEnv = profile.baseUrlEnv;
    opts.temperature = profile.temperature;
    opts.topP = profile.topP;
    opts.topK = profile.topK;
    opts.seed = profile.seed;
    opts.thinking = profile.thinking;
  }
  if (opts.cases !== null) {
    opts.caseFilter = formatCaseIds(parseCaseSpec(opts.cases));
    if (opts.gradeOnly) throw new Error('--cases applies to a fresh run, not --grade-only');
  }
  if (opts.skipLong && opts.gradeOnly) throw new Error('--skip-long applies to a fresh run, not --grade-only');
  opts.runTimeoutSeconds = resolveRunTimeoutSeconds({ flag: opts.runTimeout, profile: profile?.runTimeoutSeconds });
  opts.memoryLimitBytes = resolveMemoryLimitBytes(opts.memoryLimitMb);
  return opts;
}

function scratchProject(skill, skillSource, withSkill, harness) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), `skill-eval-${skill}-`));
  if (withSkill) {
    const dest = path.join(dir, HARNESSES[harness].skillDir);
    fs.mkdirSync(dest, { recursive: true });
    stageSkill(skillSource, path.join(dest, skill));
  }
  return dir;
}

async function answer(skill, prompt, withSkill, opts, runDir) {
  const cwd = scratchProject(skill, path.join(opts.skillsDir, skill), withSkill, opts.harness);
  const outFile = path.join(cwd, 'last-message.md');
  const [cmd, args] = HARNESSES[opts.harness].command(prompt, opts.model, cwd, outFile, { ...opts, skill });
  // A key read by reference is read again when due; a failed re-read throws.
  await opts.modelEndpoint?.refresh?.();
  // Private files a harness env writes (a keyed model config); removed after the run.
  const cleanup = [];
  let res;
  try {
    res = await runCommand(cmd, args, { cwd, timeoutMs: opts.runTimeoutSeconds * 1000,
      memoryLimitBytes: opts.memoryLimitBytes, label: runDir.split(path.sep).slice(-3).join('/'),
      env: HARNESSES[opts.harness].env?.(opts, { cwd, skill, cleanup }) ?? {} });
  } finally {
    for (const dir of cleanup) fs.rmSync(dir, { recursive: true, force: true });
  }
  res = { ...res, stdout: scrubKey(res.stdout, opts), stderr: scrubKey(res.stderr, opts) };
  let response = res.stdout;
  if (HARNESSES[opts.harness].readsOutputFile && fs.existsSync(outFile)) {
    response = scrubKey(fs.readFileSync(outFile, 'utf8'), opts);
  }
  fs.mkdirSync(path.join(runDir, 'outputs'), { recursive: true });
  fs.writeFileSync(path.join(runDir, 'outputs', 'response.md'), response);
  fs.writeFileSync(path.join(runDir, 'timing.json'), JSON.stringify(timingRecord(res, opts.runTimeoutSeconds), null, 2));
  const empty = noAnswer(res, response);
  if (res.code !== 0 || empty) fs.writeFileSync(path.join(runDir, 'stderr.txt'), res.stderr);
  fs.rmSync(cwd, { recursive: true, force: true });
  // A harness failure (auth, usage limit, crash, timeout) is not a skill
  // failure: report it instead of grading an empty or partial answer.
  const error = runError(res);
  if (error) {
    // Permission rejection means the model tried to act but was blocked.
    // Treat as a completed run with whatever we got — grade it normally
    // so the case fails expectations instead of erroring.
    if (res.stderr?.includes('The user rejected permission')) {
      return { response: response || '' };
    }
    // stderr is already scrubbed of the model key (scrubKey above).
    return { error, timedOut: res.timedOut, stderrTail: stderrTail(res.stderr) };
  }
  // A clean exit with no answer is a failed run, not an incomplete one.
  if (empty) return { response: '', noAnswer: empty };
  return { response };
}

// A harness that echoes the provider key (an error dump, a debug line) must
// not carry it into response.md, stderr.txt or the log.
function scrubKey(text, opts) {
  if (typeof text !== 'string' || !opts.modelEndpoint) return text;
  const secrets = new Set([opts.modelEndpoint.apiKey, ...(opts.modelEndpoint.secrets ?? [])].filter(Boolean));
  let out = text;
  for (const secret of secrets) out = out.split(secret).join('[redacted]');
  return out;
}

// Every check fails on a run with no answer (a not_contains check would
// otherwise pass on empty text).
function noAnswerResult(row, checks, reason, runDir) {
  const expectations = checks.map((check) => ({ text: check.text, passed: false, evidence: reason, check }));
  const summary = { passed: 0, failed: checks.length, total: checks.length, pass_rate: 0 };
  fs.writeFileSync(path.join(runDir, 'grading.json'), JSON.stringify({ expectations, summary }, null, 2));
  return { ...row, ...summary, casePassed: false, reason };
}

function grade(expectations, checks, response, runDir) {
  const grading = gradeChecks(expectations, checks, response);
  fs.writeFileSync(path.join(runDir, 'grading.json'), JSON.stringify(grading, null, 2));
  return grading;
}

async function pool(tasks, jobs) {
  const results = [];
  let next = 0;
  await Promise.all(Array.from({ length: Math.max(1, jobs) }, async () => {
    while (next < tasks.length) {
      const i = next++;
      results[i] = await tasks[i]();
    }
  }));
  return results;
}

// Grade responses that already exist, e.g. from a run driven by subagents or
// another harness: DIR/<eval>/eval_metadata.json + DIR/<eval>/<config>/outputs/response.md.
async function gradeExisting(dir, opts) {
  const tasks = [];
  for (const evalName of fs.readdirSync(dir)) {
    const metaPath = path.join(dir, evalName, 'eval_metadata.json');
    if (!fs.existsSync(metaPath)) continue;
    const meta = JSON.parse(fs.readFileSync(metaPath, 'utf8'));
    for (const config of fs.readdirSync(path.join(dir, evalName))) {
      const configDir = path.join(dir, evalName, config);
      if (!fs.statSync(configDir).isDirectory()) continue;
      const runDirs = fs.readdirSync(configDir).filter((r) => r.startsWith('run-')).map((r) => path.join(configDir, r));
      for (const runDir of runDirs.length ? runDirs : [configDir]) {
        const responsePath = path.join(runDir, 'outputs', 'response.md');
        if (!fs.existsSync(responsePath)) continue;
        const repeat = Number(runDir.match(/run-(\d+)$/)?.[1] ?? 1);
        tasks.push(async () => {
          if (!hasChecks(meta.checks)) {
            return { skill: meta.skill ?? evalName, id: meta.eval_id, config, repeat, passed: 0, failed: 0, total: 1, error: MISSING_CHECKS };
          }
          process.stderr.write(`grading ${evalName} ${config} repeat ${repeat}\n`);
          const response = fs.readFileSync(responsePath, 'utf8');
          if (!meta.checks) throw new Error(`gradeExisting: ${evalName} has no checks`);
          const g = grade(meta.assertions, meta.checks, response, runDir);
          const reason = g.expectations.filter((item) => !item.passed).map((item) => `${item.text}: ${item.evidence}`).join('; ');
          return { skill: meta.skill ?? evalName, id: meta.eval_id, config, repeat, ...g.summary,
            casePassed: g.summary.failed === 0, reason };
        });
      }
    }
  }
  return pool(tasks, opts.jobs);
}

function report(results, out, opts) {
  const errors = results.filter((r) => r.error);
  const benchmark = makeBenchmark(results, { harness: opts.harness, modelProfile: opts.modelProfile,
    model: opts.model, repeats: opts.repeats, caseFilter: opts.caseFilter,
    gitSha: execFileSync('git', ['rev-parse', 'HEAD'], { cwd: ROOT, encoding: 'utf8' }).trim() });
  if (opts.skippedSuites.length) benchmark.skipped_suites = opts.skippedSuites;
  fs.mkdirSync(out, { recursive: true });
  fs.writeFileSync(path.join(out, 'benchmark.json'), JSON.stringify(benchmark, null, 2));

  const lines = [`# Skill eval benchmark (${opts.modelProfile ?? opts.model ?? opts.harness})`, '',
    `Model: ${opts.model ?? 'unspecified'} · Repeats: ${benchmark.repeats} · Threshold: ${opts.threshold}`
      + (benchmark.case_filter ? ` · Cases: ${benchmark.case_filter}` : ''), '',
    'Counts are runs (cases × repeats); the pass rate is passed runs / total runs.', '',
    '| Skill | Pass rate | Passed | Failed | Errors | Total |', '| --- | ---: | ---: | ---: | ---: | ---: |'];
  for (const result of benchmark.results) {
    lines.push(`| ${result.suite} | ${Math.round(result.pass_rate * 100)}% | ${result.passed} | ${result.failed} | ${result.errors} | ${result.total} |`);
  }
  for (const skill of opts.skippedSuites) lines.push(`| ${skill} | skipped: all cases long | — | — | — | — |`);
  fs.writeFileSync(path.join(out, 'benchmark.md'), `${lines.join('\n')}\n`);
  console.log(lines.join('\n'));
  console.log(`\nresults: ${out}`);

  const timeouts = timeoutSummary(results, opts.runTimeoutSeconds);
  if (timeouts) console.error(`\n${timeouts}`);
  const missingChecks = missingChecksSummary(results);
  if (missingChecks) console.error(`\n${missingChecks}`);
  if (errors.length) {
    console.error(`\n${errors.length} run(s) did not complete (not graded):`);
    for (const e of errors) {
      console.error(`  ${e.skill} #${e.id} ${e.config}: ${e.error}`);
      // The harness's last stderr lines: the error itself when its last line
      // is only the end of a JSON dump.
      if (e.stderrTail?.length) {
        console.error(`    last ${e.stderrTail.length} stderr line(s):`);
        for (const line of e.stderrTail) console.error(`    | ${line}`);
      }
    }
    process.exit(2);
  }

  // Non-zero when a skill's with-skill case pass rate misses the threshold.
  const regressions = belowThreshold(benchmark, opts.threshold);
  if (regressions.length) {
    console.error(`below ${opts.threshold} with the skill: ${regressions.join(', ')}`);
    process.exit(1);
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.gradeOnly) {
    const dir = path.resolve(opts.gradeOnly);
    const results = await gradeExisting(dir, opts);
    if (!opts.repeatsProvided) opts.repeats = Math.max(1, ...results.map((result) => result.repeat ?? 1));
    report(results, dir, opts);
    return;
  }
  if (opts.kei) {
    // Resolved once per run; the key stays in this process (non-enumerable, so
    // it never serializes with opts).
    const resolved = await resolveKeiModel({ ...opts.kei });
    opts.model = `eval/${resolved.model}`;
    const endpoint = { baseURL: resolved.endpoint };
    Object.defineProperties(endpoint, {
      apiKey: { get: () => resolved.credential, enumerable: false },
      // Every key the run has held and the reference, for scrubbing outputs.
      secrets: { get: () => [...resolved.seenKeys, resolved.secretRef].filter(Boolean), enumerable: false },
      refresh: { value: () => currentModelKey(resolved), enumerable: false },
    });
    Object.defineProperty(opts, 'modelEndpoint', { value: endpoint, enumerable: false });
    process.stderr.write(`model profile ${opts.modelProfile}: Kei model profile ${resolved.profileId}, model ${resolved.model}\n`);
    if (resolved.credentialSource === 'reference') {
      process.stderr.write(`model credential: read by reference (${resolved.backend})\n`);
    } else if (resolved.credentialSource === 'listing') {
      process.stderr.write('model credential: from the GET /v1/model-config listing (this kei-proxy does not return secret_ref yet; deprecated)\n');
    }
    if (opts.preflight) {
      await preflightModel({ model: opts.model, baseUrl: resolved.endpoint, apiKey: resolved.credential,
        label: `Kei model profile '${opts.kei.selector}'` });
    }
  } else if (opts.preflight && opts.modelProfile && opts.baseUrlEnv) {
    await preflightModel({ model: opts.model, baseUrl: process.env[opts.baseUrlEnv] });
  }
  if (!fs.existsSync(opts.skillsDir) || !fs.statSync(opts.skillsDir).isDirectory()) {
    throw new Error(`skills directory does not exist: ${opts.skillsDir}`);
  }
  const skills = opts.skills.length
    ? opts.skills
    : fs.readdirSync(opts.skillsDir).filter((d) => fs.existsSync(path.join(opts.skillsDir, d, 'evals', 'evals.json')));
  if (opts.harness === 'opencode') {
    // OpenCode 2 uses a background service by default; it cannot see the
    // per-run inline config. Older versions do not accept --standalone.
    const probeDir = fs.mkdtempSync(path.join(os.tmpdir(), 'opencode-probe-'));
    try {
      const env = HARNESSES.opencode.env({}, { cwd: probeDir, skill: '' });
      const help = await runCommand('opencode', ['run', '--help'], { cwd: probeDir, env, timeoutMs: 10_000 });
      if (help.code !== 0) throw new Error(`opencode run --help failed: ${help.stderr}`);
      opts.opencodeStandalone = /(?:^|\s)--standalone(?:[\s,=]|$)/m.test(help.stdout);
    } finally {
      fs.rmSync(probeDir, { recursive: true, force: true });
    }
  }
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const out = path.resolve(opts.out ?? path.join(ROOT, 'evals-out', `${opts.harness}-${stamp}`));
  const configs = opts.baseline ? ['with_skill', 'without_skill'] : ['with_skill'];
  process.stderr.write(`run timeout: ${opts.runTimeoutSeconds}s per harness run\n`);
  if (opts.caseFilter) process.stderr.write(`case filter: ${opts.caseFilter}\n`);

  const tasks = [];
  let n = 0;
  for (const skill of skills) {
    const skillPath = path.join(opts.skillsDir, skill);
    if (!fs.existsSync(path.join(skillPath, 'evals', 'evals.json'))) {
      throw new Error(`${skill}: missing evals/evals.json under ${opts.skillsDir}`);
    }
    const { evals } = JSON.parse(fs.readFileSync(path.join(skillPath, 'evals', 'evals.json'), 'utf8'));
    // --cases filters the cases before repeats are counted, so a shard runs
    // every repeat of its range only.
    let selected = opts.skipLong ? dropLongCases(evals) : evals;
    if (opts.skipLong && evals.length && !selected.length) {
      opts.skippedSuites.push(skill);
      continue;
    }
    if (opts.cases !== null) {
      try {
        selected = selectCases(selected, opts.cases);
      } catch (err) {
        throw new Error(`${skill}: ${err.message}`);
      }
    }
    for (const ev of selected) {
      const evalDir = path.join(out, `eval-${++n}-${skill}-${ev.id}`);
      fs.mkdirSync(evalDir, { recursive: true });
      fs.writeFileSync(path.join(evalDir, 'eval_metadata.json'), JSON.stringify({
        eval_id: ev.id, eval_name: `${skill}-eval-${ev.id}`, skill, prompt: ev.prompt, assertions: ev.expectations, checks: ev.checks,
      }, null, 2));
      for (const config of configs) {
        for (let repeat = 1; repeat <= opts.repeats; repeat++) {
          tasks.push(async () => {
            if (!hasChecks(ev.checks)) return { skill, id: ev.id, config, repeat, passed: 0, failed: 0, total: 1, error: MISSING_CHECKS };
            const runDir = path.join(evalDir, config, `run-${repeat}`);
            process.stderr.write(`running ${skill} #${ev.id} ${config} repeat ${repeat}\n`);
            const { response, error, timedOut, stderrTail: tail, noAnswer: empty } = await answer(skill, ev.prompt, config === 'with_skill', opts, runDir);
            if (error) return { skill, id: ev.id, config, repeat, passed: 0, failed: 0, total: 1, error, timedOut, stderrTail: tail };
            if (!ev.checks) throw new Error(`${skill} eval #${ev.id} has no checks`);
            if (empty) return noAnswerResult({ skill, id: ev.id, config, repeat }, ev.checks, empty, runDir);
            const grading = grade(ev.expectations, ev.checks, response, runDir);
            const reason = grading.expectations.filter((item) => !item.passed)
              .map((item) => `${item.text}: ${item.evidence}`).join('; ');
            return { skill, id: ev.id, config, repeat, ...grading.summary,
              casePassed: grading.summary.failed === 0, reason };
          });
        }
      }
    }
  }

  report(await pool(tasks, opts.jobs), out, opts);
}

main().catch((err) => {
  console.error(err.message);
  process.exit(2);
});
