import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const deployScript = path.join(root, 'scripts/release/deploy-feedback.sh');
const buildReleaseScript = path.join(root, 'scripts/release/build-release.sh');
const infoPlistScript = path.join(root, 'scripts/info-plist.sh');
const repoWranglerToml = path.join(root, 'workers/feedback/wrangler.toml');

const FAKE_DEPLOY_URL = 'https://feedback-intake.example-account.workers.dev';
const FAKE_REPO = 'example-owner/example-private';
const FAKE_PHRASE = 'example-fixture-phrase-9876543210-not-real';
const FAKE_CF_PHRASE = 'example-cloudflare-oauth-fixture-11223344';

const FAKE_WRANGLER_BODY = `#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');

const harnessDir = process.env.FAKE_HARNESS_DIR;
const stateFile = path.join(harnessDir, 'state.json');
const eventsFile = path.join(harnessDir, 'events.jsonl');
const state = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
const args = process.argv.slice(2);
const stdin = args[0] === 'secret' && args[1] === 'put' ? fs.readFileSync(0, 'utf8') : '';

function readWorkFiles(dir) {
  const result = {};
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isFile()) {
      result[entry.name] = fs.readFileSync(full, 'utf8');
    }
  }
  return result;
}

const event = {
  tool: 'wrangler',
  argv: args,
  cwd: process.cwd(),
  stdin,
  env: {
    WRANGLER_OUTPUT_FILE_PATH: process.env.WRANGLER_OUTPUT_FILE_PATH ?? null,
    WRANGLER_SEND_METRICS: process.env.WRANGLER_SEND_METRICS ?? null,
    WRANGLER_SEND_ERROR_REPORTS: process.env.WRANGLER_SEND_ERROR_REPORTS ?? null,
    WRANGLER_LOG_SANITIZE: process.env.WRANGLER_LOG_SANITIZE ?? null,
    WRANGLER_LOG_PATH: process.env.WRANGLER_LOG_PATH ?? null,
    WRANGLER_CACHE_DIR: process.env.WRANGLER_CACHE_DIR ?? null,
    XDG_CONFIG_HOME: process.env.XDG_CONFIG_HOME ?? null,
    CLOUDFLARE_API_TOKEN: process.env.CLOUDFLARE_API_TOKEN ?? null,
    CLOUDFLARE_API_KEY: process.env.CLOUDFLARE_API_KEY ?? null,
    CLOUDFLARE_EMAIL: process.env.CLOUDFLARE_EMAIL ?? null,
    CF_API_TOKEN: process.env.CF_API_TOKEN ?? null,
    CF_API_KEY: process.env.CF_API_KEY ?? null,
    CF_EMAIL: process.env.CF_EMAIL ?? null,
    CLOUDFLARE_AUTH_USE_KEYRING: process.env.CLOUDFLARE_AUTH_USE_KEYRING ?? null,
  },
  envHasPhrase: state.watchPhrase ? Object.values(process.env).some((v) => String(v).includes(state.watchPhrase)) : false,
  workFiles: readWorkFiles(process.cwd()),
};
fs.appendFileSync(eventsFile, JSON.stringify(event) + '\\n');

function wranglerConfigPath() {
  const base = process.env.XDG_CONFIG_HOME || path.join(process.env.HOME, '.config');
  return path.join(base, '.wrangler', 'config', 'default.toml');
}

if (args[0] === 'whoami') {
  if (!state.authenticated) {
    process.stdout.write('You are not authenticated. Please run \`wrangler login\`.\\n');
    process.exit(0);
  }
  process.stdout.write('Getting User settings...\\nYou are logged in.\\n');
  process.exit(0);
}

if (args[0] === 'login') {
  const cfg = wranglerConfigPath();
  fs.mkdirSync(path.dirname(cfg), { recursive: true, mode: 0o700 });
  fs.writeFileSync(cfg, \`oauth = "\${state.cfPhrase || ''}"\\n\`, { mode: 0o600 });
  state.authenticated = true;
  fs.writeFileSync(stateFile, JSON.stringify(state));
  process.exit(0);
}

if (args[0] === 'logout') {
  if (state.blockOnFirstLogoutFile && !state.firstLogoutBlocked) {
    state.firstLogoutBlocked = true;
    fs.writeFileSync(stateFile, JSON.stringify(state));
    fs.writeFileSync(state.blockOnFirstLogoutFile, 'ready');
    setInterval(() => {}, 1000);
    return;
  }
  if (state.failLogout) {
    process.stderr.write('simulated logout failure\\n');
    process.exit(1);
  }
  const cfg = wranglerConfigPath();
  if (fs.existsSync(cfg)) fs.rmSync(cfg, { force: true });
  if (state.leaveEncryptedConfig) {
    const enc = path.join(path.dirname(cfg), 'default.enc');
    fs.mkdirSync(path.dirname(enc), { recursive: true, mode: 0o700 });
    fs.writeFileSync(enc, 'encrypted-fixture\\n', { mode: 0o600 });
  }
  state.authenticated = false;
  fs.writeFileSync(stateFile, JSON.stringify(state));
  process.stdout.write('Successfully logged out.\\n');
  process.exit(0);
}

if (args[0] === 'kv' && args[1] === 'namespace' && args[2] === 'list') {
  if (state.failKvList) {
    process.stderr.write('simulated kv list failure\\n');
    process.exit(1);
  }
  if (state.kvListPrefix) process.stdout.write(state.kvListPrefix);
  process.stdout.write(JSON.stringify(state.namespaces, null, 2) + '\\n');
  process.exit(0);
}

if (args[0] === 'kv' && args[1] === 'namespace' && args[2] === 'create') {
  const title = args[3];
  state.namespaces.push({ id: state.createdKvId, title });
  fs.writeFileSync(stateFile, JSON.stringify(state));
  process.stdout.write(\`Created namespace \${title}\\n\`);
  process.exit(0);
}

if (args[0] === 'deploy') {
  if (state.failDeploy) {
    process.stderr.write('simulated deploy failure\\n');
    process.exit(1);
  }
  if (state.blockOnDeployFile) {
    fs.writeFileSync(state.blockOnDeployFile, 'ready');
    setInterval(() => {}, 1000);
    return;
  }
  const outPath = process.env.WRANGLER_OUTPUT_FILE_PATH;
  if (outPath && state.deployUrl !== null) {
    const lines = [
      JSON.stringify({ version: 1, type: 'wrangler-session', wrangler_version: '4.0.0' }),
      JSON.stringify({ version: 1, type: 'deploy', targets: [state.deployUrl] }),
    ];
    fs.appendFileSync(outPath, lines.join('\\n') + '\\n');
  }
  process.stdout.write('Deployed feedback-intake\\n');
  process.exit(0);
}

if (args[0] === 'secret' && args[1] === 'put') {
  if (state.failSecretPut === args[2]) {
    process.stderr.write('simulated secret put failure\\n');
    process.exit(1);
  }
  // Deliberately echo stdin to stdout and stderr to prove the script suppresses both.
  process.stdout.write(\`Uploading \${args[2]}: \${stdin}\\n\`);
  process.stderr.write(\`debug \${stdin}\\n\`);
  process.exit(0);
}

process.stderr.write(\`unexpected wrangler args: \${args.join(' ')}\\n\`);
process.exit(1);
`;

