// Drives the real site in Chrome for scripts/launch-check.sh signup: registration, received mail,
// verification, login, own profile, theme persistence across a fresh session and logout. The
// account is synthetic and lives for one run.
import { readFileSync, writeFileSync } from 'node:fs';
import { get } from 'node:https';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const { EDGE_ADDRESS, MAIL_ADDRESS, MAIL_CA, ACCOUNT_EMAIL, PASSWORD_FILE, TOKEN_FILE } = process.env;
const site = 'https://ggyaal.com';
const bio = 'edited in the browser';
const defaultTheme = 'SYSTEM';
const defaultThemeAttr = 'system';
const savedTheme = 'DARK';
const savedThemeAttr = 'dark';

const ALLOWED_STEPS = new Set([
  'init',
  'launch',
  'register',
  'mail',
  'verify',
  'login',
  'profile',
  'theme-save',
  'theme-restore',
  'logout',
  'close',
]);

const ALLOWED_ERROR_CODES = new Set([
  'INVALID_CONFIG',
  'DRIVER_LOAD_FAILED',
  'PASSWORD_READ_FAILED',
  'BROWSER_LAUNCH_FAILED',
  'BROWSER_CLOSE_FAILED',
  'MAIL_CA_READ_FAILED',
  'MAIL_RECEIVER_TIMEOUT',
  'MAIL_RECEIVER_REQUEST_FAILED',
  'MAIL_RECEIVER_HTTP_ERROR',
  'MAIL_RECEIVER_INVALID_RESPONSE',
  'MULTIPLE_VERIFICATION_MAILS',
  'VERIFICATION_LINK_MISSING',
  'VERIFICATION_MAIL_TIMEOUT',
  'TOKEN_WRITE_FAILED',
  'TOKEN_STAYS_IN_URL',
  'THEME_UNEXPECTED_DEFAULT',
  'THEME_PATCH_FAILED',
  'THEME_PATCH_INVALID_RESPONSE',
  'THEME_PATCH_MISMATCH',
  'FRESH_CONTEXT_NOT_EMPTY',
  'FRESH_STORAGE_NOT_EMPTY',
  'THEME_GET_FAILED',
  'THEME_GET_INVALID_RESPONSE',
  'THEME_GET_MISMATCH',
  'SESSION_STILL_AUTHENTICATED',
  'TIMEOUT',
  'STEP_FAILED',
]);

class SafeFailure extends Error {
  constructor(code) {
    super(code);
    this.safeCode = code;
  }
}

function safeErrorCode(error) {
  try {
    if (error instanceof SafeFailure && ALLOWED_ERROR_CODES.has(error.safeCode)) {
      return error.safeCode;
    }
    if (error && typeof error === 'object' && error.name === 'TimeoutError') {
      return 'TIMEOUT';
    }
  } catch {
    return 'STEP_FAILED';
  }
  return 'STEP_FAILED';
}

function check(condition, code) {
  if (!condition) throw new SafeFailure(code);
}
const pause = (ms) => new Promise((done) => setTimeout(done, ms));

let step = 'init';
let failed = false;

function reportFailure(failedStep, error) {
  if (failed) return;
  failed = true;
  const safeStep = ALLOWED_STEPS.has(failedStep) ? failedStep : 'unknown';
  const safeCode = safeErrorCode(error);
  // Never print page bodies, URLs, or raw exception messages/stacks in public run logs.
  console.error(`signup-browser failed: step=${safeStep} code=${safeCode}`);
  process.exitCode = 1;
}

process.on('unhandledRejection', (reason) => {
  reportFailure(step, reason);
});
process.on('uncaughtException', (error) => {
  reportFailure(step, error);
  process.exit(1);
});

function mails() {
  let ca;
  try {
    ca = readFileSync(MAIL_CA);
  } catch {
    return Promise.reject(new SafeFailure('MAIL_CA_READ_FAILED'));
  }
  return new Promise((done, fail) => {
    const options = {
      host: MAIL_ADDRESS,
      servername: 'api.resend.com',
      path: '/emails',
      ca,
      timeout: 10_000,
    };
    get(options, async (response) => {
      try {
        if (response.statusCode !== undefined && (response.statusCode < 200 || response.statusCode >= 300)) {
          response.resume();
          fail(new SafeFailure('MAIL_RECEIVER_HTTP_ERROR'));
          return;
        }
        let body = '';
        for await (const part of response) body += part;
        const parsed = JSON.parse(body);
        if (!Array.isArray(parsed)) {
          fail(new SafeFailure('MAIL_RECEIVER_INVALID_RESPONSE'));
          return;
        }
        done(parsed);
      } catch {
        fail(new SafeFailure('MAIL_RECEIVER_INVALID_RESPONSE'));
      }
    })
      .on('timeout', function () {
        this.destroy(new SafeFailure('MAIL_RECEIVER_TIMEOUT'));
      })
      .on('error', (error) => {
        fail(error instanceof SafeFailure ? error : new SafeFailure('MAIL_RECEIVER_REQUEST_FAILED'));
      });
  });
}

