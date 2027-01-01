// Receives feedback from the app and opens an issue in a repository chosen by the owner of the Worker.
//
// HTTP contract: POST /feedback (or POST /), Content-Type: application/json, body up to 7.5 MiB.
//   {
//     "clientRequestId": "<UUID v4>",                  required; reuse it only to retry the same content
//     "title": "<up to 120 characters>",               optional, may be empty or null
//     "description": "<1 to 4000 characters>",         required
//     "appVersion": "1.2.0", "appBuild": "345",        required, up to 32 of [A-Za-z0-9 ._()+-]
//     "macOSVersion": "15.1",                          required, same rule
//     "screenshot": { "contentType": "image/png" | "image/jpeg" | "image/webp", "base64": "..." } | null
//   }
// Characters are Unicode code points, counted after trimming. The image is at most 5,242,880 decoded bytes,
// as standard padded base64 without line breaks or a "data:" prefix. Unknown fields are ignored.
//
// Responses are JSON, { "ok": true } or { "error": "<code>" }:
//   201 created            200 already created (same id and content, within 15 minutes)
//   400 invalid_json, invalid_request (with "field"), invalid_screenshot
//   404 not_found          405 method_not_allowed       409 request_id_conflict (same id, other content)
//   413 payload_too_large, screenshot_too_large         415 unsupported_media_type
//   429 rate_limited       502 upstream_error           503 in_progress, unavailable, not_configured
//   500 internal_error
//
// Environment: GITHUB_TOKEN (secret), GITHUB_REPO ("owner/name"). Optional: FEEDBACK_LABELS (comma separated),
// DAILY_GLOBAL_LIMIT, IP_HOURLY_LIMIT, IP_DAILY_LIMIT, IP_HASH_SALT, and the KV binding RATE_LIMIT_KV.

export const MAX_BODY_BYTES = 7_864_320;
export const MAX_SCREENSHOT_BYTES = 5_242_880;
export const MAX_TITLE_LENGTH = 120;
export const MAX_DESCRIPTION_LENGTH = 4000;
const AUTO_TITLE_LENGTH = 72;

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
const IDEMPOTENCY_WINDOW = 15 * 60_000;
const IN_FLIGHT_TIMEOUT = 60_000;
const GITHUB_TIMEOUT = 20_000;

const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const VERSION = /^[A-Za-z0-9 ._()+-]{1,32}$/;
const REPOSITORY = /^[A-Za-z0-9-]+\/(?!\.{1,2}$)[A-Za-z0-9._-]+$/;
const BASE64 = /^[A-Za-z0-9+/]*={0,2}$/;

const IMAGE_TYPES = {
  'image/png': { extension: 'png', matches: (b) => startsWith(b, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) },
  'image/jpeg': { extension: 'jpg', matches: (b) => startsWith(b, [0xff, 0xd8, 0xff]) },
  'image/webp': {
    extension: 'webp',
    // "RIFF", the size of the rest of the file, "WEBP".
    matches: (b, length) =>
      startsWith(b, [0x52, 0x49, 0x46, 0x46]) &&
      startsWith(b.subarray(8), [0x57, 0x45, 0x42, 0x50]) &&
      new DataView(b.buffer, b.byteOffset).getUint32(4, true) + 8 <= length,
  },
};

class Rejection extends Error {
  constructor(status, code, field) {
    super(code);
    this.status = status;
    this.body = field ? { error: code, field } : { error: code };
  }
}

function startsWith(bytes, prefix) {
  return prefix.every((value, index) => bytes[index] === value);
}

// Removes what has no place in a report: broken surrogates, control characters and direction overrides.
function clean(text) {
  return text
    .toWellFormed()
    .replace(/\r\n?|[\u2028\u2029]/g, '\n')
    .replace(/[\u0000-\u0008\u000B-\u001F\u007F-\u009F\u202A-\u202E\u2066-\u2069]/g, '');
}

const length = (text) => [...text].length;

export function makeTitle(description) {
  const line = description.split('\n', 1)[0].replace(/\s+/g, ' ').trim();
  const points = [...line];
  if (points.length <= AUTO_TITLE_LENGTH) return line;
  const head = points.slice(0, AUTO_TITLE_LENGTH).join('');
  const space = head.lastIndexOf(' ');
  return `${(space > AUTO_TITLE_LENGTH / 2 ? head.slice(0, space) : head).trimEnd()}…`;
}