const FAKE_NPX_BODY = `#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const harnessDir = process.env.FAKE_HARNESS_DIR;
const eventsFile = path.join(harnessDir, 'events.jsonl');
const args = process.argv.slice(2);
fs.appendFileSync(eventsFile, JSON.stringify({ tool: 'npx', argv: args }) + '\\n');

if (args[0] !== '--yes' || args[1] !== 'wrangler@4') {
  process.stderr.write(\`unexpected npx args: \${args.join(' ')}\\n\`);
  process.exit(1);
}
const wranglerScript = path.join(harnessDir, 'wrangler-impl.js');
const result = spawnSync(process.execPath, [wranglerScript, ...args.slice(2)], {
  stdio: 'inherit',
  env: process.env,
});
process.exit(result.status ?? 1);
`;

const FAKE_CURL_BODY = `#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');

const harnessDir = process.env.FAKE_HARNESS_DIR;
const stateFile = path.join(harnessDir, 'state.json');
const eventsFile = path.join(harnessDir, 'events.jsonl');
const state = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
const args = process.argv.slice(2);

let outputFile = null;
let dataFile = null;
for (let i = 0; i < args.length; i += 1) {
  if (args[i] === '-o') outputFile = args[i + 1];
  if (args[i] === '--data-binary' && args[i + 1]?.startsWith('@')) dataFile = args[i + 1].slice(1);
}
const url = args[args.length - 1];
const payload = dataFile ? JSON.parse(fs.readFileSync(dataFile, 'utf8')) : null;

fs.appendFileSync(eventsFile, JSON.stringify({ tool: 'curl', argv: args, url, payload }) + '\\n');

const responses = state.curlResponses;
const current = responses.length > 1 ? responses.shift() : responses[0];
fs.writeFileSync(stateFile, JSON.stringify(state));

if (outputFile) fs.writeFileSync(outputFile, current.body ?? '');
process.stdout.write(String(current.status ?? '000'));
process.exit(current.exitCode ?? 0);
`;

