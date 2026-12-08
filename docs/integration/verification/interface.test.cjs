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

test("Bruno requests match documented paths, methods and user auth", () => {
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
      assert.match(content, /token: \{\{accessToken\}\}/, file);
    }
    const [, status] = content.match(/res.status: eq (\d+)/);
    assert.ok(operation.responses[status], file);
  }
});
