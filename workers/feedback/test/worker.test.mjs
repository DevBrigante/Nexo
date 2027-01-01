import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';

import worker, {
  MAX_BODY_BYTES,
  MAX_SCREENSHOT_BYTES,
  createHandler,
  createMemoryStore,
  makeTitle,
  sanitizeMarkdown,
  sanitizeTitle,
} from '../src/index.js';

const env = { GITHUB_TOKEN: 'secret-token-value', GITHUB_REPO: 'example-owner/example-private' };
const PNG = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4]);
const JPEG = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4, 5, 6, 7, 8]);
const WEBP = Buffer.from('RIFF\x08\0\0\0WEBPVP8 ', 'latin1');

let calls;
let clock;
let failures;
let handler;

async function fakeFetch(url, init) {
  calls.push({ url, method: init.method, headers: init.headers, body: JSON.parse(init.body) });
  const failure = failures.shift();
  if (failure instanceof Error) throw failure;
  if (failure) return new Response(`{"message":"${env.GITHUB_REPO} ${env.GITHUB_TOKEN}"}`, { status: failure });
  const path = url.split('/contents/')[1];
  return Response.json(path ? { content: { html_url: `https://example.test/blob/main/${path}` } } : {}, { status: 201 });
}

beforeEach(() => {
  calls = [];
  failures = [];
  clock = Date.parse('2026-05-10T12:00:00Z');
  handler = createHandler({ fetch: fakeFetch, now: () => clock });
});

const feedback = (changes = {}) => ({
  clientRequestId: crypto.randomUUID(),
  title: 'Canvas freezes',
  description: 'It stops when I zoom.',
  appVersion: '1.0.0',
  appBuild: '42',
  macOSVersion: '15.1',
  screenshot: null,
  ...changes,
});

const image = (bytes, contentType = 'image/png') => ({ contentType, base64: bytes.toString('base64') });

async function post(payload, { ip = '203.0.113.1', path = '/feedback', method = 'POST', headers, vars = env } = {}) {
  const request = new Request(`https://worker.test${path}`, {
    method,
    headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': ip, ...headers },
    body: method === 'GET' ? undefined : typeof payload === 'string' ? payload : JSON.stringify(payload),
  });
  const response = await handler.fetch(request, vars);
  return { status: response.status, body: await response.json() };
}

