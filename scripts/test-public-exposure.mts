import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { assertPublicRequest, publicExposureStatus } from "../src/lib/public-exposure.ts";

const original = { ...process.env };

function configure(overrides: Record<string, string | undefined>) {
  for (const key of [
    "FUSION_PUBLIC_MODE",
    "FUSION_PUBLIC_URL",
    "NEXT_PUBLIC_WORKOS_REDIRECT_URI",
    "WORKOS_CLIENT_ID",
    "WORKOS_API_KEY",
    "WORKOS_COOKIE_PASSWORD",
    "FUSION_ALLOW_LOCAL_OWNER_MUTATIONS",
    "FUSION_SUBSCRIPTION_ALLOW_LOCAL_OWNER",
    "FUSION_ACCESS_ALLOWED_EMAILS",
    "FUSION_ACCESS_ALLOWED_USER_IDS",
  ]) delete process.env[key];
  Object.assign(process.env, overrides);
}

configure({ FUSION_PUBLIC_MODE: "staged" });
assert.equal(publicExposureStatus().ready, false);

configure({
  FUSION_PUBLIC_MODE: "enabled",
  FUSION_PUBLIC_URL: "https://fusion.example.com",
  NEXT_PUBLIC_WORKOS_REDIRECT_URI: "https://fusion.example.com/callback",
  WORKOS_CLIENT_ID: "client_test",
  WORKOS_API_KEY: "sk_test",
  WORKOS_COOKIE_PASSWORD: "a-secure-cookie-password-longer-than-32-chars",
});
assert.equal(publicExposureStatus().ready, false);
assert.match(publicExposureStatus().blockers.join(" "), /allowlist identity/);

configure({
  FUSION_PUBLIC_MODE: "enabled",
  FUSION_PUBLIC_URL: "https://fusion.example.com",
  NEXT_PUBLIC_WORKOS_REDIRECT_URI: "https://fusion.example.com/callback",
  WORKOS_CLIENT_ID: "client_test",
  WORKOS_API_KEY: "sk_test",
  WORKOS_COOKIE_PASSWORD: "a-secure-cookie-password-longer-than-32-chars",
  FUSION_ACCESS_ALLOWED_EMAILS: "operator@example.com",
});
assert.equal(publicExposureStatus().ready, true);
assert.doesNotThrow(() => assertPublicRequest(new Request("http://fusion:3000/api/chat", {
  headers: { host: "fusion:3000", "x-forwarded-host": "fusion.example.com", "x-forwarded-proto": "https" },
})));
assert.doesNotThrow(() => assertPublicRequest(new Request("http://fusion:3000/api/chat", {
  headers: {
    host: "fusion.example.com",
    "cf-ray": "test-PHX",
    "cf-visitor": JSON.stringify({ scheme: "https" }),
  },
})));
assert.throws(() => assertPublicRequest(new Request("http://fusion:3000/api/chat", {
  headers: { host: "fusion:3000", "x-forwarded-host": "evil.example.com", "x-forwarded-proto": "https" },
})));
assert.throws(() => assertPublicRequest(new Request("http://fusion:3000/api/chat", {
  headers: { host: "fusion.example.com", "cf-visitor": JSON.stringify({ scheme: "https" }) },
})));
assert.throws(() => assertPublicRequest(new Request("http://fusion:3000/api/chat", {
  headers: { host: "fusion.example.com", "cf-ray": "test-PHX", "cf-visitor": "not-json" },
})));

configure({
  FUSION_PUBLIC_MODE: "enabled",
  FUSION_PUBLIC_URL: "http://fusion.example.com",
  NEXT_PUBLIC_WORKOS_REDIRECT_URI: "http://fusion.example.com/callback",
  WORKOS_CLIENT_ID: "client_test",
  WORKOS_API_KEY: "sk_test",
  WORKOS_COOKIE_PASSWORD: "a-secure-cookie-password-longer-than-32-chars",
  FUSION_ACCESS_ALLOWED_EMAILS: "operator@example.com",
});
assert.equal(publicExposureStatus().ready, false);
assert.throws(() => assertPublicRequest(new Request("http://fusion.example.com/")));

const dockerfile = readFileSync(new URL("../Dockerfile", import.meta.url), "utf8");
const healthcheck = dockerfile.match(/HEALTHCHECK[\s\S]*?\n\s*CMD ([^\n]+)/)?.[1] ?? "";
assert.match(healthcheck, /127\.0\.0\.1:3000\/icon\.svg/);
assert.match(healthcheck, /127\.0\.0\.1:3001\/healthz/);
assert.doesNotMatch(healthcheck, /\/api\/status/);
assert.match(dockerfile, /ENV FUSION_RELEASE_VERSION=\$\{VERSION\}/);
assert.match(dockerfile, /ENV FUSION_SOURCE_COMMIT=\$\{SOURCE_COMMIT\}/);

const deploymentRoute = readFileSync(new URL("../src/app/api/deployment/route.ts", import.meta.url), "utf8");
assert.match(deploymentRoute, /FUSION_RELEASE_VERSION \?\? "development"/);
assert.match(deploymentRoute, /FUSION_SOURCE_COMMIT \?\? "unknown"/);

process.env = original;
console.log("Public exposure regression passed: staged mode, fail-closed HTTPS/host validation, release provenance, and public-mode-safe container health checks");