function createHarness({
  authenticated = true,
  namespaces = [],
  createdKvId = '11112222333344445555666677778888',
  kvListPrefix = '',
  deployUrl = FAKE_DEPLOY_URL,
  curlResponses = [{ status: 201, body: '{"ok":true}' }],
  watchPhrase = FAKE_PHRASE,
  cfPhrase = FAKE_CF_PHRASE,
  failKvList = false,
  failDeploy = false,
  failSecretPut = null,
  failLogout = false,
  leaveEncryptedConfig = false,
  blockOnDeploy = false,
  blockOnFirstLogout = false,
  useNpxOnly = false,
} = {}) {
  const baseDir = fs.mkdtempSync(path.join(os.tmpdir(), 'nexo-deploy-test-'));
  const homeDir = path.join(baseDir, 'home');
  const tmpDir = path.join(baseDir, 'tmp');
  const binDir = path.join(baseDir, 'bin');
  const harnessDir = path.join(baseDir, 'harness');
  fs.mkdirSync(homeDir, { mode: 0o700 });
  fs.mkdirSync(tmpDir, { mode: 0o700 });
  fs.mkdirSync(binDir, { mode: 0o700 });
  fs.mkdirSync(harnessDir, { mode: 0o700 });

  const blockOnDeployFile = blockOnDeploy ? path.join(harnessDir, 'deploy-ready') : null;
  const blockOnFirstLogoutFile = blockOnFirstLogout ? path.join(harnessDir, 'logout-ready') : null;
  const state = {
    authenticated,
    namespaces,
    createdKvId,
    kvListPrefix,
    deployUrl,
    curlResponses,
    watchPhrase,
    cfPhrase,
    failKvList,
    failDeploy,
    failSecretPut,
    failLogout,
    leaveEncryptedConfig,
    blockOnDeployFile,
    blockOnFirstLogoutFile,
    firstLogoutBlocked: false,
  };
  fs.writeFileSync(path.join(harnessDir, 'state.json'), JSON.stringify(state));
  fs.writeFileSync(path.join(harnessDir, 'events.jsonl'), '');

  const writeExecutable = (filePath, content) => {
    fs.writeFileSync(filePath, content, { mode: 0o755 });
  };

  if (useNpxOnly) {
    writeExecutable(path.join(harnessDir, 'wrangler-impl.js'), FAKE_WRANGLER_BODY);
    writeExecutable(path.join(binDir, 'npx'), FAKE_NPX_BODY);
    // Build a minimal PATH that definitely does not contain any system `wrangler`.
    for (const tool of ['node', 'openssl', 'mkdir', 'chmod', 'mktemp', 'mv', 'rm', 'cat', 'dirname', 'stty', 'ls']) {
      const resolved = spawnSync('which', [tool], { encoding: 'utf8' }).stdout.trim();
      if (resolved) fs.symlinkSync(resolved, path.join(binDir, tool));
    }
  } else {
    writeExecutable(path.join(binDir, 'wrangler'), FAKE_WRANGLER_BODY);
  }

  writeExecutable(path.join(binDir, 'curl'), FAKE_CURL_BODY);
  writeExecutable(path.join(binDir, 'sleep'), '#!/bin/sh\nexit 0\n');

  const savedUrlPath = path.join(homeDir, 'Library/Application Support/Nexo Release Setup/feedback-url');

  function run(args, { stdin = `${FAKE_PHRASE}\n`, extraEnv = {} } = {}) {
    const testPath = useNpxOnly ? binDir : `${binDir}:${process.env.PATH}`;
    const result = spawnSync('/bin/bash', [deployScript, ...args], {
      cwd: root,
      input: stdin,
      encoding: 'utf8',
      env: {
        ...process.env,
        HOME: homeDir,
        TMPDIR: tmpDir,
        PATH: testPath,
        FAKE_HARNESS_DIR: harnessDir,
        ...extraEnv,
      },
    });
    const rawEvents = fs.readFileSync(path.join(harnessDir, 'events.jsonl'), 'utf8').trim();
    const events = rawEvents ? rawEvents.split('\n').map((line) => JSON.parse(line)) : [];
    const leftoverTemp = fs.readdirSync(tmpDir);
    return { ...result, events, leftoverTemp, savedUrlPath };
  }

  function cleanup() {
    fs.rmSync(baseDir, { recursive: true, force: true });
  }

  return { run, cleanup, savedUrlPath, tmpDir, homeDir, binDir, harnessDir, blockOnDeployFile, blockOnFirstLogoutFile };
}

