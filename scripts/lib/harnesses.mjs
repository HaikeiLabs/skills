import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

// Eval sandbox: a skill eval measures what the SKILL teaches, so each harness
// may only load the skill and answer. Subagents, search, shell, edits, web
// and any file outside the project skill directory are denied. The sandbox is
// the same for with_skill and without_skill runs; the only difference is
// whether the skill is installed in the scratch project.
//
// Every harness is also isolated from user-level skills (~/.claude/skills,
// ~/.agents/skills, ...). Without that, a machine with the Haikei skills
// installed globally would load them in the "without skill" baseline too,
// and in "with skill" runs could load the installed copy instead of the one
// under test.

// Claude Code built-in tools left available (`--tools`): Skill loads the skill,
// Read opens its reference files. Headless runs deny reads outside the
// scratch project, which holds nothing but the skill.
export const CLAUDE_TOOLS = ['Skill', 'Read'];

// Eval fixtures are the answer key. The runner never stages them (stage.mjs);
// these deny rules are defense in depth in case one is ever present.
export const CLAUDE_SETTINGS = { permissions: { deny: ['Read(**/evals/**)'] } };
export const OPENCODE_READ_DENIED = ['*/evals/*', 'evals/*'];

// Codex features that add tools beyond the read-only shell; each is disabled.
// Codex 0.160 has no per-path read rule: its read-only sandbox can read the
// whole disk, and it loads skills through that shell. It relies on the runner
// never staging evals/ into the scratch project.
export const CODEX_DISABLED_FEATURES = ['multi_agent', 'apps', 'browser_use', 'in_app_browser',
  'computer_use', 'image_generation'];

// opencode 1.18 permission config (keys from https://opencode.ai/config.json).
// The last matching rule wins, so the blanket deny comes first. A permission
// whose last rule is a `*` deny is removed from the model's tool list, so
// task (subagents), bash, edit/write/patch, glob, grep, web and the rest are
// not offered at all. `read` is matched against the path relative to the
// worktree: `.opencode/skills/...` inside a git checkout, or the absolute path
// without its leading slash otherwise, so both forms are allowed.
export const OPENCODE_SKILL_READ_PATTERNS = ['.opencode/skills/*', '*/.opencode/skills/*'];
export const OPENCODE_DENIED = ['task', 'bash', 'edit', 'glob', 'grep', 'list', 'lsp', 'webfetch',
  'websearch', 'todowrite', 'question', 'external_directory', 'doom_loop'];

// `skill` allows only the skill under test, so a built-in or stray skill
// cannot stand in for it (the without_skill run has the same rule; the skill
// is simply not installed there).
export function opencodePermission(skill) {
  return {
    '*': 'deny',
    ...Object.fromEntries(OPENCODE_DENIED.map((name) => [name, 'deny'])),
    skill: { '*': 'deny', [skill]: 'allow' },
    read: { '*': 'deny', ...Object.fromEntries(OPENCODE_SKILL_READ_PATTERNS.map((p) => [p, 'allow'])),
      ...Object.fromEntries(OPENCODE_READ_DENIED.map((p) => [p, 'deny'])) },
  };
}

// The profile's sampling settings (EV-C1 §3). opencode 1.18 sends a model's
// `options` in the body of every chat completions request, and otherwise sends
// no temperature at all, so the server would sample at its own default.
//
// `thinking` turns the model's reasoning on or off through the chat template,
// so the run doesn't depend on the server's default. The servers spell the
// switch differently: Qwen's template reads `enable_thinking`, DeepSeek V4's
// reads `thinking`, and each ignores the other's key, so both are sent.
export function thinkingTemplateKwargs(thinking) {
  return { enable_thinking: thinking, thinking };
}

export function samplingOptions(opts) {
  const options = {};
  if (opts.temperature !== undefined) options.temperature = opts.temperature;
  if (opts.topP !== undefined) options.top_p = opts.topP;
  if (opts.topK !== undefined) options.top_k = opts.topK;
  if (opts.seed !== undefined) options.seed = opts.seed;
  if (opts.thinking !== undefined) options.chat_template_kwargs = thinkingTemplateKwargs(opts.thinking);
  return options;
}

