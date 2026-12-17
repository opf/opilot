// Plain-Node test for server.js's models.json generation and model-id
// validation. No test framework (the repo has none for JS): run with
// `node test/js/models_json_test.js`.
//
// The generated file is what points pi at a self-hosted upstream. Nothing else
// checks it — a wrong provider name or a missing compat flag surfaces as an
// opaque pi start-up error three layers away.
const assert = require('assert');
const { buildModelsJson, buildOpenRouterModels, providerPrefix, MODEL_RE, SESSION_ID_RE, ALLOWED_TOOL_GRANTS, expandGrant, mcpServerConfigs } = require('../../harness/server.js');
const MCP_SERVERS = require('../../gateways/mcp-ops.json');

let failures = 0;
function test(name, fn) {
  try {
    fn();
    console.log(`PASS ${name}`);
  } catch (e) {
    failures++;
    console.log(`FAIL ${name}\n  ${e.message}`);
  }
}

const only = obj => {
  const names = Object.keys(obj.providers);
  assert.strictEqual(names.length, 1, `expected one provider, got ${names}`);
  return { name: names[0], config: obj.providers[names[0]] };
};

// ── the model id regex ────────────────────────────────────────────────────

test('an Ollama-style id with a colon is accepted', () => {
  // The colon was missing from the character class, so every Ollama tag was
  // rejected as "malformed model". Every id below is a real-world shape.
  for (const id of ['local/qwen2.5-coder:7b', 'local/gpt-oss:20b', 'selfhosted/llama3.1:8b']) {
    assert.ok(MODEL_RE.test(id), `${id} should be accepted`);
  }
});

test('the existing OpenRouter slugs still pass', () => {
  for (const id of ['openrouter/anthropic/claude-sonnet-5', 'openrouter/anthropic/claude-haiku-4.5']) {
    assert.ok(MODEL_RE.test(id), `${id} should be accepted`);
  }
});

test('the regex still refuses anything that could smuggle a CLI arg', () => {
  for (const bad of ['-rf /tmp', 'a b', '--model', '', 'a;b', 'a|b', 'a$b']) {
    assert.ok(!MODEL_RE.test(bad), `${JSON.stringify(bad)} must be refused`);
  }
});

test('session ids follow pi --session-id: UUIDs pass, flags and edge punctuation do not', () => {
  for (const id of ['01a0f6fa-d39e-7158-8f6c-05b64050ed2c', 'a', 'wp.42_x']) {
    assert.ok(SESSION_ID_RE.test(id), `${id} should be accepted`);
  }
  for (const bad of ['-x', '--fork', 'a-', '_a', 'a b', '', 'x'.repeat(129)]) {
    assert.ok(!SESSION_ID_RE.test(bad), `${JSON.stringify(bad)} must be refused`);
  }
});

test('the tool-grant allowlist still matches harness.rb', () => {
  // ALLOWED_TOOL_GRANTS duplicates what Harness.tools_for builds in
  // lib/opilot/harness.rb and carries a "must stay in sync" comment with
  // nothing enforcing it. This does not close that gap, but it does pin the
  // current values — and the size assertion is the tripwire: a new grant fails
  // here until someone updates it deliberately, which is what you want on a
  // security allowlist.
  const base = 'read,grep,find,ls,bash';
  const impl = `${base},write,edit`;
  for (const prefix of [base, impl]) {
    assert.ok(ALLOWED_TOOL_GRANTS.has(prefix), prefix);
    assert.ok(ALLOWED_TOOL_GRANTS.has(`${prefix},op_query`));
    assert.ok(ALLOWED_TOOL_GRANTS.has(`${prefix},gh_query`));
    // op_query before gh_query — the order Harness.tools_for emits.
    assert.ok(ALLOWED_TOOL_GRANTS.has(`${prefix},op_query,gh_query`));
  }
  assert.strictEqual(ALLOWED_TOOL_GRANTS.size, 8);
});

test('a grant token expands to exactly the allowed MCP tools of its server', () => {
  // --tools filters MCP tools too, so these names are the whole of what pi
  // registers from mcp-gw; a tool the gateway would refuse is never offered.
  const { tools, servers } = expandGrant('read,grep,find,ls,bash,op_query,gh_query');
  const names = tools.split(',');
  assert.deepStrictEqual(servers, ['openproject', 'github']);
  assert.deepStrictEqual(names.slice(0, 5), ['read', 'grep', 'find', 'ls', 'bash']);
  assert.ok(names.includes('mcp__openproject__search_work_packages'));
  assert.ok(names.includes('mcp__github__pull_request_read'));
  assert.strictEqual(names.length, 5 + MCP_SERVERS.openproject.ops.length + MCP_SERVERS.github.ops.length);
  assert.ok(!names.some(n => /create|update|delete/.test(n)), 'no write tool');
});