async function receivedLink() {
  for (let attempt = 0; attempt < 60; attempt += 1) {
    const mine = (await mails()).filter((item) => {
      const to = item?.to;
      return (Array.isArray(to) || typeof to === 'string') && to.includes(ACCOUNT_EMAIL);
    });
    check(mine.length <= 1, 'MULTIPLE_VERIFICATION_MAILS');
    if (mine.length === 1) {
      const text = typeof mine[0]?.text === 'string' ? mine[0].text : '';
      const link = text.match(/https:\/\/ggyaal\.com\/verify\?token=([A-Za-z0-9_-]+)/);
      check(link, 'VERIFICATION_LINK_MISSING');
      return { url: link[0], token: link[1] };
    }
    await pause(1_000);
  }
  throw new SafeFailure('VERIFICATION_MAIL_TIMEOUT');
}

let browser;
let page;

async function open() {
  // The certificate stands in for that of Cloudflare, which this check does not cover.
  const context = await browser.newContext({ ignoreHTTPSErrors: true, locale: 'ko-KR' });
  context.setDefaultTimeout(20_000);
  page = await context.newPage();
}
const button = (name, scope = page) => scope.getByRole('button', { name, exact: true });
const heading = (name) => page.getByRole('heading', { name, exact: true });
const isProfileResponse = (method) => (response) => {
  try {
    const parsed = new URL(response.url());
    return (
      response.request().method() === method &&
      parsed.origin === site &&
      parsed.pathname === '/api/v1/me/profile'
    );
  } catch {
    return false;
  }
};
async function readJson(response, code) {
  try {
    return await response.json();
  } catch {
    throw new SafeFailure(code);
  }
}