// Gemini 3 needs each tool call's thought signature sent back on the next
// turn, or it answers HTTP 400. opencode's OpenAI-compatible provider drops
// the signature; its Google provider keeps it. So a Gemini OpenAI-compatible
// endpoint (<api>/v1beta/openai) runs on the Google provider at the native
// API base (<api>/v1beta). Returns that base, or null for any other endpoint.
export function geminiNativeBase(baseURL) {
  let url;
  try { url = new URL(String(baseURL ?? '')); } catch { return null; }
  if (url.hostname !== 'generativelanguage.googleapis.com') return null;
  const native = url.pathname.replace(/\/+$/, '').match(/^(.*)\/openai$/);
  return native ? `${url.origin}${native[1]}` : null;
}

export function opencodeConfig(opts, skill, baseURL, apiKey = '') {
  const config = { permission: opencodePermission(skill) };
  if (opts.modelProfile) {
    const [, ...modelParts] = opts.model.split('/');
    const modelId = modelParts.join('/');
    const options = samplingOptions(opts);
    config.model = opts.model;
    const gemini = geminiNativeBase(baseURL);
    config.provider = { eval: { npm: gemini ? '@ai-sdk/google' : '@ai-sdk/openai-compatible', name: 'Eval model server',
      options: { baseURL: gemini || baseURL, ...(apiKey ? { apiKey } : {}) },
      models: { [modelId]: { name: modelId, ...(gemini ? { temperature: true } : {}),
        ...(Object.keys(options).length ? { options } : {}) } } } };
    // The Google provider takes the temperature only from the agent (opencode
    // run uses agent build), for a model marked temperature: true.
    if (gemini && opts.temperature !== undefined) config.agent = { build: { temperature: opts.temperature } };
  }
  return config;
}

// The endpoint of a profile: resolved from Kei (opts.modelEndpoint, a
// non-enumerable property set by run-evals) or read from base_url_env.
export function profileEndpoint(opts) {
  if (opts.modelEndpoint) return opts.modelEndpoint;
  const envName = opts.baseUrlEnv;
  const baseURL = envName ? process.env[envName] : null;
  if (envName && !baseURL) throw new Error(`model profile requires ${envName}`);
  return { baseURL, apiKey: '' };
}

// A config that carries a provider key is written to a 0600 file in a fresh
// 0700 directory outside the scratch project, never into the environment
// (OPENCODE_CONFIG_CONTENT would put it in every child's environment). The
// directory is pushed on `cleanup`, which the runner removes after the run.
export function privateConfigFile(config, cleanup) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'skill-eval-model-'));
  fs.chmodSync(dir, 0o700);
  cleanup.push(dir);
  const file = path.join(dir, 'opencode.json');
  fs.writeFileSync(file, JSON.stringify(config), { mode: 0o600, flag: 'wx' });
  return file;
}

// Each run also gets its own data home. opencode keeps its session database
// there; with one shared database, concurrent runs fail with "database is
// locked".
//
// opencode 1.18 also starts an npm install of @opencode-ai/plugin in every
// config directory (.opencode and the config home), in the background, with
// no setting to turn it off. Both directories are new for each run, so each
// run would install twice, at over 1 GiB of memory and a full CPU: enough to
// pass the 2 GiB memory guard (memory.mjs). Runs load no plugins, so npm is
// offline: the install fails at once and opencode goes on without it.
export function opencodeEnv(config, cwd, configFile = '') {
  const configHome = path.join(cwd, '.eval-config-home');
  const dataHome = path.join(cwd, '.eval-data-home');
  fs.mkdirSync(configHome, { recursive: true });
  fs.mkdirSync(dataHome, { recursive: true });
  return {
    ...(configFile ? {} : { OPENCODE_CONFIG_CONTENT: JSON.stringify(config) }),
    OPENCODE_CONFIG: configFile,
    OPENCODE_PURE: '1',
    OPENCODE_DISABLE_AUTOUPDATE: '1',
    npm_config_offline: 'true',
    XDG_CONFIG_HOME: configHome,
    XDG_DATA_HOME: dataHome,
    OPENCODE_DISABLE_CLAUDE_CODE: '1',
    OPENCODE_DISABLE_CLAUDE_CODE_SKILLS: '1',
    OPENCODE_DISABLE_EXTERNAL_SKILLS: '1',
  };
}

export function piModelConfig(opts, baseURL) {
  const [, ...modelParts] = opts.model.split('/');
  const modelId = modelParts.join('/');
  const samplingParams = {};
  if (opts.temperature !== undefined) samplingParams.temperature = opts.temperature;
  if (opts.topP !== undefined) samplingParams.top_p = opts.topP;
  if (opts.topK !== undefined) samplingParams.top_k = opts.topK;
  if (opts.seed !== undefined) samplingParams.seed = opts.seed;
  return { providers: { eval: { baseUrl: baseURL, api: 'openai-completions', apiKey: 'none', models: [
    { id: modelId, name: modelId, reasoning: true,
      ...(Object.keys(samplingParams).length ? { samplingParams } : {}) },
  ] } } };
}