test('every expanded MCP name is one pi keeps as is', () => {
  // pi replaces anything outside [A-Za-z0-9_] and hash-suffixes a name over 64
  // characters; a name it changed would never match the --tools grant.
  for (const name of expandGrant('read,op_query,gh_query').tools.split(',')) {
    assert.ok(/^[A-Za-z0-9_]{1,64}$/.test(name), name);
  }
});

test('the server configs point at mcp-gw, and there are none without it', () => {
  const env = { OPILOT_MCP_GW_URL: 'http://mcp-gw:47293', OPILOT_GW_TOKEN: 't' };
  const [op, gh] = mcpServerConfigs(['openproject', 'github'], env);
  assert.strictEqual(op.config.url, 'http://mcp-gw:47293/mcp');
  assert.strictEqual(gh.config.url, 'http://mcp-gw:47293/gh/mcp');
  assert.deepStrictEqual(op.config.headers, { Authorization: 'Bearer t' });
  assert.strictEqual(op.config.exposure, 'direct');
  assert.deepStrictEqual(mcpServerConfigs(['openproject'], {}), []);
});

test('a grant without an MCP token names no server', () => {
  assert.deepStrictEqual(expandGrant('read,grep,find,ls,bash,write,edit'),
    { tools: 'read,grep,find,ls,bash,write,edit', servers: [] });
});

// ── copy versus generate ──────────────────────────────────────────────────

test('the provider prefix is the one signal deciding copy versus generate', () => {
  assert.strictEqual(providerPrefix('openrouter/anthropic/claude-sonnet-5'), 'openrouter');
  assert.strictEqual(providerPrefix('local/qwen2.5-coder:7b'), 'local');
  assert.strictEqual(providerPrefix('no-prefix'), '');
});

test('the generated provider is named after the prefix the operator chose', () => {
  const { name } = only(buildModelsJson({
    OPILOT_MODEL_HEAVY: 'selfhosted/qwen2.5-coder:7b',
    OPILOT_MODEL_LIGHT: 'selfhosted/qwen2.5-coder:7b',
  }));
  assert.strictEqual(name, 'selfhosted');
});

// ── the generated body ────────────────────────────────────────────────────

test('ids lose the prefix, and heavy/light collapse when they are the same model', () => {
  const { config } = only(buildModelsJson({
    OPILOT_MODEL_HEAVY: 'local/qwen2.5-coder:7b',
    OPILOT_MODEL_LIGHT: 'local/qwen2.5-coder:7b',
  }));
  assert.deepStrictEqual(config.models, [{ id: 'qwen2.5-coder:7b' }]);
});

test('two different models produce two entries, heavy first', () => {
  const { config } = only(buildModelsJson({
    OPILOT_MODEL_HEAVY: 'local/qwen2.5-coder:32b',
    OPILOT_MODEL_LIGHT: 'local/qwen2.5-coder:7b',
  }));
  assert.deepStrictEqual(config.models, [{ id: 'qwen2.5-coder:32b' }, { id: 'qwen2.5-coder:7b' }]);
});

test('baseUrl is inference-gw, never the model server directly', () => {
  // The harness has no other route out, and inference-gw re-applies the upstream's
  // own path prefix — hence /v1 here whatever the upstream serves.
  const { config } = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m' }));
  assert.strictEqual(config.baseUrl, 'http://inference-gw:47292/v1');
  assert.strictEqual(config.apiKey, '$OPILOT_GW_TOKEN');
});

test('anthropic-messages takes the bare inference-gw address', () => {
  // The Anthropic SDK appends /v1/messages itself; /v1 here would make /v1/v1.
  const { config } = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'anthropic/m', OPILOT_MODEL_API: 'anthropic-messages' }));
  assert.strictEqual(config.baseUrl, 'http://inference-gw:47292');
});

test('openai-completions is the default and carries the compat pair', () => {
  // Mandatory, not optional: Ollama, vLLM and SGLang understand neither the
  // developer role nor reasoning_effort.
  const { config } = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m' }));
  assert.strictEqual(config.api, 'openai-completions');
  assert.deepStrictEqual(config.compat, {
    supportsDeveloperRole: false, supportsReasoningEffort: false,
  });
});

test('a non-default protocol omits the compat pair', () => {
  // Those two flags are openai-completions concepts; the other protocols have
  // their own compat keys and would be confused by these.
  for (const api of ['anthropic-messages', 'google-generative-ai', 'openai-responses']) {
    const { config } = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m', OPILOT_MODEL_API: api }));
    assert.strictEqual(config.api, api);
    assert.strictEqual('compat' in config, false, `${api} should not carry openai compat flags`);
  }
});

