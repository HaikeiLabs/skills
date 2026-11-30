import http from 'node:http';

// Resolve an eval model from a Kei model profile through `kei-proxy serve`,
// over its owner-only Unix socket, the way a deployed harness reads its model:
//   1. a display name is mapped to a profile id with GET /v1/model-profiles
//      (a profile id skips this step);
//   2. GET /v1/model-config?profile_id= returns the endpoint and the model;
//   3. the key comes from the audited, agent-scoped
//      POST /v1/credentials:release with a `model` target (Kei ADR-051). The
//      release is allowed by the agent's model-profile assignment.
// Only when the daemon has no release route (404) does the runner fall back to
// the deprecated `credential` of GET /v1/model-config. A deny, or any other
// refusal, fails closed. Same contract as agentware's evals. No message
// carries the runtime token or a key. The key is a non-enumerable property,
// so it never serializes with the result.

export const SOCKET_PATH_ENV = 'KEI_RUNTIME_SOCKET_PATH';
export const TOKEN_ENV = 'KEI_RUNTIME_TOKEN';
const SOCKET_TIMEOUT_MS = 10_000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isUuid(value) {
  return typeof value === 'string' && UUID.test(value) && !/^0{8}-0{4}-0{4}-0{4}-0{12}$/.test(value);
}

export const RELEASE_REQUEST_SCHEMA = 'kei.credential-release-request/v1';
const RELEASE_RESPONSE_SCHEMA = 'kei.credential-release-response/v1';
const RELEASE_CALLER = { harness: 'skills-evals', origin: 'automation', session_ref: 'eval-run' };

function socketRequest(socketPath, token, requestPath, { method = 'GET', body } = {}) {
  return new Promise((resolve, reject) => {
    const payload = body === undefined ? undefined : JSON.stringify(body);
    const req = http.request({ socketPath, path: requestPath, method, timeout: SOCKET_TIMEOUT_MS,
      headers: { Authorization: `Bearer ${token}`,
        ...(payload ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(payload) } : {}) } }, (res) => {
      let text = '';
      res.setEncoding('utf8').on('data', (chunk) => { text += chunk; });
      res.on('end', () => {
        let body = null;
        try { body = JSON.parse(text); } catch { body = null; }
        resolve({ status: res.statusCode ?? 500, body });
      });
    });
    req.on('timeout', () => req.destroy(new Error('timeout')));
    req.on('error', (err) => reject(new Error(`the kei-proxy daemon is unreachable at socket ${socketPath} (${err.code ?? err.message})`)));
    req.end(payload);
  });
}

function errorCode(body) {
  const error = body && typeof body === 'object' ? body.error : null;
  return (error && typeof error === 'object' && error.code) ? String(error.code) : 'no code';
}

async function getJson(socketPath, token, requestPath, what) {
  const { status, body } = await socketRequest(socketPath, token, requestPath);
  if (status < 200 || status >= 300) throw new Error(`kei-proxy ${what} answered ${status} (${errorCode(body)})`);
  if (!body || typeof body !== 'object' || Array.isArray(body)) throw new Error(`kei-proxy returned a malformed ${what} (not a JSON object)`);
  return body;
}

async function profileIdByName(name, agentId, socketPath, token) {
  const query = agentId ? `?${new URLSearchParams({ agent_id: agentId })}` : '';
  const body = await getJson(socketPath, token, `/v1/model-profiles${query}`, 'model-profiles');
  if (!Array.isArray(body.model_profiles)) throw new Error('kei-proxy returned no model profile list');
  const matches = body.model_profiles.filter((p) => p?.display_name === name);
  if (!matches.length) {
    const known = [...new Set(body.model_profiles.map((p) => String(p?.display_name)))].sort();
    throw new Error(`model profile "${name}" is not assigned to this runtime's agent; assigned: ${known.join(', ') || '(none)'}`);
  }
  if (matches.length > 1) {
    const ids = matches.map((p) => String(p.profile_id)).sort();
    throw new Error(`${matches.length} assigned profiles are named "${name}" (${ids.join(', ')}); set kei_model_profile to the profile id`);
  }
  if (!isUuid(matches[0].profile_id)) throw new Error(`kei-proxy listed model profile "${name}" without a valid id`);
  return matches[0].profile_id;
}

function settings(env) {
  const socketPath = String(env[SOCKET_PATH_ENV] ?? '').trim();
  // Explicit, as for the SDK selectors: no default socket is guessed.
  if (!socketPath) throw new Error(`${SOCKET_PATH_ENV} is not set; start kei-proxy serve and set it`);
  const token = String(env[TOKEN_ENV] ?? '').trim();
  if (!token) throw new Error(`${TOKEN_ENV} is not set`);
  return { socketPath, token };
}