test('creates a new KV namespace, deploys, sends 3 secrets via stdin without leaking, tests HTTP 201 and saves 0600 URL', () => {
  const originalToml = fs.readFileSync(repoWranglerToml, 'utf8');
  const harness = createHarness({ authenticated: false, namespaces: [] });
  try {
    const result = harness.run([FAKE_REPO], {
      extraEnv: {
        CLOUDFLARE_API_TOKEN: 'inherited-cf-fixture',
        CLOUDFLARE_API_KEY: 'inherited-cf-key-fixture',
        CLOUDFLARE_EMAIL: 'inherited-cf-address',
        CF_API_TOKEN: 'inherited-legacy-cf-fixture',
        CF_API_KEY: 'inherited-legacy-key-fixture',
        CF_EMAIL: 'legacy-cf-address',
        CLOUDFLARE_AUTH_USE_KEYRING: 'true',
      },
    });
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.leftoverTemp, [], 'temporary directory must be removed on exit');
    assert.equal(fs.readFileSync(repoWranglerToml, 'utf8'), originalToml, 'repository wrangler.toml must remain untouched');

    const wranglerEvents = result.events.filter((e) => e.tool === 'wrangler');
    assert.deepEqual(
      wranglerEvents.map((e) => e.argv.slice(0, 3)),
      [
        ['whoami'],
        ['login'],
        ['whoami'],
        ['kv', 'namespace', 'list'],
        ['kv', 'namespace', 'create'],
        ['kv', 'namespace', 'list'],
        ['deploy', '--config', path.join(wranglerEvents[6].cwd, 'wrangler.toml')],
        ['secret', 'put', 'GITHUB_TOKEN'],
        ['secret', 'put', 'GITHUB_REPO'],
        ['secret', 'put', 'IP_HASH_SALT'],
        ['logout'],
        ['whoami'],
      ],
    );

    // Wrangler session uses an isolated XDG_CONFIG_HOME inside $work, clears inherited CF vars and disables keyring.
    const loginEvent = wranglerEvents[1];
    assert.equal(loginEvent.env.XDG_CONFIG_HOME, path.join(loginEvent.cwd, 'xdg'));
    assert.equal(loginEvent.env.CLOUDFLARE_API_TOKEN, null);
    assert.equal(loginEvent.env.CLOUDFLARE_API_KEY, null);
    assert.equal(loginEvent.env.CLOUDFLARE_EMAIL, null);
    assert.equal(loginEvent.env.CF_API_TOKEN, null);
    assert.equal(loginEvent.env.CF_API_KEY, null);
    assert.equal(loginEvent.env.CF_EMAIL, null);
    assert.equal(loginEvent.env.CLOUDFLARE_AUTH_USE_KEYRING, 'false');
    assert.match(result.stdout, /Sessão da Cloudflare encerrada neste Mac\./);
    assert.equal(result.stdout.includes(FAKE_CF_PHRASE), false, 'Cloudflare phrase must never appear in stdout');
    assert.equal(result.stderr.includes(FAKE_CF_PHRASE), false, 'Cloudflare phrase must never appear in stderr');
    assert.equal(fs.existsSync(path.join(harness.homeDir, '.config/.wrangler')), false);
    assert.equal(fs.existsSync(path.join(harness.homeDir, 'Library/Preferences/.wrangler')), false);
    assert.equal(fs.existsSync(path.join(harness.homeDir, '.wrangler')), false);

    // Deploy writes to WRANGLER_OUTPUT_FILE_PATH, and secret puts do not inherit it.
    const deployEvent = wranglerEvents[6];
    assert.equal(deployEvent.env.WRANGLER_OUTPUT_FILE_PATH, path.join(deployEvent.cwd, 'deploy.ndjson'));
    assert.equal(deployEvent.env.WRANGLER_SEND_METRICS, 'false');
    assert.equal(deployEvent.env.WRANGLER_LOG_SANITIZE, 'true');
    assert.match(deployEvent.workFiles['wrangler.toml'], /binding = "RATE_LIMIT_KV"/);
    assert.match(deployEvent.workFiles['wrangler.toml'], /id = "11112222333344445555666677778888"/);
    assert.match(deployEvent.workFiles['wrangler.toml'], /workers\/feedback\/src\/index\.js/);

    const secretEvents = wranglerEvents.filter((e) => e.argv[0] === 'secret');
    assert.equal(secretEvents.length, 3);
    assert.equal(secretEvents[0].argv[2], 'GITHUB_TOKEN');
    assert.equal(secretEvents[0].stdin, FAKE_PHRASE);
    assert.equal(secretEvents[1].argv[2], 'GITHUB_REPO');
    assert.equal(secretEvents[1].stdin, FAKE_REPO);
    assert.equal(secretEvents[2].argv[2], 'IP_HASH_SALT');
    assert.match(secretEvents[2].stdin, /^[0-9a-f]{64}$/);
    for (const secretEvent of secretEvents) {
      assert.equal(secretEvent.env.WRANGLER_OUTPUT_FILE_PATH, null);
    }

    // Secret phrase must never appear in argv, env, work files, stdout, stderr or saved file.
    for (const event of result.events) {
      assert.equal(event.argv.join(' ').includes(FAKE_PHRASE), false, 'phrase must never appear in argv');
      assert.equal(Boolean(event.envHasPhrase), false, 'phrase must never appear in env');
      if (event.workFiles) {
        for (const [name, content] of Object.entries(event.workFiles)) {
          assert.equal(content.includes(FAKE_PHRASE), false, `phrase must never appear in work file ${name}`);
        }
      }
    }
    assert.equal(result.stdout.includes(FAKE_PHRASE), false, 'phrase must never appear in stdout');
    assert.equal(result.stderr.includes(FAKE_PHRASE), false, 'phrase must never appear in stderr');

    // Test curl call and payload.
    const curlEvents = result.events.filter((e) => e.tool === 'curl');
    assert.equal(curlEvents.length, 1);
    assert.equal(curlEvents[0].argv[0], '-q');
    assert.ok(curlEvents[0].argv.includes('--proto'));
    assert.equal(curlEvents[0].url, `${FAKE_DEPLOY_URL}/feedback`);
    assert.match(
      curlEvents[0].payload.clientRequestId,
      /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i,
    );
    assert.equal(curlEvents[0].payload.screenshot.contentType, 'image/png');

    // Saved URL file has 0600 permissions and exact URL.
    const stat = fs.lstatSync(result.savedUrlPath);
    assert.equal(stat.isFile(), true);
    assert.equal(stat.isSymbolicLink(), false);
    assert.equal(stat.mode & 0o777, 0o600);
    assert.equal(fs.readFileSync(result.savedUrlPath, 'utf8'), `${FAKE_DEPLOY_URL}\n`);
  } finally {
    harness.cleanup();
  }
});