// A zero width space after these keeps GitHub from mentioning people, linking issues or linking addresses.
const breakReferences = (text) => text.replace(/@|#|:(?=\/\/)|\bwww(?=\.)|\bGH-(?=\d)/gi, '$&\u200B');

export function sanitizeTitle(title) {
  return breakReferences(title.replace(/\s+/g, ' ')).replace(/</g, '‹').replace(/>/g, '›').trim();
}

// Every ASCII punctuation mark is escaped, so the text shows as typed and forms no Markdown or HTML.
export function sanitizeMarkdown(text) {
  const entities = { '&': '&amp;', '<': '&lt;', '>': '&gt;' };
  return (
    breakReferences(text)
      .replace(/[!-/:-@[-`{-~]/g, (mark) => entities[mark] ?? `\\${mark}`)
      // Indentation becomes non-breaking spaces, which never start a code block.
      .replace(/^[ \t]+/gm, (indent) => indent.replace(/\t/g, '    ').replace(/ /g, '\u00A0'))
  );
}

// Checks the size and the first bytes without decoding the whole image, which would cost CPU time.
export function validateScreenshot(screenshot) {
  if (screenshot === undefined || screenshot === null) return null;
  const invalid = new Rejection(400, 'invalid_screenshot');
  if (typeof screenshot !== 'object') throw invalid;
  const { contentType, base64 } = screenshot;
  if (typeof contentType !== 'string' || !Object.hasOwn(IMAGE_TYPES, contentType)) throw invalid;
  if (typeof base64 !== 'string' || base64.length === 0 || base64.length % 4 !== 0) throw invalid;
  const padding = base64.endsWith('==') ? 2 : base64.endsWith('=') ? 1 : 0;
  const size = (base64.length / 4) * 3 - padding;
  if (size > MAX_SCREENSHOT_BYTES) throw new Rejection(413, 'screenshot_too_large');
  if (!BASE64.test(base64)) throw invalid;
  const head = Uint8Array.from(atob(base64.slice(0, 16)), (character) => character.charCodeAt(0));
  const type = IMAGE_TYPES[contentType];
  if (!type.matches(head, size)) throw invalid;
  return { contentType, base64, extension: type.extension };
}

export function validateFeedback(input) {
  const reject = (field) => {
    throw new Rejection(400, 'invalid_request', field);
  };
  if (typeof input !== 'object' || input === null || Array.isArray(input)) reject('body');

  const { clientRequestId } = input;
  if (typeof clientRequestId !== 'string' || !UUID_V4.test(clientRequestId)) reject('clientRequestId');

  if (typeof input.description !== 'string') reject('description');
  const description = clean(input.description).trim();
  if (!description || length(description) > MAX_DESCRIPTION_LENGTH) reject('description');

  if (input.title !== undefined && input.title !== null && typeof input.title !== 'string') reject('title');
  const given = clean(input.title ?? '').replace(/\s+/g, ' ').trim();
  if (length(given) > MAX_TITLE_LENGTH) reject('title');

  const versions = {};
  for (const field of ['appVersion', 'appBuild', 'macOSVersion']) {
    if (typeof input[field] !== 'string' || !VERSION.test(input[field])) reject(field);
    versions[field] = input[field];
  }

  return {
    clientRequestId: clientRequestId.toLowerCase(),
    title: given || makeTitle(description),
    description,
    ...versions,
    screenshot: validateScreenshot(input.screenshot),
  };
}

export function issueBody(feedback, screenshotURL) {
  const sections = ['## Descrição', sanitizeMarkdown(feedback.description)];
  if (screenshotURL) sections.push('## Print', `![Print](${screenshotURL}?raw=true)`);
  sections.push(
    '## Versão',
    [
      `- Nexo: ${sanitizeMarkdown(feedback.appVersion)} (build ${sanitizeMarkdown(feedback.appBuild)})`,
      `- macOS: ${sanitizeMarkdown(feedback.macOSVersion)}`,
    ].join('\n'),
  );
  return sections.join('\n\n');
}

async function sha256(text) {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

async function readBody(request) {
  const tooLarge = new Rejection(413, 'payload_too_large');
  if (Number(request.headers.get('content-length')) > MAX_BODY_BYTES) throw tooLarge;
  const chunks = [];
  let size = 0;
  for await (const chunk of request.body ?? []) {
    size += chunk.byteLength;
    if (size > MAX_BODY_BYTES) throw tooLarge;
    chunks.push(chunk);
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
  } catch {
    throw new Rejection(400, 'invalid_json');
  }
}

// The part of the KV interface this Worker uses, kept in the memory of one isolate.
export function createMemoryStore(now = Date.now) {
  const entries = new Map();
  const peek = (key) => {
    const entry = entries.get(key);
    return entry && entry.expires > now() ? entry.value : null;
  };
  return {
    // Without a promise, for checks that must not yield before they write.
    peek,
    async get(key) {
      return peek(key);
    },
    async put(key, value, { expirationTtl }) {
      if (entries.size >= 1000) {
        for (const [old, entry] of entries) if (entry.expires <= now()) entries.delete(old);
      }
      entries.set(key, { value, expires: now() + expirationTtl * 1000 });
    },
  };
}

const limit = (value, fallback) => (/^\d+$/.test(value ?? '') ? Number(value) : fallback);

export function createHandler({ fetch: send = (...args) => fetch(...args), now = Date.now } = {}) {
  // Always written, so the limits still hold when KV is absent, slow to agree or refuses a write.
  const memory = createMemoryStore(now);
  const inFlight = new Map();

  async function remember(env, key, value, expirationTtl) {
    const text = JSON.stringify(value);
    await memory.put(key, text, { expirationTtl });
    try {
      await env.RATE_LIMIT_KV?.put(key, text, { expirationTtl });
    } catch {
      console.error('rate limit store: write failed');
    }
  }

  async function recall(env, key) {
    const [local, shared] = await Promise.all([memory.get(key), env.RATE_LIMIT_KV?.get(key)]);
    return [local, shared].map((text) => (text ? JSON.parse(text) : null));
  }

  // Counts one more submission of the last 24 hours, unless a limit is already reached.
  // KV has no atomic increment: across isolates the limits are approximate.
  async function takeQuota(env, ipKey) {
    const globalKey = 'global';
    const [ipStored, globalStored] = await Promise.all([recall(env, ipKey), recall(env, globalKey)]);
    // Read the memory again with no await until it is written, so that a burst cannot pass the limit.
    const ipLocal = memory.peek(ipKey);
    const globalLocal = memory.peek(globalKey);
    const time = now();
    const merge = (lists) => {
      const hits = new Map();
      for (const list of lists) for (const hit of list ?? []) if (hit.at > time - DAY) hits.set(hit.id, hit);
      return [...hits.values()];
    };
    const ip = merge([...ipStored, ipLocal && JSON.parse(ipLocal)]);
    const today = new Date(time).toISOString().slice(0, 10);
    const global = merge([...globalStored, globalLocal && JSON.parse(globalLocal)]).filter(
      (hit) => new Date(hit.at).toISOString().slice(0, 10) === today,
    );

    if (
      ip.filter((hit) => hit.at > time - HOUR).length >= limit(env.IP_HOURLY_LIMIT, 3) ||
      ip.length >= limit(env.IP_DAILY_LIMIT, 10) ||
      global.length >= limit(env.DAILY_GLOBAL_LIMIT, 50)
    ) {
      throw new Rejection(429, 'rate_limited');
    }

    const hit = { at: time, id: crypto.randomUUID() };
    await Promise.all([
      remember(env, ipKey, [...ip, hit], DAY / 1000),
      remember(env, globalKey, [...global, hit], DAY / 1000),
    ]);
  }

  async function github(env, method, path, payload) {
    let response;
    try {
      response = await send(`https://api.github.com/repos/${env.GITHUB_REPO}${path}`, {
        method,
        headers: {
          Accept: 'application/vnd.github+json',
          Authorization: `Bearer ${env.GITHUB_TOKEN}`,
          'Content-Type': 'application/json',
          'User-Agent': 'feedback-worker',
          'X-GitHub-Api-Version': '2022-11-28',
        },
        body: JSON.stringify(payload),
        signal: AbortSignal.timeout(GITHUB_TIMEOUT),
      });
    } catch {
      console.error('github: request failed');
      throw new Rejection(502, 'upstream_error');
    }
    if (!response.ok) {
      // Only the status: the answer of GitHub can name the repository.
      console.error(`github: status ${response.status}`);
      throw new Rejection(502, 'upstream_error');
    }
    return response;
  }

  async function openIssue(env, feedback) {
    let screenshotURL;
    if (feedback.screenshot) {
      const month = new Date(now()).toISOString().slice(0, 7);
      // A new name for each attempt: nothing from the client, and no clash with a file of a failed one.
      const path = `attachments/${month}/${crypto.randomUUID()}.${feedback.screenshot.extension}`;
      const response = await github(env, 'PUT', `/contents/${path}`, {
        message: 'Add feedback screenshot',
        content: feedback.screenshot.base64,
      });
      const answer = await response.json().catch(() => null);
      screenshotURL = answer?.content?.html_url;
      if (typeof screenshotURL !== 'string' || !screenshotURL.startsWith('https://') || !URL.canParse(screenshotURL)) {
        console.error('github: unexpected answer');
        throw new Rejection(502, 'upstream_error');
      }
    }
    const labels = (env.FEEDBACK_LABELS || 'feedback,triagem').split(',').map((label) => label.trim()).filter(Boolean);
    await github(env, 'POST', '/issues', {
      title: `[Feedback] ${sanitizeTitle(feedback.title)}`,
      body: issueBody(feedback, screenshotURL),
      labels,
    });
  }

  async function submit(request, env) {
    const { pathname } = new URL(request.url);
    if (pathname !== '/' && pathname !== '/feedback') throw new Rejection(404, 'not_found');
    if (request.method !== 'POST') throw new Rejection(405, 'method_not_allowed');
    const type = request.headers.get('content-type') ?? '';
    if (type.split(';')[0].trim().toLowerCase() !== 'application/json') {
      throw new Rejection(415, 'unsupported_media_type');
    }

    const feedback = validateFeedback(await readBody(request));
    if (!env.GITHUB_TOKEN || !REPOSITORY.test(env.GITHUB_REPO ?? '')) throw new Rejection(503, 'not_configured');

    const { clientRequestId: id, screenshot, ...fields } = feedback;
    // The image is hashed by itself, so that its megabytes are not copied into another JSON.
    const image = screenshot && { contentType: screenshot.contentType, hash: await sha256(screenshot.base64) };
    const hash = await sha256(JSON.stringify({ ...fields, image }));
    const address = request.headers.get('cf-connecting-ip') ?? 'unknown';
    const ipKey = `ip:${await sha256(`${env.IP_HASH_SALT ?? ''}:${address}`)}`;
    const idKey = `request:${id}`;

    let done;
    try {
      done = (await recall(env, idKey)).find((entry) => entry && entry.at > now() - IDEMPOTENCY_WINDOW);
    } catch {
      throw new Rejection(503, 'unavailable');
    }

    // No await between these checks and the claim, so two copies of a request cannot both pass.
    const finished = memory.peek(idKey);
    if (!done && finished) done = JSON.parse(finished);
    const running = inFlight.get(id);
    const previous = done ?? (running && running.at > now() - IN_FLIGHT_TIMEOUT ? running : null);
    if (previous) {
      if (previous.hash !== hash) throw new Rejection(409, 'request_id_conflict');
      if (done) return 200;
      throw new Rejection(503, 'in_progress');
    }
    inFlight.set(id, { hash, at: now() });

    try {
      try {
        await takeQuota(env, ipKey);
      } catch (error) {
        throw error instanceof Rejection ? error : new Rejection(503, 'unavailable');
      }
      await openIssue(env, feedback);
      await remember(env, idKey, { hash, at: now() }, IDEMPOTENCY_WINDOW / 1000);
      return 201;
    } finally {
      inFlight.delete(id);
    }
  }

  return {
    async fetch(request, env, context) {
      const reply = (status, body) =>
        Response.json(body, {
          status,
          headers: { 'Cache-Control': 'no-store', ...(status === 405 && { Allow: 'POST' }) },
        });
      const work = submit(request, env).then(
        (status) => reply(status, { ok: true }),
        (error) => {
          if (error instanceof Rejection) return reply(error.status, error.body);
          console.error('internal error');
          return reply(500, { error: 'internal_error' });
        },
      );
      // If the person cancels in the app, the submission still finishes and is remembered.
      context?.waitUntil(work);
      return work;
    },
  };
}

export default createHandler();