test('contextWindow appears only when configured', () => {
  const without = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m' }));
  assert.deepStrictEqual(without.config.models, [{ id: 'm' }]);

  const with_ = only(buildModelsJson({
    OPILOT_MODEL_HEAVY: 'local/m', OPILOT_MODEL_CONTEXT_WINDOW: '262144',
  }));
  assert.deepStrictEqual(with_.config.models, [{ id: 'm', contextWindow: 262144 }]);

  // A junk value falls back to pi's own default rather than emitting NaN.
  const junk = only(buildModelsJson({
    OPILOT_MODEL_HEAVY: 'local/m', OPILOT_MODEL_CONTEXT_WINDOW: 'lots',
  }));
  assert.deepStrictEqual(junk.config.models, [{ id: 'm' }]);
});

test('a self-hosted model only gets image input when the operator says so', () => {
  // pi treats a model with no `input` as text-only and then drops every picture
  // its read tool opens — silently, mid-run. Claiming vision for a text-only
  // server is the opposite failure (the upstream 400s), so this is a flag.
  const off = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m' }));
  assert.deepStrictEqual(off.config.models, [{ id: 'm' }]);

  for (const on of ['1', 'true', 'yes', 'on', 'TRUE']) {
    const { config } = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m', OPILOT_MODEL_VISION: on }));
    assert.deepStrictEqual(config.models, [{ id: 'm', input: ['text', 'image'] }], on);
  }

  for (const off_ of ['0', 'false', 'no', 'off', '']) {
    const { config } = only(buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m', OPILOT_MODEL_VISION: off_ }));
    assert.deepStrictEqual(config.models, [{ id: 'm' }], JSON.stringify(off_));
  }

  // Both knobs at once, in the order pi's schema declares them.
  const both = only(buildModelsJson({
    OPILOT_MODEL_HEAVY: 'local/m', OPILOT_MODEL_CONTEXT_WINDOW: '8192', OPILOT_MODEL_VISION: '1',
  }));
  assert.deepStrictEqual(both.config.models, [{ id: 'm', contextWindow: 8192, input: ['text', 'image'] }]);
});

test('a light model on another provider is ignored rather than mixed in', () => {
  // One generated provider, so a slug from a different one cannot belong to it.
  const { config } = only(buildModelsJson({
    OPILOT_MODEL_HEAVY: 'local/big',
    OPILOT_MODEL_LIGHT: 'openrouter/anthropic/claude-haiku-4.5',
  }));
  assert.deepStrictEqual(config.models, [{ id: 'big' }]);
});

// ── OpenRouter's Claude models on anthropic-messages ─────────────────────

// The shape of pi-ai's providers/data/openrouter.json: keyed by api, then id.
const CATALOG = {
  'anthropic-messages': {
    'chat:anthropic/claude-haiku-4.5': {
      type: 'chat', id: 'anthropic/claude-haiku-4.5', api: 'anthropic-messages', provider: 'openrouter',
      baseUrl: 'https://openrouter.ai/api', input: ['text', 'image'], contextWindow: 200000,
      inputLimits: { images: { resize: { maxWidth: 2000 } } }, compat: { forceAdaptiveThinking: true },
    },
  },
  'openai-completions': {
    'chat:openai/gpt-x': { type: 'chat', id: 'openai/gpt-x', api: 'openai-completions' },
  },
};

test('an anthropic-messages model keeps its api and metadata, with the bare gateway as baseUrl', () => {
  // A models entry inherits nothing, so dropped metadata (`input`) would
  // silently drop pictures.
  assert.deepStrictEqual(buildOpenRouterModels(CATALOG), [{
    id: 'anthropic/claude-haiku-4.5', api: 'anthropic-messages', baseUrl: 'http://inference-gw:47292',
    input: ['text', 'image'], contextWindow: 200000,
    inputLimits: { images: { resize: { maxWidth: 2000 } } }, compat: { forceAdaptiveThinking: true },
  }]);
});

test('other OpenRouter models are left to the provider baseUrl', () => {
  assert.strictEqual(buildOpenRouterModels(CATALOG).some(m => m.id === 'openai/gpt-x'), false);
});

// ── failing loudly ────────────────────────────────────────────────────────

test('bad configuration throws at boot instead of confusing pi later', () => {
  assert.throws(() => buildModelsJson({ OPILOT_MODEL_HEAVY: 'no-prefix' }), /provider prefix/);
  assert.throws(() => buildModelsJson({}), /provider prefix/);
  assert.throws(
    () => buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/m', OPILOT_MODEL_API: 'grpc' }),
    /OPILOT_MODEL_API must be one of/,
  );
  assert.throws(() => buildModelsJson({ OPILOT_MODEL_HEAVY: 'local/' }), /no model id/);
});

console.log(failures === 0 ? '\nall passed' : `\n${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