test('creates an issue without a screenshot', async () => {
  assert.deepEqual(await post(feedback()), { status: 201, body: { ok: true } });
  assert.equal(calls.length, 1);
  const [{ url, method, headers, body }] = calls;
  assert.equal(url, 'https://api.github.com/repos/example-owner/example-private/issues');
  assert.equal(method, 'POST');
  assert.equal(headers.Authorization, `Bearer ${env.GITHUB_TOKEN}`);
  assert.equal(body.title, '[Feedback] Canvas freezes');
  assert.deepEqual(body.labels, ['feedback', 'triagem']);
  assert.match(body.body, /## Descrição\n\nIt stops when I zoom\\\./);
  assert.match(body.body, /Nexo: 1\\\.0\\\.0 \(build 42\)\n- macOS: 15\\\.1/);
  assert.doesNotMatch(body.body, /203|## Print/);
});

test('accepts the root path, a charset and custom labels', async () => {
  const result = await post(feedback(), {
    path: '/',
    headers: { 'Content-Type': 'application/json; charset=utf-8' },
    vars: { ...env, FEEDBACK_LABELS: 'one, two' },
  });
  assert.equal(result.status, 201);
  assert.deepEqual(calls[0].body.labels, ['one', 'two']);
});

for (const [contentType, bytes, extension] of [
  ['image/png', PNG, 'png'],
  ['image/jpeg', JPEG, 'jpg'],
  ['image/webp', WEBP, 'webp'],
]) {
  test(`uploads a ${extension} screenshot and then creates the issue`, async () => {
    assert.equal((await post(feedback({ screenshot: image(bytes, contentType) }))).status, 201);
    assert.deepEqual(calls.map((call) => call.method), ['PUT', 'POST']);
    const path = calls[0].url.split('/contents/')[1];
    assert.match(path, new RegExp(`^attachments/2026-05/[0-9a-f-]{36}\\.${extension}$`));
    assert.equal(calls[0].body.content, bytes.toString('base64'));
    assert.ok(calls[1].body.body.includes(`![Print](https://example.test/blob/main/${path}?raw=true)`));
  });
}

test('makes a title from the description', async () => {
  await post(feedback({ title: '   ', description: '  First line here\nsecond line' }));
  assert.equal(calls[0].body.title, '[Feedback] First line here');
  const long = makeTitle('word '.repeat(40));
  assert.ok([...long].length <= 73 && long.endsWith('word…'));
});

test('rejects other methods and paths', async () => {
  assert.equal((await post(null, { method: 'GET' })).status, 405);
  assert.equal((await post(feedback(), { method: 'PUT' })).status, 405);
  assert.equal((await post(feedback(), { path: '/other' })).status, 404);
});

test('rejects a wrong content type and broken JSON', async () => {
  assert.equal((await post(feedback(), { headers: { 'Content-Type': 'text/plain' } })).status, 415);
  assert.deepEqual(await post('{nope'), { status: 400, body: { error: 'invalid_json' } });
  assert.equal((await post('[]')).body.field, 'body');
});

test('rejects invalid fields', async () => {
  for (const [field, value] of [
    ['clientRequestId', 'not-a-uuid'],
    ['clientRequestId', '00000000-0000-1000-8000-000000000000'],
    ['description', '   '],
    ['description', 'a'.repeat(4001)],
    ['description', 12],
    ['title', 'a'.repeat(121)],
    ['title', {}],
    ['appVersion', '1.0\n2'],
    ['appBuild', 'a'.repeat(33)],
    ['macOSVersion', undefined],
  ]) {
    const result = await post(feedback({ [field]: value }));
    assert.deepEqual(result, { status: 400, body: { error: 'invalid_request', field } }, field);
  }
  assert.equal(calls.length, 0);
});

test('counts code points at the field limits', async () => {
  assert.equal((await post(feedback({ title: '🙂'.repeat(120), description: '🙂'.repeat(4000) }))).status, 201);
});

test('accepts a screenshot of exactly 5 MB and refuses one byte more', async () => {
  const exact = Buffer.alloc(MAX_SCREENSHOT_BYTES);
  PNG.copy(exact);
  // Swift escapes every slash in JSON.
  const payload = JSON.stringify(feedback({ screenshot: image(exact) })).replaceAll('/', '\\/');
  assert.equal((await post(payload)).status, 201);
  const over = Buffer.concat([exact, Buffer.alloc(1)]);
  assert.deepEqual(await post(feedback({ screenshot: image(over) })), {
    status: 413,
    body: { error: 'screenshot_too_large' },
  });
});

test('refuses a body over the limit', async () => {
  const result = await post(feedback({ padding: 'a'.repeat(MAX_BODY_BYTES) }));
  assert.deepEqual(result, { status: 413, body: { error: 'payload_too_large' } });
});

test('refuses false magic bytes and broken base64', async () => {
  for (const screenshot of [
    image(JPEG, 'image/png'),
    image(PNG, 'image/jpeg'),
    image(Buffer.from('RIFF\x08\0\0\0WAVEfmt ', 'latin1'), 'image/webp'),
    image(Buffer.from('RIFF\xff\xff\0\0WEBPVP8 ', 'latin1'), 'image/webp'),
    image(Buffer.from('plain text, not an image')),
    image(PNG, 'image/gif'),
    { contentType: 'image/png', base64: `${PNG.toString('base64').slice(0, -4)}!!!!` },
    { contentType: 'image/png', base64: `data:image/png;base64,${PNG.toString('base64')}` },
    { contentType: 'image/png', base64: '' },
    'image',
  ]) {
    const result = await post(feedback({ screenshot }));
    assert.deepEqual(result, { status: 400, body: { error: 'invalid_screenshot' } });
  }
  assert.equal(calls.length, 0);
});

test('neutralizes mentions, references, HTML, links and blocks', async () => {
  await post(
    feedback({
      title: '<b>@someone</b> #12',
      description: '@someone see #12 and GH-3 <img src=x>\n```\n[x](javascript:alert(1))\nhttps://bad.test www.bad.test',
    }),
  );
  const { title, body } = calls[0].body;
  const description = body.split('## Versão')[0];
  assert.doesNotMatch(title, /[<>]|@s|#1/);
  assert.doesNotMatch(description, /@s|#1|GH-3|<|```|\]\(|:\/\/|www\./);
  assert.match(description, /&lt;img/);
  assert.equal(sanitizeTitle('a\n@b'), 'a @\u200Bb');
  assert.equal(sanitizeMarkdown('    code'), '\u00A0\u00A0\u00A0\u00A0code');
});

test('limits each address to 3 an hour and 10 a day', async () => {
  for (let index = 0; index < 3; index += 1) assert.equal((await post(feedback())).status, 201);
  assert.deepEqual(await post(feedback()), { status: 429, body: { error: 'rate_limited' } });
  assert.equal((await post(feedback(), { ip: '203.0.113.2' })).status, 201);
  for (let index = 3; index < 10; index += 1) {
    if (index % 3 === 0) clock += 3_600_001;
    assert.equal((await post(feedback())).status, 201, `submission ${index + 1}`);
  }
  clock += 3_600_001;
  assert.equal((await post(feedback())).status, 429);
  clock += 24 * 3_600_000;
  assert.equal((await post(feedback())).status, 201);
});

test('a burst from one address does not pass the limit', async () => {
  const results = await Promise.all(Array.from({ length: 8 }, () => post(feedback())));
  assert.equal(results.filter((result) => result.status === 201).length, 3);
});

test('stops everyone at the global limit of the day', async () => {
  for (let index = 0; index < 50; index += 1) {
    assert.equal((await post(feedback(), { ip: `198.51.100.${index}` })).status, 201);
  }
  assert.equal((await post(feedback(), { ip: '192.0.2.1' })).status, 429);
  clock += 12 * 3_600_000;
  assert.equal((await post(feedback(), { ip: '192.0.2.1' })).status, 201);
});

test('takes the global limit from the environment', async () => {
  const vars = { ...env, DAILY_GLOBAL_LIMIT: '1' };
  assert.equal((await post(feedback(), { vars })).status, 201);
  assert.equal((await post(feedback(), { vars, ip: '192.0.2.1' })).status, 429);
});

test('shares limits and repeats through KV, and stores no address', async () => {
  const store = createMemoryStore(() => clock);
  const written = [];
  const kv = {
    get: store.get,
    async put(key, value, options) {
      written.push(`${key} ${value}`);
      await store.put(key, value, options);
    },
  };
  const vars = { ...env, RATE_LIMIT_KV: kv, IP_HASH_SALT: 'salt', IP_HOURLY_LIMIT: '1' };
  const payload = feedback();
  assert.equal((await post(payload, { vars })).status, 201);
  handler = createHandler({ fetch: fakeFetch, now: () => clock });
  assert.equal((await post(payload, { vars })).status, 200);
  assert.equal((await post(feedback(), { vars })).status, 429);
  assert.equal(calls.length, 1);
  assert.doesNotMatch(written.join('\n'), /203\.0\.113/);
});

test('answers unavailable when KV cannot be read and still works when it cannot be written', async () => {
  const fail = async () => {
    throw new Error('down');
  };
  const unreadable = await post(feedback(), { vars: { ...env, RATE_LIMIT_KV: { get: fail, put: fail } } });
  assert.deepEqual(unreadable, { status: 503, body: { error: 'unavailable' } });
  const unwritable = await post(feedback(), { vars: { ...env, RATE_LIMIT_KV: { get: async () => null, put: fail } } });
  assert.equal(unwritable.status, 201);
});

test('creates one issue for a repeated request and refuses another content', async () => {
  const payload = feedback({ screenshot: image(PNG) });
  assert.equal((await post(payload)).status, 201);
  assert.deepEqual(await post(payload), { status: 200, body: { ok: true } });
  const conflict = { status: 409, body: { error: 'request_id_conflict' } };
  assert.deepEqual(await post({ ...payload, description: 'Other' }), conflict);
  assert.deepEqual(await post({ ...payload, screenshot: image(Buffer.concat([PNG, PNG])) }), conflict);
  assert.deepEqual(await post({ ...payload, screenshot: null }), conflict);
  assert.equal(calls.length, 2);
  clock += 15 * 60_000 + 1;
  assert.equal((await post(payload)).status, 201);
});

test('does not create two issues for copies that arrive together', async () => {
  const payload = feedback();
  const entered = Promise.withResolvers();
  const gate = Promise.withResolvers();
  handler = createHandler({
    fetch: async (...args) => {
      entered.resolve();
      await gate.promise;
      return fakeFetch(...args);
    },
    now: () => clock,
  });
  const first = post(payload);
  await entered.promise;
  const second = await post(payload);
  assert.deepEqual(second, { status: 503, body: { error: 'in_progress' } });
  gate.resolve();
  assert.equal((await first).status, 201);
  assert.equal(calls.length, 1);
});

test('hides what GitHub says and allows a retry', async (context) => {
  const logged = context.mock.method(console, 'error', () => {});
  for (const failure of [401, 404, 422, 500, new Error(`no route to ${env.GITHUB_REPO}`)]) {
    failures = [failure];
    const result = await post(feedback(), { ip: crypto.randomUUID() });
    assert.deepEqual(result, { status: 502, body: { error: 'upstream_error' } });
  }
  const output = JSON.stringify(logged.mock.calls.map((call) => call.arguments));
  assert.doesNotMatch(output, /secret-token-value|example-/);

  const payload = feedback({ screenshot: image(PNG) });
  failures = [undefined, 500];
  assert.equal((await post(payload)).status, 502);
  assert.equal((await post(payload)).status, 201);
});

test('creates no issue when GitHub gives no usable address for the screenshot', async (context) => {
  context.mock.method(console, 'error', () => {});
  for (const answer of ['{}', 'not json', '{"content":{"html_url":7}}', '{"content":{"html_url":"http://example.test/a"}}']) {
    const methods = [];
    handler = createHandler({
      fetch: async (url, init) => {
        methods.push(init.method);
        return new Response(answer, { status: 201 });
      },
    });
    const result = await post(feedback({ screenshot: image(PNG) }));
    assert.deepEqual(result, { status: 502, body: { error: 'upstream_error' } }, answer);
    assert.deepEqual(methods, ['PUT']);
  }
});

test('refuses to work without configuration', async () => {
  const repositories = ['../user', 'owner/..', 'owner/.'].map((name) => ({ ...env, GITHUB_REPO: name }));
  for (const vars of [{}, { GITHUB_TOKEN: 'x' }, ...repositories]) {
    assert.deepEqual(await post(feedback(), { vars }), { status: 503, body: { error: 'not_configured' } });
  }
  assert.equal(calls.length, 0);
});

test('the default export is a Worker that finishes the work of a cancelled request', async () => {
  const waited = [];
  const response = await worker.fetch(new Request('https://worker.test/feedback'), env, {
    waitUntil: (work) => waited.push(work),
  });
  assert.equal(response.status, 405);
  assert.equal(waited.length, 1);
});
