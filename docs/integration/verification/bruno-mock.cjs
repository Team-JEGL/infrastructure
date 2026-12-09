const assert = require("node:assert/strict");
const { spawn } = require("node:child_process");
const { randomUUID } = require("node:crypto");
const fs = require("node:fs/promises");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");

const collection = path.resolve(__dirname, "../bruno");
const challengeId = "01900000-0000-7000-8000-000000000010";
const participationId = "01900000-0000-7000-8000-000000000011";
const completionId = "01900000-0000-7000-8000-000000000012";
const testEmail = "integration@example.invalid";
const testPassword = randomUUID();
const verificationToken = randomUUID();
const registrationAccessToken = randomUUID();
const userId = "01900000-0000-7000-8000-0000000000aa";
// Unsigned synthetic JWT: the collection only decodes the subject; the mock checks the bearer value.
const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
const accessToken = [encode({ alg: "none", typ: "JWT" }), encode({ sub: userId, aud: "user-service" }),
  encode(randomUUID())].join(".");
const pendingProfileReads = 1;
const joinKey = "01900000-0000-7000-8000-000000000013";
const completionKey = "01900000-0000-7000-8000-000000000014";
const visits = [];
let invalidRequest = false;

const routes = {
  "GET /.well-known/openid-configuration": [200, { issuer: "https://auth.invalid", jwks_uri: "https://auth.invalid/jwks" }],
  "GET /api/v1/challenges": [200, { items: [] }],
  "GET /api/v1/session": [200, { authenticated: false, csrfToken: randomUUID() }],
  "GET /api/v1/auth/login?returnTo=%2Fme": [302, null, {
    Location: "/authorize?code_challenge_method=S256&state=" + randomUUID(),
  }],
  "POST /api/v1/accounts": [202, { status: "VERIFICATION_PENDING" }],
  "POST /api/v1/email-verifications": [204],
  "GET /api/v1/profiles/me": [],
  [`POST /api/v1/challenges/${challengeId}/participations`]: [201, { participationId, status: "ACTIVE" }],
  [`POST /api/v1/participations/${participationId}/completions`]: [201, { completionId, completionSequence: 1 }],
  "GET /api/v1/rewards/me": [200, { totalExperience: 7 }],
  "GET /api/v1/notifications": [200, { items: [] }],
};

const server = http.createServer(async (req, res) => {
  try {
    const route = `${req.method} ${req.url}`;
    assert.ok(Object.hasOwn(routes, route));
    visits.push(route);
    if (route.includes("/accounts") || route.includes("/email-verifications")) {
      assert.ok(req.headers.authorization === `Bearer ${registrationAccessToken}`);
      let raw = "";
      for await (const chunk of req) raw += chunk;
      const body = JSON.parse(raw);
      if (route.endsWith("/accounts")) {
        assert.ok(body.email === testEmail && body.password === testPassword);
      } else {
        assert.ok(body.token === verificationToken);
      }
    }
    if (/profiles|participations|rewards|notifications/.test(route)) {
      assert.ok(req.headers.authorization === `Bearer ${accessToken}`);
    }
    if (route.includes("/participations")) {
      assert.ok(req.headers["idempotency-key"] === (route.endsWith("completions") ? completionKey : joinKey));
    }
    const [status, body, headers] = route === "GET /api/v1/profiles/me"
      ? profileResponse(visits.filter((visit) => visit === route).length)
      : routes[route];
    res.writeHead(status, { "Content-Type": "application/json", ...headers });
    res.end(body ? JSON.stringify(body) : undefined);
  } catch {
    invalidRequest = true;
    res.writeHead(400).end();
  }
});

function profileResponse(read) {
  if (read <= pendingProfileReads) {
    return [404, {
      type: "urn:team-jegl:problem:user-profile-not-found", title: "Not Found", status: 404,
      instance: "/api/v1/profiles/me", code: "USER_PROFILE_NOT_FOUND", traceId: "0".repeat(32),
    }, { "Content-Type": "application/problem+json" }];
  }
  return [200, { userId, nickname: "integration" }, { ETag: `"${userId}-0"` }];
}

async function main() {
  const executable = process.argv[2];
  assert.ok(executable && path.isAbsolute(executable), "Supply the absolute path to the Bruno CLI executable.");
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "mn56-bruno-"));
  try {
    await new Promise((resolve, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", resolve);
    });
    const origin = "http://127.0.0.1:" + server.address().port;
    const env = path.join(directory, "mock.bru");
    const vars = {
      authUrl: origin, challengeUrl: origin, bffUrl: origin, userUrl: origin,
      rewardUrl: origin, notificationUrl: origin, testEmail, testPassword,
      verificationToken, registrationAccessToken, accessToken, challengeId, joinKey, completionKey,
    };
    await fs.writeFile(env, "vars {\n" + Object.entries(vars).map(([key, value]) =>
      `  ${key}: ${value}`).join("\n") + "\n}\n", { mode: 0o600 });
    const args = ["run", "Connectivity", "Registration", "Challenge completion",
      "--env-file", env, "--disable-cookies", "--noproxy", "--bail"];
    const status = await new Promise((resolve, reject) => {
      const child = spawn(executable, args, { cwd: collection, stdio: process.env.MOCK_DEBUG ? "inherit" : "ignore", timeout: 30000 });
      child.once("error", reject);
      child.once("close", resolve);
    });
    assert.equal(status, 0, "Bruno failed against synthetic HTTP responses.");
    assert.equal(invalidRequest, false);
    assert.equal(visits.length, 12 + pendingProfileReads);
    assert.equal(visits.filter((route) => route.endsWith("/profiles/me")).length, 1 + pendingProfileReads);
    assert.equal(visits.filter((route) => route.endsWith("/completions")).length, 2);
    console.log("Bruno mock: 12 requests passed, including verification, profile 404 retry with JWT subject "
      + "and ETag checks, bearer auth and idempotent replay.");
  } finally {
    server.close();
    await fs.rm(directory, { recursive: true, force: true });
  }
}

main().catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