test('reuses an existing feedback-rate-limit KV namespace without creating another', () => {
  const existingId = '0123456789abcdef0123456789abcdef';
  const harness = createHarness({
    authenticated: true,
    kvListPrefix: '[WARNING] simulated warning line\n',
    namespaces: [
      { id: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', title: 'other-namespace' },
      { id: existingId, title: 'feedback-rate-limit' },
    ],
  });
  try {
    const result = harness.run([FAKE_REPO]);
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.leftoverTemp, []);

    const wranglerEvents = result.events.filter((e) => e.tool === 'wrangler');
    assert.equal(
      wranglerEvents.some((e) => e.argv[0] === 'kv' && e.argv[2] === 'create'),
      false,
      'must not create KV namespace when feedback-rate-limit already exists',
    );
    const deployEvent = wranglerEvents.find((e) => e.argv[0] === 'deploy');
    assert.match(deployEvent.workFiles['wrangler.toml'], new RegExp(`id = "${existingId}"`));
    assert.match(result.stdout, /Já existe\. Vou usar o mesmo\./);
  } finally {
    harness.cleanup();
  }
});

test('falls back to npx --yes wrangler@4 when wrangler is absent from PATH', () => {
  const harness = createHarness({
    authenticated: true,
    namespaces: [{ id: 'fedcba9876543210fedcba9876543210', title: 'feedback-rate-limit' }],
    useNpxOnly: true,
  });
  try {
    const result = harness.run([FAKE_REPO]);
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(result.leftoverTemp, []);
    const npxEvents = result.events.filter((e) => e.tool === 'npx');
    assert.ok(npxEvents.length >= 5);
    assert.deepEqual(npxEvents[0].argv.slice(0, 3), ['--yes', 'wrangler@4', 'whoami']);
    assert.equal(fs.readFileSync(result.savedUrlPath, 'utf8'), `${FAKE_DEPLOY_URL}\n`);
  } finally {
    harness.cleanup();
  }
});

test('rejects invalid owner/repository values and missing arguments', () => {
  for (const args of [
    [],
    [''],
    ['.'],
    ['..'],
    ['owner/.'],
    ['owner/..'],
    ['owner with space/repo'],
    ['owner/repo with space'],
    ['only-owner'],
    ['owner/repo/extra'],
    ['../owner'],
  ]) {
    const harness = createHarness();
    try {
      const result = harness.run(args);
      assert.notEqual(result.status, 0, `expected failure for args ${JSON.stringify(args)}`);
      assert.match(result.stderr, /PAREI:/);
      assert.equal(result.events.length, 0);
      assert.equal(fs.existsSync(result.savedUrlPath), false);
      assert.deepEqual(result.leftoverTemp, []);
    } finally {
      harness.cleanup();
    }
  }
});

test('rejects an empty or whitespace-containing GitHub phrase before deploying', () => {
  for (const badInput of ['', '\n', '   \n', 'first second\n', 'part\tpart\n']) {
    const harness = createHarness({
      namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
    });
    try {
      const result = harness.run([FAKE_REPO], { stdin: badInput });
      assert.notEqual(result.status, 0, `expected failure for stdin ${JSON.stringify(badInput)}`);
      assert.match(result.stderr, /o token está vazio, ou tem espaço ou caractere invisível/);
      assert.equal(
        result.events.some((e) => e.tool === 'wrangler' && (e.argv[0] === 'deploy' || e.argv[0] === 'secret')),
        false,
        'must not deploy or upload secrets when phrase is invalid',
      );
      assert.equal(fs.existsSync(result.savedUrlPath), false);
      assert.deepEqual(result.leftoverTemp, []);
    } finally {
      harness.cleanup();
    }
  }
});

test('aborts with clear error on HTTP 502 from test curl and cleans up temporary directory', () => {
  const harness = createHarness({
    namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
    curlResponses: [{ status: 502, body: '{"error":"upstream_error"}' }],
  });
  try {
    const result = harness.run([FAKE_REPO]);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /HTTP 502, upstream_error/);
    assert.match(result.stderr, /Issues e Contents/);
    const curlEvents = result.events.filter((e) => e.tool === 'curl');
    assert.equal(curlEvents.length, 1, 'HTTP 502 must not be retried');
    assert.equal(fs.existsSync(result.savedUrlPath), false);
    assert.deepEqual(result.leftoverTemp, []);
  } finally {
    harness.cleanup();
  }
});

