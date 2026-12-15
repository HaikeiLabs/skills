const DEFAULT_PREFLIGHT_TIMEOUT_MS = 10_000;

/** Verify that an OpenAI-compatible endpoint advertises the requested model. */
// `apiKey` is sent as the Bearer token (Kei api_key profiles). `label` names
// the endpoint in the error instead of its URL (e.g. "Kei model profile 'x'").
export async function preflightModel({ model, baseUrl, apiKey = '', label = '', timeoutMs = DEFAULT_PREFLIGHT_TIMEOUT_MS, fetchImpl = fetch }) {
  const modelsUrl = `${String(baseUrl ?? '').replace(/\/+$/, '')}/models`;
  const wanted = String(model ?? '(unspecified)');
  let found = [];
  let detail = '';
  try {
    if (!baseUrl) throw new Error('base URL is not set');
    const response = await fetchImpl(modelsUrl, { signal: AbortSignal.timeout(timeoutMs),
      ...(apiKey ? { headers: { Authorization: `Bearer ${apiKey}` } } : {}) });
    // No models listing (Workers AI's OpenAI-compatible API answers 405):
    // ask for one token of the model instead.
    if (response.status === 405) return await completionProbe({ baseUrl, wanted, apiKey, label, timeoutMs, fetchImpl });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const body = await response.json();
    found = Array.isArray(body?.data)
      ? body.data.map((entry) => entry?.id).filter((id) => typeof id === 'string')
      : [];
    const servedModel = wanted.replace(/^eval\//, '');
    // Gemini's OpenAI-compatible API lists ids as models/<id>.
    if (found.includes(wanted) || found.includes(servedModel) || found.includes(`models/${servedModel}`)) return;
    detail = 'requested model is not served';
  } catch (error) {
    if (error?.fromCompletionProbe) throw error;
    detail = error?.name === 'TimeoutError' || error?.name === 'AbortError'
      ? `request timed out after ${timeoutMs} ms`
      : (error?.message || 'request failed').replace(/[\r\n]+/g, ' ');
  }
  const models = found.length ? found.join(', ') : '(none)';
  const where = label ? `${label} /models` : modelsUrl;
  throw new Error(`model preflight failed: GET ${where}; wanted "${wanted}"; models found: ${models}; ${detail}`);
}

// A one-token chat completion proves the endpoint, the key and the model id
// where there is no models listing. A 429 counts as served: the model
// answered, the account is only at its request rate.
async function completionProbe({ baseUrl, wanted, apiKey, label, timeoutMs, fetchImpl }) {
  const url = `${String(baseUrl).replace(/\/+$/, '')}/chat/completions`;
  let detail;
  try {
    const response = await fetchImpl(url, { method: 'POST', signal: AbortSignal.timeout(timeoutMs),
      headers: { 'Content-Type': 'application/json', ...(apiKey ? { Authorization: `Bearer ${apiKey}` } : {}) },
      body: JSON.stringify({ model: wanted.replace(/^eval\//, ''), messages: [{ role: 'user', content: 'ping' }], max_tokens: 1 }) });
    if (response.ok || response.status === 429) return;
    detail = `HTTP ${response.status}`;
  } catch (error) {
    detail = error?.name === 'TimeoutError' || error?.name === 'AbortError'
      ? `request timed out after ${timeoutMs} ms`
      : (error?.message || 'request failed').replace(/[\r\n]+/g, ' ');
  }
  const where = label ? `${label} /chat/completions` : url;
  throw Object.assign(new Error(`model preflight failed: POST ${where}; wanted "${wanted}"; ${detail} (GET /models answered 405)`),
    { fromCompletionProbe: true });
}
