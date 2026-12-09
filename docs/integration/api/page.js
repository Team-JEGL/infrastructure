"use strict";

const links = Array.from(document.querySelectorAll("nav a"));
const requestedService = new URLSearchParams(location.search).get("service");
const selectedLink = links.find((link) => new URL(link.href).searchParams.get("service") === requestedService)
  ?? links[0];
const service = new URL(selectedLink.href).searchParams.get("service");
const spec = document.querySelector("#spec");
spec.href = `./openapi/${service}.json`;
selectedLink.setAttribute("aria-current", "page");

if (typeof window.SwaggerUIBundle === "function") {
  window.SwaggerUIBundle({
    dom_id: "#swagger-ui",
    url: spec.href,
    validatorUrl: null,
    supportedSubmitMethods: [],
    persistAuthorization: false,
    deepLinking: true,
  });
} else {
  document.querySelector("#swagger-ui p").textContent =
    "Swagger UI 파일을 불러오지 못했습니다. OpenAPI JSON은 위 링크에서 열 수 있습니다.";
}