test('retries HTTP 503 with the same clientRequestId, aborts clearly when it persists and cleans up temp dir', () => {
  const harness = createHarness({
    namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
    curlResponses: [{ status: 503, body: '{"error":"not_configured"}' }],
  });
  try {
    const result = harness.run([FAKE_REPO]);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /HTTP 503, not_configured/);
    const curlEvents = result.events.filter((e) => e.tool === 'curl');
    assert.equal(curlEvents.length, 18);
    const requestIds = new Set(curlEvents.map((e) => e.payload.clientRequestId));
    assert.equal(requestIds.size, 1, 'retries must reuse the same clientRequestId');
    assert.equal(fs.existsSync(result.savedUrlPath), false);
    assert.deepEqual(result.leftoverTemp, []);
  } finally {
    harness.cleanup();
  }
});

test('succeeds on HTTP 200 after a transient HTTP 503 retry and rejects HTTP 200 on the first attempt', () => {
  const retryHarness = createHarness({
    namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
    curlResponses: [
      { status: 503, body: '{"error":"not_configured"}' },
      { status: 200, body: '{"ok":true}' },
    ],
  });
  try {
    const result = retryHarness.run([FAKE_REPO]);
    assert.equal(result.status, 0, result.stderr);
    const curlEvents = result.events.filter((e) => e.tool === 'curl');
    assert.equal(curlEvents.length, 2);
    assert.equal(curlEvents[0].payload.clientRequestId, curlEvents[1].payload.clientRequestId);
    assert.equal(fs.readFileSync(result.savedUrlPath, 'utf8'), `${FAKE_DEPLOY_URL}\n`);
    assert.deepEqual(result.leftoverTemp, []);
  } finally {
    retryHarness.cleanup();
  }

  const firstAttempt200 = createHarness({
    namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
    curlResponses: [{ status: 200, body: '{"ok":true}' }],
  });
  try {
    const result = firstAttempt200.run([FAKE_REPO]);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /HTTP 200/);
    assert.equal(fs.existsSync(result.savedUrlPath), false);
    assert.deepEqual(result.leftoverTemp, []);
  } finally {
    firstAttempt200.cleanup();
  }
});

