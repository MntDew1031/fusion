import assert from "node:assert/strict";
import module from "node:module";
import type { NextFetchEvent, NextRequest } from "next/server";
import { unstable_doesMiddlewareMatch } from "next/dist/experimental/testing/server/middleware-testing-utils.js";

const fixture = { signedIn: true, authCalls: 0, claimCalls: 0, ingressReady: true };
type ResolveResult = { url: string; shortCircuit?: boolean };
type NextResolve = (specifier: string, context: unknown) => ResolveResult;
// The repository uses Node's synchronous loader in its test entrypoint, while
// its application type baseline remains @types/node 20.
const { registerHooks } = module as typeof module & { registerHooks(hooks: { resolve(specifier: string, context: unknown, nextResolve: NextResolve): ResolveResult }): unknown };
(globalThis as typeof globalThis & { nativeProxyFixture: typeof fixture }).nativeProxyFixture = fixture;
const modules = new Map([
  ["@workos-inc/authkit-nextjs", `
    const fixture = globalThis.nativeProxyFixture;
    export async function authkit() { fixture.authCalls++; return { session: { user: fixture.signedIn ? { id: "fixture-user", email: "fixture@example.test" } : null }, headers: new Headers(), authorizationUrl: "https://identity.example.test/login" }; }
    export function handleAuthkitProxy(request, headers, options) { return options?.redirect ? new Response(null, { status: 307, headers: { location: options.redirect } }) : new Response(null); }
    export function partitionAuthkitHeaders() { return { responseHeaders: new Headers() }; }
    export function applyResponseHeaders(response) { return response; }
  `],
  ["@/lib/workos", `export function workosConfigured() { return true; }`],
  ["@/lib/membership-store", `export async function findMembership() { globalThis.nativeProxyFixture.claimCalls++; return { status: "active" }; }`],
  ["@/lib/access-allowlist", `export function isFusionIdentityAllowed() { return false; }`],
  ["@/lib/public-exposure", `export function publicExposureStatus() { return { mode: "enabled", ready: true }; } export function assertPublicRequest() { if (!globalThis.nativeProxyFixture.ingressReady) throw new Error("fixture ingress failure"); }`],
  ["@/lib/native-auth/runtime", `export async function handleNativeRequest(request) { return Response.json({ bytes: (await request.arrayBuffer()).byteLength }); }`],
  ["next/server", `export class NextResponse extends Response { static next() { return new Response(null); } }`],
]);
registerHooks({ resolve(specifier, context, nextResolve) {
  const source = modules.get(specifier);
  return source ? { url: "data:text/javascript," + encodeURIComponent(source), shortCircuit: true } : nextResolve(specifier, context);
} });
const { default: proxy, config } = await import("../src/proxy");
const { POST: vaultPost } = await import("../src/app/api/native/v1/vault-sync/route");
const event = {} as NextFetchEvent;
function request(path: string) { const request = new Request("https://fusion.example.test" + path); return Object.assign(request, { nextUrl: new URL(request.url) }) as NextRequest; }

assert.equal((await proxy(request("/native/auth/authorize"), event)).status, 200);
assert.equal(fixture.authCalls, 1, "native consent retains authenticated browser processing");
assert.equal(fixture.claimCalls, 0, "native consent cannot call the web invitation-claiming resolver");
await proxy(request("/native/auth/authorize/foreign"), event);
assert.equal(fixture.claimCalls, 1, "similar-prefix paths keep existing web policy");
await proxy(request("/native/auth/authorize-foreign"), event);
assert.equal(fixture.claimCalls, 2);
fixture.signedIn = false;
assert.equal((await proxy(request("/native/auth/authorize"), event)).status, 307, "unauthenticated browser consent still starts AuthKit sign-in");
const authBeforeApi = fixture.authCalls;
assert.equal((await proxy(request("/api/native/v1/session"), event)).status, 200);
for (const path of ["/api/native/v1/handshake", "/api/native/v1/events", "/api/native/v1/vault-sync", "/api/native/v1/chat-sync"]) {
  assert.equal((await proxy(request(path), event)).status, 200);
}
assert.equal(fixture.authCalls, authBeforeApi, "exact native JSON paths bypass only browser-cookie redirects");
for (const path of ["/api/native/v1/session", "/api/native/v1/handshake", "/api/native/v1/events", "/api/native/v1/vault-sync", "/api/native/v1/chat-sync"]) {
  assert.equal((await proxy(request(path + "/foreign"), event)).status, 307);
}

const priorCodeWorkspace = process.env.FUSION_WEB_CODE_WORKSPACE;
const codeWorkspacePaths = [
  "/terminal-socket",
  "/api/workspace", "/api/connections", "/api/terminal", "/api/terminal/session",
  "/api/git-remotes", "/api/source-control", "/api/source-control/push",
  "/api/code-apply-receipts", "/api/previews", "/api/previews/fixture/proxy/index.html",
  "/api/workflows/retry",
  "/api/subscriptions/chat", "/api/subscriptions/status", "/api/subscriptions/auth",
];
try {
  delete process.env.FUSION_WEB_CODE_WORKSPACE;
  for (const path of codeWorkspacePaths) {
    const blocked = await proxy(request(path), event);
    assert.equal(blocked.status, 404, `${path} is closed by default`);
    assert.equal((await blocked.json()).error, "Code, terminal and Git are in the Fusion Mac app.");
    assert.equal(blocked.headers.get("cache-control"), "no-store");
  }
  for (const path of ["/api/native/v1/capabilities", "/api/chat", "/api/browser", "/api/memory-vault", "/api/workflows/compile", "/api/workspace-other"]) {
    const response = await proxy(request(path), event);
    assert.notEqual(response.status, 404, `${path} retains its existing routing`);
  }
  process.env.FUSION_WEB_CODE_WORKSPACE = "true";
  for (const path of codeWorkspacePaths) {
    assert.equal((await proxy(request(path), event)).status, 307, `${path} retains normal auth when enabled`);
  }
} finally {
  if (priorCodeWorkspace === undefined) delete process.env.FUSION_WEB_CODE_WORKSPACE;
  else process.env.FUSION_WEB_CODE_WORKSPACE = priorCodeWorkspace;
}

fixture.ingressReady = false;
for (const path of ["/api/native/v1/session", "/api/native/v1/handshake", "/api/native/v1/events", "/api/native/v1/vault-sync", "/api/native/v1/chat-sync"]) {
  assert.equal((await proxy(request(path), event)).status, 503, "native routes cannot bypass existing ingress enforcement");
}
const vaultUrl = "https://fusion.example.test/api/native/v1/vault-sync";
assert.equal(unstable_doesMiddlewareMatch({ config, url: vaultUrl, nextConfig: {} }), false, "the vault route avoids the 6 MB proxy clone limit");
assert.equal(unstable_doesMiddlewareMatch({ config, url: vaultUrl + "/foreign", nextConfig: {} }), true);
assert.equal((await vaultPost(new Request(vaultUrl, { method: "POST" }))).status, 503);
fixture.ingressReady = true;
const largeArchive = new Uint8Array(7_000_000);
const direct = await vaultPost(new Request(vaultUrl, { method: "POST", body: largeArchive }));
assert.equal((await direct.json()).bytes, largeArchive.length);
assert.equal(direct.headers.get("Strict-Transport-Security"), "max-age=31536000; includeSubDomains");
console.log("Native proxy tests passed: exact JSON/browser routing, preserved AuthKit sign-in, no native invitation claiming and ingress enforcement.");
