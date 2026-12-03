import http from 'node:http';

// Resolve an eval model from a Kei model profile through `kei-proxy serve`,
// over its owner-only Unix socket, the way a deployed harness reads its model:
//   1. a display name is mapped to a profile id with GET /v1/model-profiles
//      (a profile id skips this step);
//   2. GET /v1/model-config?profile_id= returns the endpoint, the model and,
//      for an api_key profile, where its key is stored (secret_ref);
//   3. the key is read from that store with this process's own cloud identity,
//      through agentware's resolveModelCredential, and read again every 15
//      minutes so that a rotated or revoked key is not used for long.
// A runtime that does not name the key's location yet puts the key itself in
// the listing (credential, deprecated); only then is that key used. A
// reference that cannot be read fails closed, never falling back to the
// listing's key. Same contract as agentware's evals. Every failure throws; no
// message carries the runtime token, a key or the reference. Keys and the
// reference are non-enumerable properties, so they never serialize.

export const SOCKET_PATH_ENV = 'KEI_RUNTIME_SOCKET_PATH';
export const TOKEN_ENV = 'KEI_RUNTIME_TOKEN';
const SOCKET_TIMEOUT_MS = 10_000;
export const REREAD_MS = 15 * 60_000;
const AGENTWARE = '@haikeilabs/agentware';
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
export async function resolveKeiModel({ selector, agentId, env = process.env, readSecret = null }) {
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
  Object.defineProperty(resolved, 'seenKeys', { value: new Set(), enumerable: false });
  Object.defineProperty(resolved, 'readSecret', { value: readSecret, enumerable: false, writable: true });
  const authType = body.auth_type;
  const secretRef = typeof body.secret_ref === 'string' ? body.secret_ref : '';
  const listed = typeof body.credential === 'string' ? body.credential : '';
  Object.defineProperty(resolved, 'secretRef', { value: '', enumerable: false, writable: true });
  if (authType === 'none') {
    resolved.credentialSource = '';
    setKey(resolved, '');
  } else if (secretRef) {
    resolved.secretRef = secretRef;
    resolved.credentialSource = 'reference';
    resolved.backend = backendOf(secretRef);
    setKey(resolved, await readReference(resolved));
    resolved.readAt = Date.now();
  } else if (listed) {
    resolved.credentialSource = 'listing';
    setKey(resolved, listed);
  } else if (authType === 'api_key') {
    throw new Error("model_secret_ref_missing: the api_key model profile has no secret_ref; check the profile's credential store");
  } else {
    resolved.credentialSource = '';
    setKey(resolved, '');
  }
  return resolved;
}

function setKey(resolved, key) {
  Object.defineProperty(resolved, 'credential', { value: key, enumerable: false, configurable: true });
  if (key) resolved.seenKeys.add(key);
}

// The backend a reference names, for the log line (never the reference itself).
function backendOf(ref) {
  if (ref.startsWith('aws-secrets-manager://')) return 'aws-secrets-manager';
  if (ref.startsWith('https://')) return 'azure-key-vault';
  if (ref.startsWith('projects/')) return 'gcp-secret-manager';
  return 'unknown';
}

async function readReference(resolved) {
  const reader = resolved.readSecret ?? await loadModelCredentialReader();
  try {
    return await reader(resolved.secretRef);
  } catch (err) {
    // The helper's message names the backend and a code, never the reference or key.
    const message = String(err?.message ?? 'unknown error').split(resolved.secretRef).join('[reference]');
    throw new Error(`reading the model key by reference failed: ${message}`);
  }
}

/**
 * agentware's resolveModelCredential, loaded on use (the skills repo has no
 * package dependencies; CI installs @haikeilabs/agentware and the store's SDK).
 * `importer` replaces the dynamic import in tests.
 */
export async function loadModelCredentialReader(importer = (name) => import(name)) {
  let mod;
  try {
    mod = await importer(AGENTWARE);
  } catch (err) {
    return async () => {
      throw new Error(`secret_backend_unavailable: reading a model key by reference needs ${AGENTWARE} `
        + `(with resolveModelCredential) and the store's SDK installed (${err?.code ?? 'import failed'})`);
    };
  }
  if (typeof mod.resolveModelCredential !== 'function') {
    return async () => {
      throw new Error(`secret_backend_unavailable: this ${AGENTWARE} has no resolveModelCredential; upgrade it`);
    };
  }
  return (ref) => mod.resolveModelCredential(ref);
}

/**
 * The key to use now. A key read by reference is read again once 15 minutes
 * have passed; a failed re-read throws (stop calling the model).
 */
export async function currentModelKey(resolved, { now = Date.now() } = {}) {
  if (resolved.credentialSource === 'reference' && now - resolved.readAt >= REREAD_MS) {
    setKey(resolved, await readReference(resolved));
    resolved.readAt = now;
  }
  return resolved.credential;
}
