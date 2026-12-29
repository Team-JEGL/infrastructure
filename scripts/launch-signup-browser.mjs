// Drives the real site in Chrome for scripts/launch-check.sh signup: registration, received mail,
// verification, login, own profile and logout. The account is synthetic and lives for one run.
import { readFileSync, writeFileSync } from 'node:fs';
import { get } from 'node:https';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const { EDGE_ADDRESS, MAIL_ADDRESS, MAIL_CA, ACCOUNT_EMAIL, PASSWORD_FILE, TOKEN_FILE } = process.env;
const { chromium } = await import(pathToFileURL(resolve(process.argv[2], 'index.mjs')).href);
const password = readFileSync(PASSWORD_FILE, 'utf8');
const site = 'https://ggyaal.com';
const bio = 'edited in the browser';

function check(condition, message) {
  if (!condition) throw new Error(message);
}
const pause = (ms) => new Promise((done) => setTimeout(done, ms));

function mails() {
  return new Promise((done, fail) => {
    const options = {
      host: MAIL_ADDRESS,
      servername: 'api.resend.com',
      path: '/emails',
      ca: readFileSync(MAIL_CA),
      timeout: 10_000,
    };
    get(options, async (response) => {
      try {
        let body = '';
        for await (const part of response) body += part;
        done(JSON.parse(body));
      } catch (error) {
        fail(error);
      }
    })
      .on('timeout', function () {
        this.destroy(new Error('the mail receiver did not answer'));
      })
      .on('error', fail);
  });
}
async function receivedLink() {
  for (let attempt = 0; attempt < 60; attempt += 1) {
    const mine = (await mails()).filter(({ to }) => to.includes(ACCOUNT_EMAIL));
    check(mine.length <= 1, 'more than one verification mail');
    if (mine.length === 1) {
      const link = mine[0].text.match(/https:\/\/ggyaal\.com\/verify\?token=([A-Za-z0-9_-]+)/);
      check(link, 'the mail has no verification link');
      return { url: link[0], token: link[1] };
    }
    await pause(1_000);
  }
  throw new Error('no verification mail');
}

const browser = await chromium.launch({
  channel: 'chrome',
  // Both names lead to the test edge. No other name resolves, so nothing leaves this machine.
  args: [
    `--host-resolver-rules=MAP ggyaal.com ${EDGE_ADDRESS}, MAP auth.ggyaal.com ${EDGE_ADDRESS}, MAP * ~NOTFOUND`,
  ],
});
console.log(`Chrome ${browser.version()}`);
let page;
async function open() {
  // The certificate stands in for that of Cloudflare, which this check does not cover.
  const context = await browser.newContext({ ignoreHTTPSErrors: true, locale: 'ko-KR' });
  context.setDefaultTimeout(20_000);
  page = await context.newPage();
}
const button = (name, scope = page) => scope.getByRole('button', { name, exact: true });
const heading = (name) => page.getByRole('heading', { name, exact: true });

try {
  await open();
  await page.goto(`${site}/signup`);
  await page.getByLabel('이메일', { exact: true }).fill(ACCOUNT_EMAIL);
  await page.getByLabel('비밀번호', { exact: true }).fill(password);
  await page.getByLabel('비밀번호 확인', { exact: true }).fill(password);
  await button('가입 신청').click();
  await heading('메일함을 확인해 주세요').waitFor();
  console.log('registered');

  const { url, token } = await receivedLink();
  writeFileSync(TOKEN_FILE, `${token}\n`);
  // Another browser opens the link, as a mail application may do.
  await page.context().close();
  await open();
  await page.goto(url);
  const verify = button('이메일 인증하기');
  await verify.waitFor();
  check(page.url() === `${site}/verify`, 'the token stays in the address');
  await verify.click();
  await heading('이메일을 인증했습니다').waitFor();
  console.log('verified');

  await page.getByRole('main').getByRole('link', { name: '로그인', exact: true }).click();
  await page.waitForURL('https://auth.ggyaal.com/login');
  await page.locator('input[name=username]').fill(ACCOUNT_EMAIL);
  await page.locator('input[name=password]').fill(password);
  await page.locator('button[type=submit]').click();
  await page.waitForURL(`${site}/`);
  await button('계정 메뉴').waitFor();
  console.log('logged in');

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

  await button('계정 메뉴').click();
  await button('로그아웃').click();
  await page.getByText('로그아웃했습니다.').waitFor();
  const session = await page.evaluate(async () => (await fetch('/api/v1/session')).json());
  check(session.authenticated === false, 'the session is still authenticated');
  // The login at Auth has ended too: it asks for the password again.
  await page.goto(`${site}/api/v1/auth/login?returnTo=%2F`);
  await page.waitForURL('https://auth.ggyaal.com/login');
  await page.locator('input[name=password]').waitFor();
  console.log('logged out');
} catch (error) {
  // Neither the query nor the token belongs in the output of a public run.
  const text = await page?.locator('body').innerText().catch(() => '');
  console.error(`At ${page?.url().split('?')[0]}: ${String(text).slice(0, 400)}`);
  console.error(String(error?.message ?? error).split('\n')[0].replace(/token=[^&\s"]+/g, 'token=…'));
  process.exitCode = 1;
} finally {
  await browser.close();
}
