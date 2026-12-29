// Exercises failure and success paths of scripts/launch-signup-browser.mjs with a mock browser
// driver and stubbed mail receiver. Verifies that synthetic secrets, page bodies, URLs and raw
// exception messages never leak to stdout or stderr on failure.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const targetScript = join(repoRoot, 'scripts', 'launch-signup-browser.mjs');

const SYNTHETIC_EMAIL = 'synthetic-signup-9f3a@example.test';
const SYNTHETIC_PASSWORD = 'SynthPass!7c2d9e4f';
const SYNTHETIC_TOKEN = 'synth_tok_8b1e4d6a9c3f5072';
const SYNTHETIC_FRAGMENT = 'synth_frag_3a7c1e9b';
const SYNTHETIC_BODY_MARKER = 'SYNTH_PAGE_BODY_MARKER_4e8f';
const SYNTHETIC_URL_PATH = '/secret-debug-path-6d2a';
const SYNTHETIC_RAW_ERROR = 'SYNTH_RAW_EXCEPTION_TEXT_5b9c';

const FAILURE_LINE_RE = /^signup-browser failed: step=([a-z-]+) code=([A-Z0-9_]+)\n$/;

const work = mkdtempSync(join(tmpdir(), 'launch-signup-browser-test-'));

try {
  const passwordFile = join(work, 'password');
  const caFile = join(work, 'ca.crt');
  const driverDir = join(work, 'fake-playwright');
  const driverIndex = join(driverDir, 'index.mjs');
  const mockHttpsPath = join(work, 'mock-https.mjs');

  writeFileSync(passwordFile, SYNTHETIC_PASSWORD, 'utf8');
  writeFileSync(caFile, '-----BEGIN CERTIFICATE-----\nMOCK\n-----END CERTIFICATE-----\n', 'utf8');

  writeFileSync(
    mockHttpsPath,
    `
import { EventEmitter } from 'node:events';
import { createRequire, syncBuiltinESMExports } from 'node:module';
import { Readable } from 'node:stream';

const require = createRequire(import.meta.url);
const https = require('node:https');

const mode = process.env.TEST_MAIL_MODE || 'ok';
const email = process.env.ACCOUNT_EMAIL || '';
const token = process.env.TEST_SYNTHETIC_TOKEN || '';
const rawLeak = process.env.TEST_RAW_LEAK || '';

https.get = (_options, callback) => {
  const req = new EventEmitter();
  req.destroy = (err) => {
    if (err) queueMicrotask(() => req.emit('error', err));
    return req;
  };
  queueMicrotask(() => {
    if (mode === 'timeout') {
      req.emit('timeout');
      return;
    }
    if (mode === 'network-error') {
      req.emit('error', new Error(\`TLS failed for \${email} token=\${token} \${rawLeak}\`));
      return;
    }
    let payload;
    let statusCode = 200;
    if (mode === 'http-500') {
      statusCode = 500;
      payload = \`server error \${email} token=\${token} \${rawLeak}\`;
    } else if (mode === 'invalid-json') {
      payload = \`not-json \${email} https://ggyaal.com/verify?token=\${token} \${rawLeak}\`;
    } else if (mode === 'duplicate') {
      payload = JSON.stringify([
        { to: [email], text: \`https://ggyaal.com/verify?token=\${token}\` },
        { to: [email], text: \`https://ggyaal.com/verify?token=\${token}\` },
      ]);
    } else if (mode === 'missing-link') {
      payload = JSON.stringify([
        { to: [email], text: \`Hello \${email}, no link here \${rawLeak}\` },
      ]);
    } else {
      payload = JSON.stringify([
        { to: [email], text: \`Verify https://ggyaal.com/verify?token=\${token} for \${email}\` },
      ]);
    }
    const res = Readable.from([payload]);
    res.statusCode = statusCode;
    callback(res);
  });
  return req;
};
syncBuiltinESMExports();
`,
    'utf8',
  );

  // Create fake playwright-core/index.mjs
  mkdirSync(driverDir, { recursive: true });
  writeFileSync(
    driverIndex,
    `
const scenario = process.env.TEST_SCENARIO || 'happy';
const email = process.env.ACCOUNT_EMAIL || '';
const password = process.env.TEST_SYNTHETIC_PASSWORD || '';
const token = process.env.TEST_SYNTHETIC_TOKEN || '';
const fragment = process.env.TEST_SYNTHETIC_FRAGMENT || '';
const bodyMarker = process.env.TEST_BODY_MARKER || '';
const urlPath = process.env.TEST_URL_PATH || '';
const rawError = process.env.TEST_RAW_LEAK || '';

function poisonedError(kind = 'Error') {
  const err = new Error(
    \`\${rawError} url=https://ggyaal.com\${urlPath}?email=\${email}&secret=\${token}#\${fragment} email=\${email} password=\${password} token=\${token}\`,
  );
  if (kind === 'TimeoutError') {
    err.name = 'TimeoutError';
  } else {
    err.name = \`LeakName_\${email}\`;
    err.code = \`LEAK_CODE_\${token}\`;
  }
  return err;
}

export const chromium = {
  async launch() {
    if (scenario === 'launch-fail') {
      throw poisonedError('Error');
    }
    let currentUrl = \`https://ggyaal.com\${urlPath}?email=\${email}&token=\${token}#\${fragment}\`;

    function makeLocator(desc) {
      const locator = {
        async fill() {},
        async click() {
          if (scenario === 'login-fail' && desc === 'locator:button[type=submit]') {
            currentUrl = \`https://auth.ggyaal.com\${urlPath}?email=\${email}#\${fragment}\`;
            throw poisonedError('Error');
          }
        },
        async waitFor() {
          if (scenario === 'register-timeout' && desc === 'heading:메일함을 확인해 주세요') {
            currentUrl = \`https://ggyaal.com\${urlPath}?email=\${email}&token=\${token}#\${fragment}\`;
            throw poisonedError('TimeoutError');
          }
          if (
            (scenario === 'register-error' || scenario === 'register-and-close-fail') &&
            desc === 'heading:메일함을 확인해 주세요'
          ) {
            currentUrl = \`https://ggyaal.com\${urlPath}?email=\${email}&token=\${token}#\${fragment}\`;
            throw poisonedError('Error');
          }
          if (scenario === 'verify-timeout' && desc === 'button:이메일 인증하기') {
            throw poisonedError('TimeoutError');
          }
          if (scenario === 'profile-timeout' && desc === 'text:프로필을 저장했습니다.') {
            currentUrl = \`https://ggyaal.com/me\${urlPath}?email=\${email}\`;
            throw poisonedError('TimeoutError');
          }
        },
        async isVisible() {
          return true;
        },
        async innerText() {
          return \`\${bodyMarker} email=\${email} token=\${token} password=\${password}\`;
        },
        or() {
          return locator;
        },
        first() {
          return locator;
        },
        getByRole(role, opts = {}) {
          return makeLocator(\`\${role}:\${opts.name || ''}\`);
        },
        getByLabel(label) {
          return makeLocator(\`label:\${label}\`);
        },
      };
      return locator;
    }

    return {
      version() {
        return '131.0.0.0-mock';
      },
      async newContext() {
        const context = {
          setDefaultTimeout() {},
          async close() {},
          async newPage() {
            return {
              context() {
                return context;
              },
              url() {
                return currentUrl;
              },
              async goto(url) {
                if (url.startsWith('https://ggyaal.com/verify?token=')) {
                  currentUrl =
                    scenario === 'verify-token-stays' || scenario === 'verify-timeout'
                      ? url
                      : 'https://ggyaal.com/verify';
                } else {
                  currentUrl = url;
                }
              },
              async waitForURL(url) {
                currentUrl = url;
              },
              async reload() {},
              async evaluate() {
                return { authenticated: scenario === 'logout-still-auth' };
              },
              getByLabel(label) {
                return makeLocator(\`label:\${label}\`);
              },
              getByRole(role, opts = {}) {
                return makeLocator(\`\${role}:\${opts.name || ''}\`);
              },
              getByText(text) {
                return makeLocator(\`text:\${text}\`);
              },
              locator(selector) {
                return makeLocator(\`locator:\${selector}\`);
              },
            };
          },
        };
        return context;
      },
      async close() {
        if (scenario === 'close-fail' || scenario === 'register-and-close-fail') {
          throw poisonedError('Error');
        }
      },
    };
  },
};
`,
    'utf8',
  );

  let caseIndex = 0;
  function runCase({
    name,
    scenario = 'happy',
    mailMode = 'ok',
    driverArg = driverDir,
    passwordPath = passwordFile,
    caPath = caFile,
    tokenPath,
    accountEmail = SYNTHETIC_EMAIL,
  }) {
    caseIndex += 1;
    const tokenFile = tokenPath ?? join(work, `token-${caseIndex}`);
    const args = ['--import', pathToFileURL(mockHttpsPath).href, targetScript];
    if (driverArg !== null) args.push(driverArg);
    const result = spawnSync(process.execPath, args, {
        cwd: repoRoot,
        encoding: 'utf8',
        timeout: 15_000,
        env: {
          PATH: process.env.PATH,
          EDGE_ADDRESS: '127.0.0.1',
          MAIL_ADDRESS: '127.0.0.1',
          MAIL_CA: caPath,
          ACCOUNT_EMAIL: accountEmail,
          PASSWORD_FILE: passwordPath,
          TOKEN_FILE: tokenFile,
          TEST_SCENARIO: scenario,
          TEST_MAIL_MODE: mailMode,
          TEST_SYNTHETIC_PASSWORD: SYNTHETIC_PASSWORD,
          TEST_SYNTHETIC_TOKEN: SYNTHETIC_TOKEN,
          TEST_SYNTHETIC_FRAGMENT: SYNTHETIC_FRAGMENT,
          TEST_BODY_MARKER: SYNTHETIC_BODY_MARKER,
          TEST_URL_PATH: SYNTHETIC_URL_PATH,
          TEST_RAW_LEAK: SYNTHETIC_RAW_ERROR,
        },
      },
    );
    return { name, tokenFile, ...result };
  }

  const forbiddenLeaks = [
    SYNTHETIC_EMAIL,
    SYNTHETIC_PASSWORD,
    SYNTHETIC_TOKEN,
    SYNTHETIC_FRAGMENT,
    SYNTHETIC_BODY_MARKER,
    SYNTHETIC_URL_PATH,
    SYNTHETIC_RAW_ERROR,
    'https://ggyaal.com',
    'https://auth.ggyaal.com',
    'At https://',
    'token=',
    'LeakName_',
    'LEAK_CODE_',
    work,
    'file://',
  ];

  function assertNoLeaks(run) {
    const combined = `${run.stdout}${run.stderr}`;
    for (const marker of forbiddenLeaks) {
      assert.equal(
        combined.includes(marker),
        false,
        `[${run.name}] leaked forbidden marker ${JSON.stringify(marker)} in output:\nSTDOUT:\n${run.stdout}\nSTDERR:\n${run.stderr}`,
      );
    }
  }

  function assertFailureCase(options, expectedStep, expectedCode) {
    const run = runCase(options);
    assert.equal(run.signal, null, `[${run.name}] exited by signal ${run.signal}`);
    assert.equal(
      run.status,
      1,
      `[${run.name}] expected exit code 1, got ${run.status}\nSTDOUT:\n${run.stdout}\nSTDERR:\n${run.stderr}`,
    );
    assertNoLeaks(run);
    const match = run.stderr.match(FAILURE_LINE_RE);
    assert.ok(
      match,
      `[${run.name}] stderr must contain only fixed step and safe error code, got:\n${run.stderr}`,
    );
    assert.equal(match[1], expectedStep, `[${run.name}] unexpected step name`);
    assert.equal(match[2], expectedCode, `[${run.name}] unexpected error code`);
  }

  // Failure-path regression cases
  assertFailureCase({ name: 'register timeout', scenario: 'register-timeout' }, 'register', 'TIMEOUT');
  assertFailureCase({ name: 'register generic error', scenario: 'register-error' }, 'register', 'STEP_FAILED');
  assertFailureCase(
    { name: 'mail invalid json', mailMode: 'invalid-json' },
    'mail',
    'MAIL_RECEIVER_INVALID_RESPONSE',
  );
  assertFailureCase({ name: 'mail http 500', mailMode: 'http-500' }, 'mail', 'MAIL_RECEIVER_HTTP_ERROR');
  assertFailureCase(
    { name: 'mail duplicate', mailMode: 'duplicate' },
    'mail',
    'MULTIPLE_VERIFICATION_MAILS',
  );
  assertFailureCase(
    { name: 'mail missing link', mailMode: 'missing-link' },
    'mail',
    'VERIFICATION_LINK_MISSING',
  );
  assertFailureCase({ name: 'mail timeout', mailMode: 'timeout' }, 'mail', 'MAIL_RECEIVER_TIMEOUT');
  assertFailureCase(
    { name: 'mail network error', mailMode: 'network-error' },
    'mail',
    'MAIL_RECEIVER_REQUEST_FAILED',
  );
  assertFailureCase(
    {
      name: 'mail unreadable CA',
      caPath: join(work, `missing-ca-${SYNTHETIC_EMAIL}-${SYNTHETIC_TOKEN}.crt`),
    },
    'mail',
    'MAIL_CA_READ_FAILED',
  );
  assertFailureCase(
    { name: 'verify token stays in URL', scenario: 'verify-token-stays' },
    'verify',
    'TOKEN_STAYS_IN_URL',
  );
  assertFailureCase({ name: 'verify timeout', scenario: 'verify-timeout' }, 'verify', 'TIMEOUT');
  assertFailureCase({ name: 'login failure', scenario: 'login-fail' }, 'login', 'STEP_FAILED');
  assertFailureCase({ name: 'profile timeout', scenario: 'profile-timeout' }, 'profile', 'TIMEOUT');
  assertFailureCase(
    { name: 'logout still authenticated', scenario: 'logout-still-auth' },
    'logout',
    'SESSION_STILL_AUTHENTICATED',
  );
  assertFailureCase(
    {
      name: 'init unreadable password file',
      passwordPath: join(work, `missing-password-${SYNTHETIC_EMAIL}-${SYNTHETIC_TOKEN}`),
    },
    'init',
    'PASSWORD_READ_FAILED',
  );
  assertFailureCase(
    {
      name: 'init missing driver',
      driverArg: join(work, `missing-driver-${SYNTHETIC_TOKEN}`),
    },
    'init',
    'DRIVER_LOAD_FAILED',
  );
  assertFailureCase({ name: 'browser launch failure', scenario: 'launch-fail' }, 'launch', 'BROWSER_LAUNCH_FAILED');
  assertFailureCase(
    {
      name: 'mail token write failure',
      tokenPath: join(work, `missing-dir-${SYNTHETIC_EMAIL}`, `token-${SYNTHETIC_TOKEN}`),
    },
    'mail',
    'TOKEN_WRITE_FAILED',
  );
  assertFailureCase(
    {
      name: 'init missing config',
      driverArg: null,
    },
    'init',
    'INVALID_CONFIG',
  );
  assertFailureCase(
    { name: 'register failure plus close failure', scenario: 'register-and-close-fail' },
    'register',
    'STEP_FAILED',
  );
  assertFailureCase({ name: 'close failure after success', scenario: 'close-fail' }, 'close', 'BROWSER_CLOSE_FAILED');

  // Happy-path sanity check
  const happy = runCase({ name: 'happy path', scenario: 'happy' });
  assert.equal(happy.signal, null);
  assert.equal(happy.status, 0, `happy path failed:\nSTDOUT:\n${happy.stdout}\nSTDERR:\n${happy.stderr}`);
  assert.equal(happy.stderr, '');
  assertNoLeaks(happy);
  assert.deepEqual(happy.stdout.trim().split('\n'), [
    'Chrome 131.0.0.0-mock',
    'registered',
    'verified',
    'logged in',
    'profile edited',
    'logged out',
  ]);
  assert.equal(readFileSync(happy.tokenFile, 'utf8'), `${SYNTHETIC_TOKEN}\n`);

  console.log('Launch signup browser failure-path regression checks passed (22 cases)');
} finally {
  rmSync(work, { recursive: true, force: true });
}