export const HARNESSES = {
  claude: {
    skillDir: '.claude/skills',
    // project,local: load the scratch project's .claude/skills but not ~/.claude.
    command: (prompt, model) => ['claude', ['-p', prompt, '--output-format', 'text',
      '--setting-sources', 'project,local', '--strict-mcp-config',
      '--tools', CLAUDE_TOOLS.join(','), '--settings', JSON.stringify(CLAUDE_SETTINGS),
      ...(model ? ['--model', model] : [])]],
  },
  codex: {
    skillDir: '.agents/skills',
    command: (prompt, model, cwd, outFile) => ['codex', ['exec', '--skip-git-repo-check',
      '--ephemeral', '-s', 'read-only', '-C', cwd, '-o', outFile,
      '-c', 'web_search="disabled"',
      ...CODEX_DISABLED_FEATURES.flatMap((feature) => ['--disable', feature]),
      ...(model ? ['-m', model] : []), prompt]],
    readsOutputFile: true,
    // Codex reads user skills from $HOME/.agents/skills; give it an empty HOME
    // but keep CODEX_HOME so it stays logged in.
    env: () => ({ HOME: fs.mkdtempSync(path.join(os.tmpdir(), 'skill-eval-home-')),
      CODEX_HOME: process.env.CODEX_HOME ?? path.join(os.homedir(), '.codex') }),
  },
  opencode: {
    skillDir: '.opencode/skills',
    command: (prompt, model, _cwd, _outFile, opts = {}) => ['opencode', ['run',
      ...(opts.opencodeStandalone ? ['--standalone'] : []), ...(model ? ['-m', model] : []), prompt]],
    // `opencode run` has no tool flags; the sandbox is inline config.
    // The run also ignores the user's opencode setup: an empty config home
    // (no global opencode.json, instructions, external_directory allowlist,
    // skills or plugins), no OPENCODE_CONFIG file, and pure mode (no external
    // plugins). Skip ~/.claude/skills and ~/.agents/skills; .opencode/skills
    // still loads.
    env: (opts, { cwd, skill, cleanup = [] }) => {
      const { baseURL, apiKey } = profileEndpoint(opts);
      const config = opencodeConfig(opts, skill, baseURL, apiKey);
      return opencodeEnv(config, cwd, apiKey ? privateConfigFile(config, cleanup) : '');
    },
  },
  pi: {
    skillDir: '.agents/skills',
    command: (prompt, model, cwd, _outFile, opts = {}) => {
      const skillsRoot = path.join(cwd, '.agents/skills');
      const skill = path.join(skillsRoot, opts.skill ?? '');
      const skillArgs = opts.skill && fs.existsSync(path.join(skill, 'SKILL.md')) ? ['--skill', skill] : [];
      return ['pi', ['--no-session', '--tools', 'read', '--no-extensions', '--no-mcp',
        '--no-prompt-templates', '--no-themes', '--no-context-files',
        '--thinking', opts.thinking === false ? 'off' : 'high', ...(model ? ['--model', model] : []), ...skillArgs,
        '--print', '--', prompt]];
    },
    env: (opts, { cwd }) => {
      const { baseURL, apiKey } = profileEndpoint(opts);
      // pi's read tool has no path rule, so the model could open a key file
      // wherever it is written. Keyed profiles run on opencode only.
      if (apiKey) throw new Error('this model profile carries a provider key; run it with --harness opencode (pi cannot keep the key from the model)');
      const agentDir = path.join(cwd, '.eval-pi-agent');
      const home = path.join(cwd, '.eval-home');
      fs.mkdirSync(agentDir, { recursive: true });
      fs.mkdirSync(home, { recursive: true });
      if (opts.modelProfile) {
        fs.writeFileSync(path.join(agentDir, 'models.json'), JSON.stringify(piModelConfig(opts, baseURL), null, 2));
      }
      return { HOME: home, PI_CODING_AGENT_DIR: agentDir,
        PI_CODING_AGENT_SESSION_DIR: path.join(cwd, '.eval-pi-sessions'),
        PI_TELEMETRY: '0' };
    },
  },
};
