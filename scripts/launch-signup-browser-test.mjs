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
const SYNTHETIC_TOKEN = 'test_' + '2'.repeat(21);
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
    let contextCount = 0;

    return {
      version() {
        return '131.0.0.0-mock';
      },
      async newContext() {
        contextCount += 1;
        const contextId = contextCount;
        const context = {
          setDefaultTimeout() {},
          async storageState() {
            if (scenario === 'theme-fresh-context-not-empty' && contextId === 3) {
              return {
                cookies: [{ name: '__Host-session', value: token }],
                origins: [],
              };
            }
            return { cookies: [], origins: [] };
          },
          async close() {},
          async newPage() {
            let currentThemeValue = scenario === 'theme-bad-default' ? 'DARK' : 'SYSTEM';
            let currentThemeAttr = scenario === 'theme-bad-default' ? 'dark' : 'system';
            const waiters = [];

            function emitResponse(method, url, status, body, invalidJson = false) {
              const response = {
                url: () => url,
                status: () => status,
                request: () => ({ method: () => method }),
                async json() {
                  if (invalidJson) throw poisonedError('Error');
                  return body;
                },
              };
              for (let i = 0; i < waiters.length; i += 1) {
                if (waiters[i].predicate(response)) {
                  const [waiter] = waiters.splice(i, 1);
                  waiter.resolve(response);
                  return;
                }
              }
            }

            function failWaiter(method, url, error) {
              const probe = {
                url: () => url,
                status: () => 200,
                request: () => ({ method: () => method }),
              };
              for (let i = 0; i < waiters.length; i += 1) {
                if (waiters[i].predicate(probe)) {
                  const [waiter] = waiters.splice(i, 1);
                  waiter.reject(error);
                  return;
                }
              }
            }

            function makeLocator(desc) {
              const locator = {
                async fill() {},
                async inputValue() {
                  if (desc === 'label:테마') return currentThemeValue;
                  return '';
                },
                async getAttribute(name) {
                  if (desc === 'locator:html' && name === 'data-theme') return currentThemeAttr;
                  return null;
                },
                async selectOption(value) {
                  if (desc === 'label:테마') {
                    const url = 'https://ggyaal.com/api/v1/me/profile';
                    if (scenario === 'theme-patch-timeout') {
                      failWaiter('PATCH', url, poisonedError('TimeoutError'));
                      return;
                    }
                    if (scenario === 'theme-patch-500') {
                      emitResponse('PATCH', url, 500, { detail: \`\${rawError} \${email} \${token}\` });
                      return;
                    }
                    if (scenario === 'theme-patch-invalid-json') {
                      emitResponse('PATCH', url, 200, null, true);
                      return;
                    }
                    if (scenario === 'theme-patch-mismatch') {
                      emitResponse('PATCH', url, 200, { preferences: { appearanceMode: 'SYSTEM' } });
                      return;
                    }
                    currentThemeValue = value;
                    currentThemeAttr = String(value).toLowerCase();
                    emitResponse('PATCH', url, 200, { preferences: { appearanceMode: value } });
                  }
                },
                async click() {
                  if (scenario === 'login-fail' && desc === 'locator:button[type=submit]') {
                    currentUrl = \`https://auth.ggyaal.com\${urlPath}?email=\${email}#\${fragment}\`;
                    throw poisonedError('Error');
                  }
                  if (desc === 'locator:button[type=submit]' && contextId === 3) {
                    const url = 'https://ggyaal.com/api/v1/me/profile';
                    if (scenario === 'theme-get-timeout') {
                      failWaiter('GET', url, poisonedError('TimeoutError'));
                      return;
                    }
                    if (scenario === 'theme-get-500') {
                      emitResponse('GET', url, 500, { detail: \`\${rawError} \${email} \${token}\` });
                      return;
                    }
                    if (scenario === 'theme-get-invalid-json') {
                      emitResponse('GET', url, 200, null, true);
                      return;
                    }
                    if (scenario === 'theme-get-mismatch') {
                      emitResponse('GET', url, 200, { preferences: { locale: 'ko-KR' } });
                      return;
                    }
                    currentThemeAttr = 'dark';
                    emitResponse('GET', url, 200, {
                      preferences: { locale: 'ko-KR', appearanceMode: 'DARK' },
                    });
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
                  if (
                    scenario === 'theme-restore-attr-timeout' &&
                    contextId === 3 &&
                    desc === 'locator:html[data-theme="dark"]'
                  ) {
                    currentUrl = \`https://ggyaal.com/\${urlPath}?email=\${email}\`;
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
              context() {
                return context;
              },
              url() {
                return currentUrl;
              },
              async addInitScript() {},
              waitForResponse(predicate) {
                return new Promise((resolve, reject) => {
                  waiters.push({ predicate, resolve, reject });
                });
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
              async evaluate(fn) {
                if (String(fn).includes('__initialLocalStorageLength')) {
                  return scenario === 'theme-fresh-storage-not-empty' ? 1 : 0;
                }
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
    { name: 'theme unexpected default', scenario: 'theme-bad-default' },
    'theme-save',
    'THEME_UNEXPECTED_DEFAULT',
  );
  assertFailureCase(
    { name: 'theme patch http 500', scenario: 'theme-patch-500' },
    'theme-save',
    'THEME_PATCH_FAILED',
  );
  assertFailureCase(
    { name: 'theme patch invalid json', scenario: 'theme-patch-invalid-json' },
    'theme-save',
    'THEME_PATCH_INVALID_RESPONSE',
  );
  assertFailureCase(
    { name: 'theme patch mismatch', scenario: 'theme-patch-mismatch' },
    'theme-save',
    'THEME_PATCH_MISMATCH',
  );
  assertFailureCase(
    { name: 'theme patch timeout', scenario: 'theme-patch-timeout' },
    'theme-save',
    'TIMEOUT',
  );
  assertFailureCase(
    { name: 'theme restore fresh context not empty', scenario: 'theme-fresh-context-not-empty' },
    'theme-restore',
    'FRESH_CONTEXT_NOT_EMPTY',
  );
  assertFailureCase(
    { name: 'theme restore fresh storage not empty', scenario: 'theme-fresh-storage-not-empty' },
    'theme-restore',
    'FRESH_STORAGE_NOT_EMPTY',
  );
  assertFailureCase(
    { name: 'theme restore get http 500', scenario: 'theme-get-500' },
    'theme-restore',
    'THEME_GET_FAILED',
  );
  assertFailureCase(
    { name: 'theme restore get invalid json', scenario: 'theme-get-invalid-json' },
    'theme-restore',
    'THEME_GET_INVALID_RESPONSE',
  );
  assertFailureCase(
    { name: 'theme restore get mismatch', scenario: 'theme-get-mismatch' },
    'theme-restore',
    'THEME_GET_MISMATCH',
  );
  assertFailureCase(
    { name: 'theme restore get timeout', scenario: 'theme-get-timeout' },
    'theme-restore',
    'TIMEOUT',
  );
  assertFailureCase(
    { name: 'theme restore data-theme timeout', scenario: 'theme-restore-attr-timeout' },
    'theme-restore',
    'TIMEOUT',
  );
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
    'theme saved',
    'theme restored in fresh session',
    'logged out',
  ]);
  assert.equal(readFileSync(happy.tokenFile, 'utf8'), `${SYNTHETIC_TOKEN}\n`);

  console.log('Launch signup browser failure-path regression checks passed (34 cases)');
} finally {
  rmSync(work, { recursive: true, force: true });
}
