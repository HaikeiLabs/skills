import http from 'node:http';

// Resolve an eval model from a Kei model profile through `kei-proxy serve`,
// over its owner-only Unix socket, the way a deployed harness reads its model:
//   1. a display name is mapped to a profile id with GET /v1/model-profiles
//      (a profile id skips this step);
//   2. GET /v1/model-config?profile_id= returns the endpoint, the model and,
//      for an api_key profile, the provider credential.
// Same contract as agentware's evals (docs/evals/README.md, "Kei model
// profiles"). Every failure throws; no message carries the runtime token or
// the credential. The credential is a non-enumerable property, so it never
// serializes with the result.

export const SOCKET_PATH_ENV = 'KEI_RUNTIME_SOCKET_PATH';
export const TOKEN_ENV = 'KEI_RUNTIME_TOKEN';
const SOCKET_TIMEOUT_MS = 10_000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isUuid(value) {
  return typeof value === 'string' && UUID.test(value) && !/^0{8}-0{4}-0{4}-0{4}-0{12}$/.test(value);
}

function socketGet(socketPath, token, requestPath) {
  return new Promise((resolve, reject) => {
    const req = http.request({ socketPath, path: requestPath, method: 'GET', timeout: SOCKET_TIMEOUT_MS,
      headers: { Authorization: `Bearer ${token}` } }, (res) => {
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
    req.end();
  });
}

function errorCode(body) {
  const error = body && typeof body === 'object' ? body.error : null;
  return (error && typeof error === 'object' && error.code) ? String(error.code) : 'no code';
}

async function getJson(socketPath, token, requestPath, what) {
  const { status, body } = await socketGet(socketPath, token, requestPath);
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

/**
 * Resolve `selector` (a profile id or display name) to `{endpoint, model,
 * profileId}` plus a non-enumerable `credential` ('' for auth_type none).
 * `agentId` scopes the lookup; omitted, kei-proxy uses the runtime's agent.
 */
export async function resolveKeiModel({ selector, agentId, env = process.env }) {
  const socketPath = String(env[SOCKET_PATH_ENV] ?? '').trim();
  // Explicit, as for the SDK selectors: no default socket is guessed.
  if (!socketPath) throw new Error(`${SOCKET_PATH_ENV} is not set; start kei-proxy serve and set it`);
  const token = String(env[TOKEN_ENV] ?? '').trim();
  if (!token) throw new Error(`${TOKEN_ENV} is not set`);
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
  Object.defineProperty(resolved, 'credential', {
    value: typeof body.credential === 'string' ? body.credential : '', enumerable: false,
  });
  return resolved;
}