/**
 * The model key through POST /v1/credentials:release (ADR-051). Returns
 * `{key, expiresAt}` on allow, `null` when the daemon has no release route
 * (404, the only case that may fall back), and throws on a deny or any other
 * refusal.
 */
async function releaseModelKey(profileId, { socketPath, token }) {
  const { status, body } = await socketRequest(socketPath, token, '/v1/credentials:release', { method: 'POST',
    body: { schema: RELEASE_REQUEST_SCHEMA, model: { profile_id: profileId }, resource: `model:${profileId}`, caller: RELEASE_CALLER } });
  if (status === 404) return null;
  if (status < 200 || status >= 300) {
    throw new Error(`kei-proxy credential release answered ${status} (${errorCode(body)}); `
      + 'model credential release needs a kei-proxy with the model target (ADR-051)');
  }
  if (!body || body.schema !== RELEASE_RESPONSE_SCHEMA) throw new Error('kei-proxy returned a malformed credential release response');
  if (body.decision !== 'allow') {
    throw new Error(`kei-proxy denied the model credential release for ${profileId} (${String(body.reason_code || 'no reason_code')})`);
  }
  const cred = body.credential;
  if (!cred || typeof cred !== 'object' || cred.kind !== 'model_api_key' || cred.profile_id !== profileId) {
    throw new Error('kei-proxy released a credential that is not this model profile\'s key');
  }
  const key = typeof cred.access_token === 'string' ? cred.access_token : '';
  if (cred.auth_type === 'api_key' && !key) throw new Error('kei-proxy allowed the release of an api_key profile without a key');
  return { key, expiresAt: typeof cred.expires_at === 'string' ? cred.expires_at : undefined };
}

function setKey(resolved, key) {
  Object.defineProperty(resolved, 'credential', { value: key, enumerable: false, configurable: true, writable: false });
  // Every key this run has held, for scrubbing outputs.
  if (key) resolved.seenKeys.add(key);
}

/**
 * Resolve `selector` (a profile id or display name) to `{endpoint, model,
 * profileId, credentialSource, expiresAt}` plus a non-enumerable `credential`
 * ('' for auth_type none). `credentialSource` is `release`, or `model-config`
 * for the route-missing fallback. `agentId` scopes the profile lookup;
 * kei-proxy releases only its own runtime agent's keys.
 */
export async function resolveKeiModel({ selector, agentId, env = process.env }) {
  const conn = settings(env);
  const { socketPath, token } = conn;
  const profileId = isUuid(selector) ? selector : await profileIdByName(selector, agentId, socketPath, token);
  const query = new URLSearchParams({ profile_id: profileId, ...(agentId ? { agent_id: agentId } : {}) });
  const body = await getJson(socketPath, token, `/v1/model-config?${query}`, 'model-config');
  if (body.status === 'no_profile' || body.status === 'profile_revoked') {
    throw new Error(`kei-proxy answered status=${body.status} for model profile ${profileId}: it is not an active profile assigned to this runtime's agent`);
  }
  if (typeof body.endpoint !== 'string' || !body.endpoint || typeof body.model !== 'string' || !body.model) {
    throw new Error('kei-proxy returned a malformed model-config (no endpoint or model)');
  }
  const resolved = { endpoint: body.endpoint.replace(/\/+$/, ''), model: body.model, profileId };
  Object.defineProperty(resolved, 'seenKeys', { value: new Set(), enumerable: false });
  const released = await releaseModelKey(profileId, conn);
  if (released) {
    resolved.credentialSource = 'release';
    resolved.expiresAt = released.expiresAt;
    setKey(resolved, released.key);
  } else {
    // Compatibility window only: a daemon without the release route.
    resolved.credentialSource = 'model-config';
    setKey(resolved, typeof body.credential === 'string' ? body.credential : '');
  }
  return resolved;
}

/**
 * The key to use now. A released key is released again once its advisory
 * `expires_at` has passed, so a rotated key or a revoked assignment reaches a
 * long run; a deny on that re-release throws (stop calling the model).
 */
export async function currentModelKey(resolved, { env = process.env, now = Date.now() } = {}) {
  if (resolved.credentialSource === 'release' && resolved.expiresAt && Date.parse(resolved.expiresAt) <= now) {
    const released = await releaseModelKey(resolved.profileId, settings(env));
    if (!released) throw new Error('kei-proxy no longer serves the model credential release route');
    resolved.expiresAt = released.expiresAt;
    setKey(resolved, released.key);
  }
  return resolved.credential;
}
