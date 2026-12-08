import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { createNativeHandlers } from "../src/lib/native-auth/handlers";
import { NativeAuthStore } from "../src/lib/native-auth/store";
import { challengeFor } from "../src/lib/native-auth/crypto";
import { nativeConfiguration } from "../src/lib/native-auth/config";
import { createBrowserIdentity, validateNativeIdentity, type NativeAuthorityDependencies } from "../src/lib/native-auth/upstream";
import { NativeAuthError, nativeBrowserErrorResponse } from "../src/lib/native-auth/errors";
import { createNativeWorkosFetch } from "../src/lib/native-auth/workos-fetch";

process.env.FUSION_CONNECTION_SECRET = "native-endpoint-test-only-secret-at-least-32-characters";
process.env.FUSION_RELEASE_VERSION = "0.19.10";
const issuer = "https://fusion.example.test";
const hostedPaths = ["/api/native/v1/handshake", "/api/native/v1/events"] as const;
const opaque = () => randomBytes(32).toString("base64url");
const root = await mkdtemp(path.join(process.env.FUSION_NATIVE_AUTH_TEST_ROOT ?? tmpdir(), "fusion-native-endpoint-test-"));
let clock = Date.now();
const store = await NativeAuthStore.open({ issuer, url: pathToFileURL(path.join(root, "session.db")).href, now: () => clock });
const user = { id: "user-a", email: "a@example.test", emailVerified: true, firstName: "A", lastName: null };
const session = { id: "sid-a", userId: user.id, status: "active", expiresAt: new Date(clock + 3600_000).toISOString() };
const allowlist = { userIds: new Set([user.id]), emails: new Set<string>(), configured: true };
const upstream: NativeAuthorityDependencies = {
  workos: { getUser: async () => user, listSessions: async () => ({ data: [session], listMetadata: { after: null } }) },
  memberships: async () => [], allowlist: () => allowlist, now: () => clock,
};
const browserIdentity = () => createBrowserIdentity({ userId: user.id, sessionId: session.id, organizationId: null }, upstream);
const handlers = createNativeHandlers({ issuer, store, browserIdentity, validateIdentity: (identity) => validateNativeIdentity(identity, upstream) });
const api = (route: string, value?: unknown, headers: Record<string, string> = {}, method = value === undefined ? "GET" : "POST") => handlers.api(new Request(issuer + route, { method, headers: { ...(value === undefined ? {} : { "content-type": "application/json" }), ...headers }, ...(value === undefined ? {} : { body: JSON.stringify(value) }) }));
const config = { FUSION_PUBLIC_URL: issuer, WORKOS_CLIENT_ID: "test", WORKOS_API_KEY: "test", WORKOS_COOKIE_PASSWORD: "test-cookie-password-at-least-32-characters", NEXT_PUBLIC_WORKOS_REDIRECT_URI: `${issuer}/callback` };
async function signIn() {
  const verifier = opaque();
  const startedResponse = await api("/api/native/v1/auth/start", { protocolVersion: 1, state: opaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256" });
  assert.equal(startedResponse.status, 200, "matches Swift v1 HTTP client's exact success status");
  const started = await startedResponse.json();
  const page = await handlers.browser(new Request(started.authorizationUrl));
  const html = await page.text();
  assert.equal(page.status, 200); assert.match(html, /Connect Fusion Mac\?/); assert.match(html, /a@example.test/); assert.equal(html.includes("fna1_"), false);
  assert.equal(page.headers.get("cache-control"), "no-store");
  assert.match(page.headers.get("content-security-policy")!, /form-action 'self' com\.obsidian-raven\.fusion\.mac\.dev:/);
  const nonce = /name="nonce" value="([^"]+)"/.exec(html)![1];
  const form = new URLSearchParams({ transactionId: started.transactionId, nonce, decision: "allow" });
  const consent = await handlers.browser(new Request(`${issuer}/native/auth/authorize`, { method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" }, body: form }));
  assert.equal(consent.status, 303);
  assert.equal(consent.headers.get("content-security-policy"), page.headers.get("content-security-policy"));
  const repeated = await handlers.browser(new Request(`${issuer}/native/auth/authorize`, { method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" }, body: form }));
  assert.equal(repeated.status, 400);
  assert.match(await repeated.text(), /This sign-in already finished or was cancelled. Return to Fusion and start again./);
  const callback = new URL(consent.headers.get("location")!);
  assert.equal(callback.searchParams.get("issuer"), issuer);
  const exchange = await api("/api/native/v1/auth/exchange", { protocolVersion: 1, transactionId: started.transactionId, code: callback.searchParams.get("code"), codeVerifier: verifier });
  assert.equal(exchange.status, 200);
  return { credential: await exchange.json(), transactionId: started.transactionId, verifier };
}
try {
  assert.equal(nativeConfiguration(config).issuer, issuer);
  for (const field of Object.keys(config)) assert.throws(() => nativeConfiguration({ ...config, [field]: undefined }), (error) => error instanceof NativeAuthError);
  assert.throws(() => nativeConfiguration({ ...config, NEXT_PUBLIC_WORKOS_REDIRECT_URI: "other:/callback" }), (error) => error instanceof NativeAuthError);
  const capabilities = await api("/api/native/v1/capabilities");
  assert.deepEqual((await capabilities.json()).capabilities, ["identity.read", "capabilities.read", "session.revoke"]);
  const macCapabilities = await api("/api/native/v1/capabilities", undefined, {
    "x-fusion-native-protocol": "1", "x-fusion-native-refresh": "1", "x-fusion-native-refresh-window": "workos",
  });
  assert.equal(macCapabilities.status, 200);
  assert.match(macCapabilities.headers.get("content-type")!, /^application\/json/);
  assert.deepEqual(await macCapabilities.json(), {
    protocolVersion: 1,
    issuer,
    supportedProtocolVersions: [1],
    authentication: { method: "browser-pkce-broker", refreshSupported: true },
    capabilities: ["identity.read", "capabilities.read", "session.revoke"],
  }, "the current Swift decoder rejects any extra or missing keys and capability names");
  const unauthenticatedHeaders: Record<string, string>[] = [{}, { cookie: "wos-session=pretend" }, { "x-fusion-hosted-protocol": "2" }];
  for (const route of hostedPaths) {
    for (const unauthenticated of unauthenticatedHeaders) {
      const denied = await api(route, undefined, unauthenticated);
      assert.equal(denied.status, 401);
      assert.equal(denied.headers.get("cache-control"), "no-store");
      assert.equal((await denied.json()).error.code, "session_revoked");
    }
  }
  assert.equal((await api("/api/native/v1/capabilities", undefined, { "x-fusion-native-protocol": "2" })).status, 426);
  assert.equal((await api("/api/native/v1/session")).status, 401, "browser cookie is not native bearer authentication");
  assert.equal((await api("/api/native/v1/session", undefined, { cookie: "wos-session=pretend", "x-workos-session": "pretend" })).status, 401);
  assert.equal((await api("/api/native/v1/auth/start", { protocolVersion: 0 })).status, 426);
  assert.equal((await api("/api/native/v1/auth/start", {}, { origin: "https://foreign.test" })).status, 403);
  const duplicate = await handlers.browser(new Request(`${issuer}/native/auth/authorize?transactionId=${randomUUID()}&transactionId=${randomUUID()}`));
  assert.equal(duplicate.status, 400);
  const maliciousForm = new URLSearchParams({ transactionId: randomUUID(), nonce: opaque(), decision: "allow" });
  assert.equal((await handlers.browser(new Request(`${issuer}/native/auth/authorize`, { method: "POST", headers: { origin: "https://foreign.test", "content-type": "application/x-www-form-urlencoded" }, body: maliciousForm }))).status, 403);
  const deniedHtml = await nativeBrowserErrorResponse(new NativeAuthError("access_denied"), "a<script>@example.test").text();
  assert.match(deniedHtml, /not on this server's access list/);
  assert.match(deniedHtml, /a&lt;script&gt;@example\.test/);
  assert.equal(deniedHtml.includes("a<script>"), false);
  assert.match(await nativeBrowserErrorResponse(new NativeAuthError("access_denied"), user.email, true).text(), /the request didn't come from this site/);
  assert.match(await nativeBrowserErrorResponse(new NativeAuthError("session_expired"), user.email).text(), /session expired/);
  assert.doesNotMatch(await nativeBrowserErrorResponse(new NativeAuthError("invalid_grant"), user.email).text(), /session expired/);
  const duplicateForm = maliciousForm.toString() + "&decision=deny";
  assert.equal((await handlers.browser(new Request(`${issuer}/native/auth/authorize`, { method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" }, body: duplicateForm }))).status, 400);

  const connected = await signIn();
  const headers = { authorization: `Bearer ${connected.credential.accessToken}` };
  assert.equal((await api("/api/native/v1/session", undefined, headers)).status, 200);
  for (const route of hostedPaths) {
    assert.equal((await api(route, undefined, { ...headers, origin: "https://foreign.test" })).status, 403);
    for (const version of ["0", "2"]) {
      const refused = await api(route, undefined, { ...headers, "x-fusion-hosted-protocol": version });
      assert.equal(refused.status, 426, "unsupported versions are refused before emitting any event");
      assert.match(refused.headers.get("content-type")!, /^application\/json/);
      assert.equal(refused.headers.get("cache-control"), "no-store");
      assert.deepEqual(await refused.json(), {
        protocolVersion: 1,
        error: { code: "unsupported_protocol", message: "This native protocol version is not supported.", retryable: false },
      });
    }
  }
  const handshake = await api(hostedPaths[0], undefined, headers);
  assert.equal(handshake.status, 200);
  assert.equal(handshake.headers.get("cache-control"), "no-store");
  const metadata = await handshake.json();
  assert.deepEqual(Object.keys(metadata).sort(), ["capabilities", "maxClientProtocol", "minClientProtocol", "protocolVersion", "serverVersion"]);
  assert.equal(metadata.serverVersion, "0.19.10");
  assert.equal(metadata.protocolVersion, 1);
  assert.equal(metadata.minClientProtocol, 1);
  assert.equal(metadata.maxClientProtocol, 1);
  assert(Array.isArray(metadata.capabilities) && metadata.capabilities.length > 0);
  assert(metadata.capabilities.every((name: unknown) => typeof name === "string" && /^[a-z][a-z-]+$/.test(name)));

  const events = await api(hostedPaths[1], undefined, { ...headers, "x-fusion-hosted-protocol": "1" });
  assert.equal(events.status, 200);
  assert.match(events.headers.get("content-type")!, /^text\/event-stream/);
  assert.match(events.headers.get("cache-control")!, /no-store/);
  const wire = await events.text();
  const frames = wire.split("\n\n");
  assert.deepEqual(frames.slice(-1), [""]);
  const envelopes = frames.slice(0, -1).map((frame) => {
    assert.match(frame, /^data: /);
    return JSON.parse(frame.slice(6));
  });
  assert.deepEqual(envelopes.map(({ protocol, type, seq }) => [protocol, type, seq]), [[1, "ready", 1], [1, "finish", 2]]);
  assert.deepEqual(envelopes.map(({ payload }) => payload), [{}, {}], "metadata events do not carry session or chat data");
  assert.match(envelopes[0].id, /^[a-f0-9-]{36}:1$/);
  assert.equal(envelopes[1].id, envelopes[0].id.replace(/:1$/, ":2"));
  assert.equal(wire.includes(issuer) || wire.includes(user.email) || wire.includes("fna1_"), false);
  user.firstName = "😀".repeat(99) + "\u200e\n";
  const unicodeSession = await (await api("/api/native/v1/session", undefined, headers)).json();
  assert.equal(unicodeSession.account.displayName, "😀".repeat(64), "wire label matches Swift 256-byte/no-controls contract");
  user.firstName = "A";
  const timeoutHandlers = createNativeHandlers({ issuer, store, browserIdentity, validateIdentity: async () => { throw new Error("SECRET upstream timeout token=not-for-output"); } });
  const failure = await timeoutHandlers.api(new Request(`${issuer}/api/native/v1/session`, { headers }));
  assert.equal(failure.status, 503); assert.equal((await failure.text()).includes("SECRET"), false);
  session.status = "revoked";
  assert.equal((await api("/api/native/v1/session", undefined, headers)).status, 401);
  session.status = "active";
  assert.equal((await api("/api/native/v1/session", undefined, headers, "DELETE")).status, 204);
  assert.equal((await api("/api/native/v1/session", undefined, headers, "DELETE")).status, 204);
  assert.equal((await api("/api/native/v1/session", undefined, headers)).status, 401);
  for (const route of hostedPaths) {
    const denied = await api(route, undefined, headers);
    assert.equal(denied.status, 401);
    assert.equal((await denied.json()).error.code, "session_revoked");
  }
  assert.equal((await api("/api/native/v1/auth/cancel", { protocolVersion: 1, transactionId: connected.transactionId, codeVerifier: connected.verifier })).status, 204);

  // The initial token read is valid. While upstream validation is paused,
  // revoke through another store connection and require the final read to win.
  const competingStore = await NativeAuthStore.open({ issuer, url: pathToFileURL(path.join(root, "session.db")).href, now: () => clock });
  try {
    for (const action of ["logout", "cancel"] as const) {
      const raced = await signIn();
      let signalValidationStarted!: () => void;
      let releaseValidation!: () => void;
      const validationStarted = new Promise<void>((resolve) => { signalValidationStarted = resolve; });
      const validationReleased = new Promise<void>((resolve) => { releaseValidation = resolve; });
      const pausedHandlers = createNativeHandlers({ issuer, store, browserIdentity, validateIdentity: async (original) => {
        const validated = await validateNativeIdentity(original, upstream);
        signalValidationStarted();
        await validationReleased;
        return validated;
      } });
      const pendingResponse = pausedHandlers.api(new Request(`${issuer}/api/native/v1/session`, { headers: { authorization: `Bearer ${raced.credential.accessToken}` } }));
      await validationStarted;
      try {
        if (action === "logout") await competingStore.revoke(raced.credential.accessToken);
        else await competingStore.cancel({ protocolVersion: 1, transactionId: raced.transactionId, codeVerifier: raced.verifier });
      } finally { releaseValidation(); }
      const deniedResponse = await pendingResponse;
      assert.equal(deniedResponse.status, 401, `${action} during upstream validation must defeat a previously valid session read`);
      const deniedBody = await deniedResponse.json();
      assert.equal(deniedBody.error.code, "session_revoked");
      assert.equal(Object.hasOwn(deniedBody, "account"), false);
      assert.equal(deniedResponse.headers.get("cache-control"), "no-store");
    }
  } finally { await competingStore.close(); }

  const identity = await browserIdentity();
  // AuthKit chooses the organization; the broker must retain that exact choice.
  const organizationSession = { ...session, organizationId: "org-selected-b" };
  const organizationAuthority = { ...upstream, workos: { ...upstream.workos, listSessions: async () => ({ data: [organizationSession], listMetadata: { after: null } }) } };
  const selectedOrganization = await createBrowserIdentity({ userId: user.id, sessionId: session.id, organizationId: "org-selected-b" }, organizationAuthority);
  assert.equal(selectedOrganization.organizationId, "org-selected-b");
  assert.equal((await validateNativeIdentity(selectedOrganization, organizationAuthority)).organizationId, "org-selected-b");
  for (const organizationId of ["org-unselected-a", null]) {
    await assert.rejects(() => createBrowserIdentity({ userId: user.id, sessionId: session.id, organizationId }, organizationAuthority), (error) => error instanceof NativeAuthError && error.code === "session_revoked");
  }
  await assert.rejects(() => validateNativeIdentity(selectedOrganization, upstream), (error) => error instanceof NativeAuthError && error.code === "session_revoked", "changing the browser session organization cannot silently retarget a native credential");
  let pageCalls = 0;
  await assert.rejects(() => validateNativeIdentity(identity, { ...upstream, workos: { ...upstream.workos, listSessions: async () => { pageCalls++; return { data: [], listMetadata: { after: `cursor-${pageCalls}` } }; } } }), (error) => error instanceof NativeAuthError && error.code === "backend_unavailable");
  assert.equal(pageCalls, 2, "upstream pagination is bounded");
  const unavailable = (error: unknown) => error instanceof NativeAuthError && error.code === "backend_unavailable";
  let redirectPolicy: RequestRedirect | undefined;
  const fetched = await createNativeWorkosFetch({ fetchFn: async (_input, init) => { redirectPolicy = init?.redirect; return Response.json({ ok: true }); } })("https://identity.example.test");
  assert.equal(redirectPolicy, "error"); assert.deepEqual(await fetched.json(), { ok: true });
  let stalledCancelled = false;
  const stalledFetch = createNativeWorkosFetch({ timeoutMs: 20, fetchFn: async () => new Response(new ReadableStream({ cancel() { stalledCancelled = true; } })) });
  await assert.rejects(() => stalledFetch("https://identity.example.test"), unavailable);
  assert.equal(stalledCancelled, true, "complete-body timeout cancels a stalled stream");
  let oversizedCancelled = false;
  const oversizeFetch = createNativeWorkosFetch({ maxBytes: 16, fetchFn: async () => new Response(new ReadableStream({ start(controller) { controller.enqueue(new Uint8Array(17)); }, cancel() { oversizedCancelled = true; } })) });
  await assert.rejects(() => oversizeFetch("https://identity.example.test"), unavailable);
  assert.equal(oversizedCancelled, true, "streamed oversize body is cancelled without draining it");
  const upstreamAbort = new AbortController();
  const abortFetch = createNativeWorkosFetch({ fetchFn: async () => new Response(new ReadableStream()) });
  const abortRequest = abortFetch("https://identity.example.test", { signal: upstreamAbort.signal });
  upstreamAbort.abort();
  await assert.rejects(() => abortRequest, unavailable);
  const emailIdentity = await createBrowserIdentity({ userId: user.id, sessionId: session.id, organizationId: null }, { ...upstream, allowlist: () => ({ ...allowlist, userIds: new Set(), emails: new Set([user.email]) }) });
  await assert.rejects(() => validateNativeIdentity(emailIdentity, { ...upstream, workos: { ...upstream.workos, getUser: async () => ({ ...user, emailVerified: false }) }, allowlist: () => ({ ...allowlist, userIds: new Set(), emails: new Set([user.email]) }) }), (error) => error instanceof NativeAuthError && error.code === "access_denied");

  clock += 60_001;
  const rateInput = { protocolVersion: 1, state: opaque(), codeChallenge: challengeFor(opaque()), codeChallengeMethod: "S256" };
  for (let index = 0; index < 3; index++) assert.equal((await api("/api/native/v1/auth/start", { ...rateInput, state: opaque() })).status, 200);
  assert.equal((await api("/api/native/v1/auth/start", rateInput)).status, 429);
  for (let index = 0; index < 27; index++) assert.equal((await api("/api/native/v1/auth/start", { ...rateInput, codeChallenge: challengeFor(opaque()) })).status, 200);
  assert.equal((await api("/api/native/v1/auth/start", { ...rateInput, codeChallenge: challengeFor(opaque()) })).status, 429);

  const foreignUrl = pathToFileURL(path.join(root, "future.db")).href;
  const future = createClient({ url: foreignUrl }); await future.execute("PRAGMA user_version = 99"); future.close();
  await assert.rejects(() => NativeAuthStore.open({ issuer, url: foreignUrl }), (error) => error instanceof NativeAuthError && error.code === "backend_unavailable");
  console.log("Native authentication endpoint tests passed: exact legacy v1 contract, authenticated hosted handshake and typed events, refusal and revocation, explicit consent, CSRF, no-cookie authority, upstream identity and race checks, bounded admission, and safe errors.");
} finally {
  await store.close();
  if (!process.env.FUSION_NATIVE_AUTH_TEST_ROOT) await rm(root, { recursive: true, force: true });
}