test('build-release.sh and deploy-feedback.sh pass bash syntax check and enforce feedback URL validation', () => {
  const syntax = spawnSync('bash', ['-n', deployScript, buildReleaseScript], { encoding: 'utf8' });
  assert.equal(syntax.status, 0, syntax.stderr);

  const scriptText = fs.readFileSync(buildReleaseScript, 'utf8');
  const fnMatch = scriptText.match(/is_feedback_url\(\)\s*\{[\s\S]*?\n\}/);
  assert.ok(fnMatch, 'build-release.sh must define is_feedback_url');
  const fnSource = fnMatch[0];

  // Verify build-release.sh wires NEXO_FEEDBACK_URL and validates saved file & Info.plist.
  assert.match(scriptText, /given_feedback_url=\$\{NEXO_FEEDBACK_URL:-\}/);
  assert.match(scriptText, /\[ -f "\$saved" \] && \[ ! -L "\$saved" \] && \[ -O "\$saved" \] && \[ "\$\(stat -f %Lp "\$saved"\)" = 600 \]/);
  assert.match(scriptText, /NEXO_FEEDBACK_URL="\$feedback_url"[\s\S]*build-app\.sh" production/);
  assert.match(scriptText, /\[ "\$\(app_value NexoFeedbackURL\)" = "\$feedback_url" \]/);

  const validUrls = [
    FAKE_DEPLOY_URL,
    'https://feedback.example.invalid/send',
    'https://feedback.example.invalid:8443/v1/feedback',
    `https://feedback.example.invalid/${'a'.repeat(2048 - 'https://feedback.example.invalid/'.length)}`,
  ];
  const invalidUrls = [
    '',
    'http://feedback.example.invalid/send',
    'https:///send',
    'https://a.invalid/<b>',
    'https://a.invalid/a&b',
    'https://a.invalid/a"b',
    "https://a.invalid/a'b",
    'https://a.invalid/#frag',
    `https://account${String.fromCharCode(64)}a.invalid/send`,
    'https://a.invalid/with space',
    'https://a.invalid\nhttps://b.invalid',
    'feedback.example.invalid',
    `https://feedback.example.invalid/${'a'.repeat(2049 - 'https://feedback.example.invalid/'.length)}`,
  ];

  const checkBuildReleaseUrl = (url) =>
    spawnSync('bash', ['-c', `set -euo pipefail; export LC_ALL=C; ${fnSource}; is_feedback_url "$1"`, '_', url], {
      encoding: 'utf8',
    }).status === 0;

  const checkInfoPlistUrl = (url) =>
    spawnSync('bash', [infoPlistScript, 'production', '42'], {
      encoding: 'utf8',
      env: { ...process.env, NEXO_FEEDBACK_URL: url },
    }).status === 0;

  for (const url of validUrls) {
    assert.equal(checkBuildReleaseUrl(url), true, `build-release.sh should accept ${url.slice(0, 64)}`);
    assert.equal(checkInfoPlistUrl(url), true, `info-plist.sh should accept ${url.slice(0, 64)}`);
  }
  for (const url of invalidUrls) {
    assert.equal(checkBuildReleaseUrl(url), false, `build-release.sh should reject ${JSON.stringify(url.slice(0, 64))}`);
    if (url !== '') {
      assert.equal(checkInfoPlistUrl(url), false, `info-plist.sh should reject ${JSON.stringify(url.slice(0, 64))}`);
    }
  }
});

test('logs out of Cloudflare via trap on KV, deploy, secret put and curl failures', () => {
  for (const scenario of [
    { name: 'kv list failure', options: { authenticated: false, failKvList: true } },
    { name: 'deploy failure', options: { authenticated: false, failDeploy: true } },
    { name: 'secret put failure', options: { authenticated: false, failSecretPut: 'GITHUB_TOKEN' } },
    {
      name: 'curl failure',
      options: { authenticated: false, curlResponses: [{ status: 502, body: '{"error":"upstream_error"}' }] },
    },
  ]) {
    const harness = createHarness({
      namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
      ...scenario.options,
    });
    try {
      const result = harness.run([FAKE_REPO]);
      assert.notEqual(result.status, 0, `${scenario.name} must fail`);
      assert.deepEqual(result.leftoverTemp, [], `${scenario.name} must remove temp dir`);
      const wranglerEvents = result.events.filter((e) => e.tool === 'wrangler');
      assert.equal(
        wranglerEvents.some((e) => e.argv[0] === 'logout'),
        true,
        `${scenario.name} must run wrangler logout`,
      );
      assert.match(result.stdout, /Sessão da Cloudflare encerrada neste Mac\./);
      assert.equal(result.stdout.includes(FAKE_PHRASE), false);
      assert.equal(result.stderr.includes(FAKE_PHRASE), false);
      assert.equal(result.stdout.includes(FAKE_CF_PHRASE), false);
      assert.equal(result.stderr.includes(FAKE_CF_PHRASE), false);
    } finally {
      harness.cleanup();
    }
  }
});

test('logs out of Cloudflare and cleans up on SIGINT, SIGTERM and SIGHUP interruptions', async () => {
  for (const { signal, expectedCode } of [
    { signal: 'SIGINT', expectedCode: 130 },
    { signal: 'SIGTERM', expectedCode: 143 },
    { signal: 'SIGHUP', expectedCode: 129 },
  ]) {
    const harness = createHarness({
      authenticated: false,
      namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
      blockOnDeploy: true,
    });
    let child = null;
    try {
      child = spawn('/bin/bash', [deployScript, FAKE_REPO], {
        cwd: root,
        detached: true,
        env: {
          ...process.env,
          HOME: harness.homeDir,
          TMPDIR: harness.tmpDir,
          PATH: `${harness.binDir}:${process.env.PATH}`,
          FAKE_HARNESS_DIR: harness.harnessDir,
        },
        stdio: ['pipe', 'pipe', 'pipe'],
      });
      let stdout = '';
      let stderr = '';
      child.stdout.on('data', (chunk) => { stdout += chunk.toString(); });
      child.stderr.on('data', (chunk) => { stderr += chunk.toString(); });
      child.stdin.end(`${FAKE_PHRASE}\n`);

      const deadline = Date.now() + 10_000;
      while (!fs.existsSync(harness.blockOnDeployFile)) {
        if (Date.now() > deadline) throw new Error(`timed out waiting for deploy to start (${signal})`);
        await new Promise((r) => setTimeout(r, 25));
      }
      process.kill(-child.pid, signal);
      const code = await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`timed out waiting for exit after ${signal}`)), 10_000);
        child.on('close', (exitCode) => {
          clearTimeout(timer);
          resolve(exitCode);
        });
      });
      assert.equal(code, expectedCode, `${signal} must exit with ${expectedCode}`);
      assert.deepEqual(fs.readdirSync(harness.tmpDir), [], `temp dir must be removed on ${signal}`);
      const rawEvents = fs.readFileSync(path.join(harness.harnessDir, 'events.jsonl'), 'utf8').trim();
      const events = rawEvents ? rawEvents.split('\n').map((line) => JSON.parse(line)) : [];
      assert.equal(
        events.some((e) => e.tool === 'wrangler' && e.argv[0] === 'logout'),
        true,
        `${signal} must trigger wrangler logout`,
      );
      assert.match(stdout, /Sessão da Cloudflare encerrada neste Mac\./);
      assert.equal(stdout.includes(FAKE_PHRASE), false);
      assert.equal(stderr.includes(FAKE_PHRASE), false);
      assert.equal(stdout.includes(FAKE_CF_PHRASE), false);
      assert.equal(stderr.includes(FAKE_CF_PHRASE), false);
    } finally {
      if (child && child.exitCode === null && child.signalCode === null) {
        try { process.kill(-child.pid, 'SIGKILL'); } catch {}
      }
      harness.cleanup();
    }
  }
});

