const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const integration = path.resolve(__dirname, "..");
const api = path.join(integration, "api");
const html = fs.readFileSync(path.join(api, "index.html"), "utf8");
const script = new vm.Script(fs.readFileSync(path.join(api, "page.js"), "utf8"));
const pageUrl = "https://internal.invalid/integration/api/";
const services = ["auth", "user", "challenge", "reward", "notification", "web-bff"];

test("each navigation link selects its local Swagger spec, with an allowlisted fallback", () => {
  const urls = Array.from(html.matchAll(/href="(\?service=[^"]+)"/g), ([, url]) => url);
  assert.deepEqual(urls, services.map((service) => `?service=${service}`));
  assert.match(html, /href="\.\.\/kafka-ui\/"/);
  for (const selection of [...services, "../invalid"]) {
    const links = urls.map((url) => ({
      href: new URL(url, pageUrl).href,
      setAttribute(name, value) {
        assert.equal(name, "aria-current");
        assert.equal(value, "page");
        this.current = true;
      },
    }));
    const spec = {};
    let config;
    script.runInNewContext({
      URL,
      URLSearchParams,
      location: { search: `?service=${selection}` },
      window: { SwaggerUIBundle(options) { config = options; } },
      document: {
        querySelectorAll: () => links,
        querySelector: () => spec,
      },
    });
    const service = services.includes(selection) ? selection : "auth";
    assert.equal(links.findIndex((link) => link.current), services.indexOf(service));
    assert.equal(config.url, `./openapi/${service}.json`);
    assert.equal(config.supportedSubmitMethods.length, 0);
    assert.equal(config.validatorUrl, null);
    assert.equal(config.persistAuthorization, false);
    const contract = JSON.parse(fs.readFileSync(path.join(api, config.url), "utf8"));
    assert.equal(contract.openapi, "3.1.0");
    assert.ok(Object.keys(contract.paths).length > 0);
  }
});

test("Bruno requests match documented paths, methods and auth", () => {
  const bruno = path.join(integration, "bruno");
  const specs = new Map(services.map((service) => [
    service === "web-bff" ? "bff" : service,
    JSON.parse(fs.readFileSync(path.join(api, "openapi", service + ".json"), "utf8")),
  ]));
  const files = fs.readdirSync(bruno, { recursive: true })
    .filter((file) => file.endsWith(".bru") && !file.startsWith("environments/"));
  assert.equal(files.length, 12);
  for (const file of files) {
    const content = fs.readFileSync(path.join(bruno, file), "utf8");
    const [, method, service, route] = content.match(/^(get|post) \{\n  url: \{\{(\w+)Url\}\}([^?\n]+)/m);
    const pathname = route.replace(/\{\{(\w+)\}\}/g, "{$1}");
    const operation = specs.get(service).paths[pathname]?.[method];
    assert.ok(operation, file);
    assert.equal(content.includes("  auth: bearer"), Boolean(operation.security), file);
    if (operation.security) {
      const token = operation.security.some((scheme) => Object.hasOwn(scheme, "serviceBearer"))
        ? "registrationAccessToken" : "accessToken";
      assert.ok(content.includes(`token: {{${token}}}`), file);
    }
    const statuses = [
      ...Array.from(content.matchAll(/res\.status: eq (\d{3})/g), ([, status]) => status),
      ...Array.from(content.matchAll(/res\.getStatus\(\)\)\.to\.equal\((\d{3})\)/g), ([, status]) => status),
    ];
    assert.ok(statuses.length > 0, file);
    for (const status of statuses) {
      assert.ok(operation.responses[status], `${file} ${status}`);
    }
  }
});

test("User profile contract matches pinned revision 280f4a49", () => {
  const user = JSON.parse(fs.readFileSync(path.join(api, "openapi", "user.json"), "utf8"));
  assert.equal(user.info["x-source-revision"], "280f4a49aa0c2dc2d24223e61e5ca2b814ea2317");
  const operation = user.paths["/api/v1/profiles/me"].get;
  assert.deepEqual(Object.keys(operation.responses), ["200", "401", "403", "404"]);
  const etag = new RegExp(operation.responses["200"].headers.ETag.schema.pattern);
  assert.ok(etag.test('"01900000-0000-7000-8000-000000000001-3"'));
  assert.ok(!etag.test('"1"'));
  const profile = user.components.schemas.Profile;
  assert.deepEqual(profile.required, [
    "userId", "nickname", "bio", "preferences", "growth", "createdAt", "updatedAt",
    "imageUrl", "representativeBadgeId", "badgeCount", "challengeCompletionCount",
  ]);
  for (const [status, code] of [["401", "AUTH_UNAUTHENTICATED"], ["403", "AUTH_INSUFFICIENT_SCOPE"],
    ["404", "USER_PROFILE_NOT_FOUND"]]) {
    const schema = operation.responses[status].content["application/problem+json"].schema;
    assert.equal(schema.allOf[0].$ref, "#/components/schemas/Problem");
    assert.equal(schema.allOf[1].properties.code.const, code);
    assert.equal(schema.allOf[1].properties.status.const, Number(status));
  }
  assert.match(operation.responses["403"].headers["WWW-Authenticate"].description, /user\.profile:read/);
});
