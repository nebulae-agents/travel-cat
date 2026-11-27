import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { once } from 'node:events';
const runner = process.env.AGENTX_PI_RUNNER ?? new URL('./runner.mjs', import.meta.url).pathname;
const secret = 'private-test-key-never-log';
function run(payload, { timeout = 2000, signal, stream = false } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, stream ? [runner, '--stream-loopback'] : [runner], { env: { PATH: '/usr/bin:/bin', AGENTX_PI_TIMEOUT_MS: String(timeout) }, signal });
    let out = '', err = '';
    child.stdout.on('data', x => { out += x; }); child.stderr.on('data', x => { err += x; });
    child.on('error', reject);
    child.on('close', code => resolve({ code, out, err, value: (() => { try { return JSON.parse(out); } catch { return null; } })() }));
    child.stdin.on('error', () => {});
    child.stdin.end(typeof payload === 'string' ? payload : JSON.stringify(payload));
  });
}
async function fixture(handler, body) {
  const server = http.createServer(handler);
  server.listen(0, '127.0.0.1'); await once(server, 'listening');
  try { return await body(`http://127.0.0.1:${server.address().port}/v1`); }
  finally { server.closeAllConnections(); await new Promise(resolve => server.close(resolve)); }
}
function request(baseURL, model = 'new/model-a') {
  return { version: 1, baseURL, model, secret, metadata: { contextLength: 131072 }, messages: [
    { role: 'system', content: 'You are helpful.' }, { role: 'user', content: 'old question' },
    { role: 'assistant', content: 'old answer' }, { role: 'user', content: 'next question' }
  ] };
}
function sse(res, delta = { content: 'hello world' }, finish = 'stop') {
  res.writeHead(200, { 'content-type': 'text/event-stream' });
  res.end(`data: ${JSON.stringify({ id: 'local', object: 'chat.completion.chunk', choices: [{ index: 0, delta, finish_reason: null }] })}\n\ndata: ${JSON.stringify({ id: 'local', choices: [{ index: 0, delta: {}, finish_reason: finish }] })}\n\ndata: [DONE]\n\n`);
}
test('official Pi agent sends preserved history and newly selected dynamic models', async () => {
  const seen = [];
  await fixture(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    seen.push({ path: req.url, auth: req.headers.authorization, body: JSON.parse(raw) }); sse(res);
  }, async base => {
    for (const model of ['new/model-a', 'brand-new/model-b']) {
      const result = await run(request(base, model));
      assert.deepEqual(result.value, { version: 1, ok: true, text: 'hello world' }); assert.equal(result.err, '');
    }
  });
  assert.equal(seen.length, 2);
  for (let i = 0; i < 2; i++) {
    assert.equal(seen[i].body.model, ['new/model-a', 'brand-new/model-b'][i]);
    assert.equal(seen[i].path, '/v1/chat/completions'); assert.equal(seen[i].auth, `Bearer ${secret}`);
    assert.deepEqual(seen[i].body.messages.map(x => typeof x.content === 'string' ? x.content : x.content.map(c => c.text).join('')), ['You are helpful.', 'old question', 'old answer', 'next question']);
    assert.equal(seen[i].body.tools, undefined); assert.ok((seen[i].body.max_tokens ?? seen[i].body.max_completion_tokens) <= 1024);
  }
});
test('invalid input and unsafe endpoints are bounded and redacted', async () => {
  for (const data of ['{broken', 'x'.repeat(1_048_577), { ...request('https://openrouter.ai/api/v1'), secret: '' },
    ...['http://remote.test/v1', 'https://u:p@openrouter.ai/api/v1', 'https://openrouter.ai/api/v1?q=1', 'https://openrouter.ai/api/v1#', 'https://evil.test/v1'].map(base => request(base)),
    { ...request('http://127.0.0.1:1/v1'), messages: [{ role: 'tool', content: secret }] }]) {
    const result = await run(data);
    assert.equal(result.value?.ok, false); assert.equal(result.err, ''); assert.ok(!result.out.includes(secret));
    assert.ok(['invalid_request', 'missing_credential'].includes(result.value.code)); assert.ok(result.out.length < 200);
  }
});
test('provider errors, malformed streams, redirects, and tools never become successful replies', async () => {
  for (const mode of ['error', 'malformed', 'redirect', 'tool', 'length']) {
    let count = 0;
    await fixture((req, res) => {
      count++;
      if (mode === 'error') { res.writeHead(401); res.end(secret); }
      if (mode === 'malformed') { res.writeHead(200, { 'content-type': 'text/event-stream' }); res.end('data: not-json\n\n'); }
      if (mode === 'redirect') { res.writeHead(302, { location: '/leak' }); res.end(); }
      if (mode === 'tool') sse(res, { tool_calls: [{ index: 0, id: 'x', type: 'function', function: { name: 'dangerous', arguments: '{}' } }] }, 'tool_calls');
      if (mode === 'length') sse(res, { content: 'partial' }, 'length');
    }, async base => {
      const result = await run(request(base)); assert.equal(result.value?.ok, false, mode);
      assert.equal(result.err, ''); assert.ok(!result.out.includes(secret));
    });
    assert.equal(count, 1, mode);
  }
});
test('timeout aborts outstanding network request and exits', async () => {
  await fixture(() => {}, async base => {
    const start = Date.now(); const result = await run(request(base), { timeout: 80 });
    assert.equal(result.value?.code, 'timeout'); assert.ok(Date.now() - start < 2000);
  });
});
test('termination aborts pending request without outputting credential', async () => {
  await fixture(() => {}, async base => {
    const child = spawn(process.execPath, [runner], { env: {} }); let out = '', err = '';
    child.stdout.on('data', x => { out += x; }); child.stderr.on('data', x => { err += x; });
    const closed = once(child, 'close'); child.stdin.end(JSON.stringify(request(base)));
    await new Promise(resolve => setTimeout(resolve, 200)); child.kill('SIGTERM'); await closed;
    assert.ok(!out.includes(secret)); assert.equal(err, '');
  });
});