test('retries wrangler logout in clean_up if SIGINT arrives during the mid-script logout', async () => {
  const harness = createHarness({
    authenticated: false,
    namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
    blockOnFirstLogout: true,
  });
  let child = null;
  try {
    child = spawn('/bin/bash', [deployScript, FAKE_REPO], {
      cwd: root,
      detached: true,
      env: {
        ...process.env,
        HOME: harness.homeDir,
        TMPDIR: harness.tmpDir,
        PATH: `${harness.binDir}:${process.env.PATH}`,
        FAKE_HARNESS_DIR: harness.harnessDir,
      },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (chunk) => { stdout += chunk.toString(); });
    child.stderr.on('data', (chunk) => { stderr += chunk.toString(); });
    child.stdin.end(`${FAKE_PHRASE}\n`);

    const deadline = Date.now() + 10_000;
    while (!fs.existsSync(harness.blockOnFirstLogoutFile)) {
      if (Date.now() > deadline) throw new Error('timed out waiting for first logout');
      await new Promise((r) => setTimeout(r, 25));
    }
    process.kill(-child.pid, 'SIGINT');
    const code = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('timed out waiting for exit after SIGINT during logout')), 10_000);
      child.on('close', (exitCode) => {
        clearTimeout(timer);
        resolve(exitCode);
      });
    });
    assert.equal(code, 130);
    assert.deepEqual(fs.readdirSync(harness.tmpDir), [], 'temp dir must be removed');
    const rawEvents = fs.readFileSync(path.join(harness.harnessDir, 'events.jsonl'), 'utf8').trim();
    const events = rawEvents ? rawEvents.split('\n').map((line) => JSON.parse(line)) : [];
    const logouts = events.filter((e) => e.tool === 'wrangler' && e.argv[0] === 'logout');
    assert.equal(logouts.length, 2, 'clean_up must retry wrangler logout when mid-script logout is interrupted');
    assert.match(stdout, /Sessão da Cloudflare encerrada neste Mac\./);
  } finally {
    if (child && child.exitCode === null && child.signalCode === null) {
      try { process.kill(-child.pid, 'SIGKILL'); } catch {}
    }
    harness.cleanup();
  }
});

test('refuses to start when a pre-existing Wrangler session or legacy ~/.wrangler folder exists', () => {
  for (const scenario of [
    {
      name: 'macOS Preferences default.toml',
      setup: (home) => {
        const dir = path.join(home, 'Library/Preferences/.wrangler/config');
        fs.mkdirSync(dir, { recursive: true });
        fs.writeFileSync(path.join(dir, 'default.toml'), 'oauth = "existing"\n');
      },
      pattern: /sessão da Cloudflare já guardada neste Mac/,
    },
    {
      name: 'XDG default.enc',
      setup: (home) => {
        const dir = path.join(home, '.config/.wrangler/config');
        fs.mkdirSync(dir, { recursive: true });
        fs.writeFileSync(path.join(dir, 'default.enc'), 'encrypted\n');
      },
      pattern: /sessão da Cloudflare já guardada neste Mac/,
    },
    {
      name: 'legacy ~/.wrangler folder',
      setup: (home) => {
        fs.mkdirSync(path.join(home, '.wrangler'), { recursive: true });
      },
      pattern: /pasta antiga ~\/\.wrangler existe/,
    },
  ]) {
    const harness = createHarness({ authenticated: false });
    try {
      scenario.setup(harness.homeDir);
      const result = harness.run([FAKE_REPO]);
      assert.notEqual(result.status, 0, `${scenario.name} must stop before login`);
      assert.match(result.stderr, scenario.pattern);
      assert.equal(result.events.length, 0, `${scenario.name} must not invoke wrangler`);
      assert.deepEqual(result.leftoverTemp, []);
    } finally {
      harness.cleanup();
    }
  }
});

test('warns with Connected Applications guidance when logout fails or leaves encrypted config', () => {
  for (const scenario of [
    { name: 'logout failure', options: { failLogout: true } },
    { name: 'leftover default.enc', options: { leaveEncryptedConfig: true } },
  ]) {
    const harness = createHarness({
      authenticated: false,
      namespaces: [{ id: '0123456789abcdef0123456789abcdef', title: 'feedback-rate-limit' }],
      ...scenario.options,
    });
    try {
      const result = harness.run([FAKE_REPO]);
      assert.equal(result.status, 0, `${scenario.name}: ${result.stderr}`);
      assert.match(result.stderr, /ATENÇÃO: não consegui confirmar o encerramento da sessão da Cloudflare\./);
      assert.match(result.stderr, /Connected Applications/);
      assert.equal(result.stderr.includes('api-tokens'), false, 'must not point to api-tokens for OAuth logout');
      assert.deepEqual(result.leftoverTemp, []);
    } finally {
      harness.cleanup();
    }
  }
});