try {
  step = 'init';
  const driverArg = process.argv[2];
  if (
    !driverArg ||
    !EDGE_ADDRESS ||
    !MAIL_ADDRESS ||
    !MAIL_CA ||
    !ACCOUNT_EMAIL ||
    !PASSWORD_FILE ||
    !TOKEN_FILE
  ) {
    throw new SafeFailure('INVALID_CONFIG');
  }

  let chromium;
  try {
    ({ chromium } = await import(pathToFileURL(resolve(driverArg, 'index.mjs')).href));
    if (!chromium || typeof chromium.launch !== 'function') {
      throw new SafeFailure('DRIVER_LOAD_FAILED');
    }
  } catch {
    throw new SafeFailure('DRIVER_LOAD_FAILED');
  }

  let password;
  try {
    password = readFileSync(PASSWORD_FILE, 'utf8');
  } catch {
    throw new SafeFailure('PASSWORD_READ_FAILED');
  }

  step = 'launch';
  try {
    browser = await chromium.launch({
      channel: 'chrome',
      // Both names lead to the test edge. No other name resolves, so nothing leaves this machine.
      args: [
        `--host-resolver-rules=MAP ggyaal.com ${EDGE_ADDRESS}, MAP auth.ggyaal.com ${EDGE_ADDRESS}, MAP * ~NOTFOUND`,
      ],
    });
  } catch (error) {
    throw error?.name === 'TimeoutError' ? error : new SafeFailure('BROWSER_LAUNCH_FAILED');
  }
  console.log(`Chrome ${browser.version()}`);

  step = 'register';
  await open();
  await page.goto(`${site}/signup`);
  await page.getByLabel('이메일', { exact: true }).fill(ACCOUNT_EMAIL);
  await page.getByLabel('비밀번호', { exact: true }).fill(password);
  await page.getByLabel('비밀번호 확인', { exact: true }).fill(password);
  await button('가입 신청').click();
  await heading('메일함을 확인해 주세요').waitFor();
  console.log('registered');

  step = 'mail';
  const { url, token } = await receivedLink();
  try {
    writeFileSync(TOKEN_FILE, `${token}\n`);
  } catch {
    throw new SafeFailure('TOKEN_WRITE_FAILED');
  }

  step = 'verify';
  // Another browser opens the link, as a mail application may do.
  await page.context().close();
  await open();
  await page.goto(url);
  const verify = button('이메일 인증하기');
  await verify.waitFor();
  check(page.url() === `${site}/verify`, 'TOKEN_STAYS_IN_URL');
  await verify.click();
  await heading('이메일을 인증했습니다').waitFor();
  console.log('verified');

  step = 'login';
  await page.getByRole('main').getByRole('link', { name: '로그인', exact: true }).click();
  await page.waitForURL('https://auth.ggyaal.com/login');
  await page.locator('input[name=username]').fill(ACCOUNT_EMAIL);
  await page.locator('input[name=password]').fill(password);
  await page.locator('button[type=submit]').click();
  await page.waitForURL(`${site}/`);
  await button('계정 메뉴').waitFor();
  console.log('logged in');

  step = 'profile';
  // The profile arrives through Kafka, so the page may first say that it is not ready.
  await page.goto(`${site}/me`);
  const edit = button('프로필 편집');
  for (let attempt = 0; attempt < 30; attempt += 1) {
    await edit.or(button('다시 시도')).first().waitFor();
    if (await edit.isVisible()) break;
    await pause(1_000);
    await page.reload();
  }
  await edit.click();
  const dialog = page.getByRole('dialog');
  await dialog.getByLabel('소개', { exact: true }).fill(bio);
  await button('저장', dialog).click();
  await page.getByText('프로필을 저장했습니다.', { exact: true }).waitFor();
  await page.reload();
  await page.getByText(bio, { exact: true }).waitFor();
  console.log('profile edited');

  step = 'theme-save';
  const themeSelect = page.getByRole('main').getByLabel('테마', { exact: true });
  check((await themeSelect.inputValue()) === defaultTheme, 'THEME_UNEXPECTED_DEFAULT');
  check(
    (await page.locator('html').getAttribute('data-theme')) === defaultThemeAttr,
    'THEME_UNEXPECTED_DEFAULT',
  );
  const patchResponsePromise = page.waitForResponse(isProfileResponse('PATCH'));
  patchResponsePromise.catch(() => {});
  await themeSelect.selectOption(savedTheme);
  const patchResponse = await patchResponsePromise;
  check(patchResponse.status() === 200, 'THEME_PATCH_FAILED');
  const patchedProfile = await readJson(patchResponse, 'THEME_PATCH_INVALID_RESPONSE');
  check(patchedProfile?.preferences?.appearanceMode === savedTheme, 'THEME_PATCH_MISMATCH');
  await page.locator(`html[data-theme="${savedThemeAttr}"]`).waitFor({ state: 'attached' });
  console.log('theme saved');

  step = 'theme-restore';
  // A fresh browser context has no cookies or localStorage, so only the server can restore the theme.
  await page.context().close();
  await open();
  const initialState = await page.context().storageState();
  check(
    initialState.cookies.length === 0 && initialState.origins.length === 0,
    'FRESH_CONTEXT_NOT_EMPTY',
  );
  await page.addInitScript((expectedOrigin) => {
    if (
      location.origin === expectedOrigin &&
      !('__initialLocalStorageLength' in window)
    ) {
      window.__initialLocalStorageLength = window.localStorage.length;
    }
  }, site);
  await page.goto(`${site}/api/v1/auth/login?returnTo=%2F`);
  await page.waitForURL('https://auth.ggyaal.com/login');
  await page.locator('input[name=username]').fill(ACCOUNT_EMAIL);
  await page.locator('input[name=password]').fill(password);
  const profileResponsePromise = page.waitForResponse(isProfileResponse('GET'));
  profileResponsePromise.catch(() => {});
  await page.locator('button[type=submit]').click();
  await page.waitForURL(`${site}/`);
  const profileResponse = await profileResponsePromise;
  check(profileResponse.status() === 200, 'THEME_GET_FAILED');
  const restoredProfile = await readJson(profileResponse, 'THEME_GET_INVALID_RESPONSE');
  check(restoredProfile?.preferences?.appearanceMode === savedTheme, 'THEME_GET_MISMATCH');
  await page.locator(`html[data-theme="${savedThemeAttr}"]`).waitFor({ state: 'attached' });
  const initialStorageLength = await page.evaluate(() => window.__initialLocalStorageLength);
  check(initialStorageLength === 0, 'FRESH_STORAGE_NOT_EMPTY');
  await button('계정 메뉴').waitFor();
  console.log('theme restored in fresh session');

  step = 'logout';
  await button('계정 메뉴').click();
  await button('로그아웃').click();
  await page.getByText('로그아웃했습니다.').waitFor();
  const session = await page.evaluate(async () => (await fetch('/api/v1/session')).json());
  check(session.authenticated === false, 'SESSION_STILL_AUTHENTICATED');
  // The login at Auth has ended too: it asks for the password again.
  await page.goto(`${site}/api/v1/auth/login?returnTo=%2F`);
  await page.waitForURL('https://auth.ggyaal.com/login');
  await page.locator('input[name=password]').waitFor();
  console.log('logged out');
} catch (error) {
  reportFailure(step, error);
} finally {
  if (browser) {
    try {
      await browser.close();
    } catch {
      if (!failed) {
        reportFailure('close', new SafeFailure('BROWSER_CLOSE_FAILED'));
      }
    }
  }
}