test('escaped text cannot exceed the stdout envelope bound or reflect a credential', async () => {
  for (const text of ['\x01'.repeat(24000), secret, 'x'.repeat(70000)]) {
    await fixture((req, res) => sse(res, { content: text }), async base => {
      const result = await run(request(base));
      assert.equal(result.value?.ok, false);
      assert.ok(Buffer.byteLength(result.out) <= 131072);
      assert.ok(!result.out.includes(secret));
    });
  }
});

test('opt-in Pi sends visible text before completion and only provider-reported usage', async () => {
  for (const usage of [undefined, { prompt_tokens: 9, completion_tokens: 2 }, { prompt_tokens: 0, completion_tokens: 0 }, { prompt_tokens: 9 }]) {
    let finish;
    await fixture(async (req, res) => {
      let raw = ''; for await (const chunk of req) raw += chunk;
      assert.equal(req.headers.authorization, undefined);
      assert.equal(JSON.parse(raw).stream_options.include_usage, true);
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      const write = obj => res.write('data: ' + JSON.stringify(obj) + '\n\n');
      const choice = (delta, finish_reason = null) => write({ choices: [{ index: 0, delta, finish_reason }] });
      finish = () => {
        choice({ content: '二' }, 'stop');
        if (usage) write({ choices: [], usage });
        res.end('data: [DONE]\n\n');
      };
      choice({ reasoning_content: 'hidden', content: '一' });
    }, async base => {
      const child = spawn(process.execPath, [runner, '--stream-loopback'], { env: { AGENTX_PI_TIMEOUT_MS: '2000' } });
      const closed = once(child, 'close');
      const frames = [];
      child.stdin.end(JSON.stringify({ ...request(base), secret: '' }));
      for await (const line of createInterface({ input: child.stdout })) {
        const value = JSON.parse(line);
        frames.push(value);
        if (value.event === 'text' && frames.length === 1) finish();
      }
      const [code] = await closed;
      assert.equal(code, 0);
      const expected = [{ event: 'text', text: '一' }, { event: 'text', text: '二' }];
      if (Number.isInteger(usage?.completion_tokens)) expected.push({ event: 'usage', input: usage.prompt_tokens, output: usage.completion_tokens });
      expected.push({ version: 1, ok: true, text: '一二' });
      assert.deepEqual(frames, expected);
    });
  }
});

test('streaming rejects credentials and external endpoints before any progress', async () => {
  for (const payload of [request('http://127.0.0.1:1/v1'), { ...request('https://openrouter.ai/api/v1'), secret: '' }]) {
    const result = await run(payload, { stream: true });
    assert.deepEqual(result.value, { version: 1, ok: false, code: 'invalid_request' });
    assert.equal(result.err, '');
  }
});
test('streaming never emits tool arguments or thinking as text', async () => {
  await fixture((req, res) => sse(res, {
    reasoning_content: 'private reasoning',
    tool_calls: [{ index: 0, id: 'x', type: 'function', function: { name: 'tool', arguments: 'private arguments' } }]
  }, 'tool_calls'), async base => {
    const result = await run({ ...request(base), secret: '' }, { stream: true });
    assert.deepEqual(result.value, { version: 1, ok: false, code: 'tools_disabled' });
    assert.equal(result.err, '');
  });
});

test('gateway mode sends only the temporary token and configured output limit', async () => {
  const token = 'a'.repeat(72);
  let seen;
  await fixture(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    seen = { auth: req.headers.authorization, body: JSON.parse(raw) };
    sse(res);
  }, async base => {
    const payload = { ...request(base), secret: '', gatewayToken: token, maxOutputTokens: 7, timeoutSeconds: 2 };
    const result = await run(payload, { stream: true });
    const lines = result.out.trim().split('\n').map(line => JSON.parse(line));
    assert.equal(lines.at(-1).ok, true);
    assert.equal(seen.auth, `Bearer ${token}`);
    assert.equal(seen.body.max_tokens ?? seen.body.max_completion_tokens, 7);
    assert.ok(!result.out.includes(token));
  });
  const bad = { ...request('https://openrouter.ai/api/v1'), gatewayToken: token, maxOutputTokens: 7, timeoutSeconds: 2 };
  const result = await run(bad, { stream: true });
  assert.equal(result.value?.code, 'invalid_request');
});

test('gateway reports measured usage before a later upstream stream failure', async () => {
  await fixture((req, res) => {
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    res.end('data: {"choices":[{"index":0,"delta":{"content":"partial"},"finish_reason":null}]}\n\n' +
      'data: {"choices":[],"usage":{"prompt_tokens":11,"completion_tokens":3}}\n\n' +
      'data: not-json\n\n');
  }, async base => {
    const result = await run({ ...request(base), secret: '', gatewayToken: 'a'.repeat(72), maxOutputTokens: 7, timeoutSeconds: 2 }, { stream: true });
    const frames = result.out.trim().split('\n').map(JSON.parse);
    assert.equal(frames.at(-1).ok, false);
    assert.ok(frames.some(frame => frame.event === 'usage' && frame.input === 11 && frame.output === 3));
  });
});

test('host tools wait for approval then continue with a fresh model capability and cumulative usage', async () => {
  const first = 'a'.repeat(72), second = 'b'.repeat(72), callback = 'c'.repeat(72);
  let turns = 0, polls = 0;
  await fixture(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    if (req.url === '/v1/tools') {
      assert.equal(req.headers.authorization, `Bearer ${callback}`);
      assert.deepEqual(body, { id: 'call_1', tool: 'write_file', arguments: { path: 'state/note', text: 'approved text' } });
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(++polls === 1 ? { state: 'pending', approvalID: 'approval-1' } : { state: 'completed', text: 'Written 13 UTF-8 bytes.' }));
      return;
    }
    turns++;
    assert.equal(req.headers.authorization, `Bearer ${turns === 1 ? first : second}`);
    assert.equal(body.tools.length, 2);
    res.writeHead(200, { 'content-type': 'text/event-stream', 'x-agentx-next-token': second });
    const delta = turns === 1 ? { content: 'Planning. ', tool_calls: [{ index: 0, id: 'call_1', type: 'function', function: { name: 'write_file', arguments: JSON.stringify({ path: 'state/note', text: 'approved text' }) } }] } : { content: 'Owner approved and write completed.' };
    if (turns === 2) assert.ok(body.messages.some(x => x.role === 'tool' && x.content.includes('Written')));
    for (const frame of [{ choices: [{ index: 0, delta, finish_reason: null }] },
      { choices: [{ index: 0, delta: {}, finish_reason: turns === 1 ? 'tool_calls' : 'stop' }] },
      { choices: [], usage: { prompt_tokens: 10, completion_tokens: 2 } }]) res.write(`data: ${JSON.stringify(frame)}\n\n`);
    res.end('data: [DONE]\n\n');
  }, async base => {
    const result = await run({ ...request(base), secret: '', gatewayToken: first, toolToken: callback, toolsVersion: 1, runTimeoutSeconds: 300, maxOutputTokens: 100, timeoutSeconds: 10 }, { stream: true });
    const frames = result.out.trim().split('\n').map(JSON.parse);
    assert.deepEqual(frames.at(-1), { version: 1, ok: true, text: 'Planning. Owner approved and write completed.' });
    assert.deepEqual(frames.filter(x => x.event === 'usage'), [{ event: 'usage', input: 10, output: 2 }, { event: 'usage', input: 20, output: 4 }]);
    assert.equal(result.err, '');
  });
  assert.equal(turns, 2); assert.equal(polls, 2);
});
