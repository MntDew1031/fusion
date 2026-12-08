import assert from "node:assert/strict";
import module from "node:module";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { challengeFor, nativeOwnerId, randomOpaque } from "../src/lib/native-auth/crypto";
import { startRequestSchema, type NativeIdentity } from "../src/lib/native-auth/contracts";
import { NativeAuthError } from "../src/lib/native-auth/errors";
import { NativeAuthStore } from "../src/lib/native-auth/store";
import { CHAT_SYNC_CAPABILITY } from "../src/lib/chat-sync-feature";
import { VAULT_SYNC_CAPABILITY } from "../src/lib/vault-sync-feature";
import { SHARE_CAPABILITY } from "../src/lib/share-feature";
import { classifyNativeApiPath } from "../src/lib/native-auth/http";

type ResolveResult = { url: string; shortCircuit?: boolean };
type NextResolve = (specifier: string, context: unknown) => ResolveResult;
const { registerHooks } = module as typeof module & { registerHooks(hooks: { resolve(specifier: string, context: unknown, nextResolve: NextResolve): ResolveResult }): unknown };
const modules = new Map([
  ["./chat-sync", `export async function handleChatSync(request, ownerId) { return Response.json({ ownerId }); }`],
  ["@workos-inc/authkit-nextjs", `export async function withAuth() { return { user: { id: "chat-auth-alice", email: "alice@example.test" } }; }`],
  ["@/lib/workos", `export function workosConfigured() { return true; }`],
  ["@/lib/membership-store", `export async function findMembership() { return { status: "active", role: "member" }; }`],
]);
registerHooks({ resolve(specifier, context, nextResolve) {
  const source = modules.get(specifier);
  return source ? { url: "data:text/javascript," + encodeURIComponent(source), shortCircuit: true } : nextResolve(specifier, context);
} });
const { createNativeHandlers } = await import("../src/lib/native-auth/handlers");
const { getServerResourceId } = await import("../src/lib/server-identity");

const root = await mkdtemp(path.join(process.env.FUSION_NATIVE_AUTH_TEST_ROOT ?? tmpdir(), "fusion-chat-auth-"));
process.env.FUSION_CONNECTION_SECRET = "fixture-only-chat-session-secret-32-characters";
process.env.FUSION_VAULT_SYNC_ENABLED = "true";
process.env.FUSION_SHARE_ENABLED = "true";
delete process.env.FUSION_CHAT_SYNC_ENABLED;
const issuer = "https://chat-auth.example.test";
const url = pathToFileURL(path.join(root, "sessions.db")).href;
const now = Date.now();
const identity: NativeIdentity = {
  user: { id: "chat-auth-alice", email: "alice@example.test", emailVerified: true, firstName: null, lastName: null },
  workosSessionId: "fixture-chat-session", workosSessionExpiresAt: now + 3_600_000,
  organizationId: null, grant: { kind: "allowlist-user", userId: "chat-auth-alice" },
};
const store = await NativeAuthStore.open({ issuer, url, now: () => now });
let eligible = true;
let roleChecks = 0;
let validationError: string | undefined;
let revokeDuringValidation: string | undefined;
const handlers = createNativeHandlers({
  issuer, store, browserIdentity: async () => identity,
  validateIdentity: async (value) => {
    if (revokeDuringValidation) await store.revoke(revokeDuringValidation);
    if (validationError) throw new NativeAuthError("session_revoked");
    return value;
  },
  authorizeScoped: async () => { roleChecks++; if (!eligible) throw new NativeAuthError("access_denied"); },
});
function api(route: string, token?: string, body?: object, headers?: Record<string, string>) {
  return handlers.api(new Request(issuer + route, {
    method: body ? "POST" : "GET", headers: {
      ...(token && { authorization: `Bearer ${token}` }), ...(body && { "content-type": "application/json" }), ...headers,
    }, ...(body && { body: JSON.stringify(body) }),
  }));
}
function startInput(permission: object = {}) {
  const verifier = randomOpaque();
  return { verifier, input: { protocolVersion: 1, state: randomOpaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256", ...permission } };
}
async function approved(permission: object = {}) {
  const { verifier, input } = startInput(permission);
  const started = await store.start(input);
  const page = await handlers.browser(new Request(started.authorizationUrl));
  assert.equal(page.status, 200);
  const html = await page.text();
  const nonce = /name="nonce" value="([^"]+)"/.exec(html)?.[1];
  assert.ok(nonce);
  const response = await handlers.browser(new Request(issuer + "/native/auth/authorize", {
    method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ transactionId: started.transactionId, nonce, decision: "allow" }),
  }));
  assert.equal(response.status, 303);
  return { html, exchange: { protocolVersion: 1, transactionId: started.transactionId, code: new URL(response.headers.get("location")!).searchParams.get("code"), codeVerifier: verifier } };
}
async function connect(permission: object = {}) {
  const approval = await approved(permission);
  return { html: approval.html, session: await store.exchange(approval.exchange, async (value) => value, true) };
}
const endpoint = "/api/native/v1/chat-sync";
try {
  assert.equal(await getServerResourceId(), nativeOwnerId(identity.user.id), "the real signed-in web resolver uses the same owner key");
  assert.equal(classifyNativeApiPath(endpoint), true);
  assert.equal(classifyNativeApiPath(endpoint + "/foreign"), false);
  assert.equal((await api(endpoint)).status, 404);
  assert.equal((await api("/api/native/v1/auth/start", undefined, startInput({ scope: CHAT_SYNC_CAPABILITY }).input)).status, 403);
  for (const permission of [
    { scope: CHAT_SYNC_CAPABILITY, scopes: [CHAT_SYNC_CAPABILITY] }, { scopes: [] },
    { scopes: [CHAT_SYNC_CAPABILITY, CHAT_SYNC_CAPABILITY] }, { scopes: ["unknown"] }, { scopes: CHAT_SYNC_CAPABILITY },
    { scopes: [SHARE_CAPABILITY, CHAT_SYNC_CAPABILITY] }, { scopes: [VAULT_SYNC_CAPABILITY, SHARE_CAPABILITY] },
    { scopes: [VAULT_SYNC_CAPABILITY, CHAT_SYNC_CAPABILITY, SHARE_CAPABILITY] },
  ]) assert.equal(startRequestSchema.safeParse(startInput(permission).input).success, false);
  const base = await connect();
  assert.ok(!(await (await api("/api/native/v1/handshake", base.session.accessToken)).json()).capabilities.includes(CHAT_SYNC_CAPABILITY));
  process.env.FUSION_CHAT_SYNC_ENABLED = "true";
  assert.ok((await (await api("/api/native/v1/handshake", base.session.accessToken)).json()).capabilities.includes(CHAT_SYNC_CAPABILITY));
  assert.equal((await api(endpoint)).status, 401);
  assert.equal((await api(endpoint, base.session.accessToken)).status, 403);
  assert.equal(roleChecks, 0, "identity-only sessions never reach scoped authorization");

  const vault = await connect({ scope: VAULT_SYNC_CAPABILITY });
  assert.match(vault.html, /It cannot access chats, workspace files, tools or provider credentials/);
  assert.equal((await api(endpoint, vault.session.accessToken)).status, 403);
  const chat = await connect({ scope: CHAT_SYNC_CAPABILITY });
  assert.match(chat.html, /read your hosted chat history and upload local chats/);
  assert.ok(!chat.session.capabilities.includes(VAULT_SYNC_CAPABILITY));
  await assert.rejects(() => store.scopedOwner(chat.session.accessToken, async (value) => value, VAULT_SYNC_CAPABILITY, async () => {}), (error) => error instanceof NativeAuthError && error.code === "access_denied");
  const combined = await connect({ scopes: [VAULT_SYNC_CAPABILITY, CHAT_SYNC_CAPABILITY] });
  assert.match(combined.html, /<ul><li>Chat sync:/);
  assert.match(combined.html, /<li>Memory Vault:/);
  assert.doesNotMatch(combined.html, /It cannot access chats/);
  assert.deepEqual(combined.session.capabilities.slice(3), [CHAT_SYNC_CAPABILITY, VAULT_SYNC_CAPABILITY]);
  assert.ok(!combined.session.capabilities.includes(SHARE_CAPABILITY));
  for (const capability of [CHAT_SYNC_CAPABILITY, VAULT_SYNC_CAPABILITY] as const) {
    assert.equal(await store.scopedOwner(combined.session.accessToken, async (value) => value, capability, async () => {}), nativeOwnerId(identity.user.id));
  }
  assert.equal((await (await api(endpoint, combined.session.accessToken)).json()).ownerId, await getServerResourceId());
  assert.equal((await api(endpoint, combined.session.accessToken, undefined, { origin: "https://wrong.example.test" })).status, 403);
  assert.equal((await api(endpoint, combined.session.accessToken, undefined, { "x-fusion-hosted-protocol": "2" })).status, 426);
  eligible = false;
  assert.equal((await api(endpoint, combined.session.accessToken)).status, 403);
  eligible = true;
  validationError = "revoked";
  assert.equal((await api(endpoint, combined.session.accessToken)).status, 401);
  validationError = undefined;

  const tampered = await approved({ scopes: [VAULT_SYNC_CAPABILITY, CHAT_SYNC_CAPABILITY] });
  const db = createClient({ url });
  try { await db.execute({ sql: "UPDATE native_transactions SET consented_scope = ? WHERE id = ?", args: [VAULT_SYNC_CAPABILITY, tampered.exchange.transactionId] }); }
  finally { db.close(); }
  await assert.rejects(() => store.exchange(tampered.exchange, async (value) => value), (error) => error instanceof NativeAuthError && error.code === "access_denied");

  const refreshed = await store.refresh({ protocolVersion: 1, sessionId: combined.session.sessionId, refreshToken: combined.session.refreshToken }, async (value) => value);
  assert.deepEqual(refreshed.capabilities, combined.session.capabilities);
  assert.equal((await api(endpoint, combined.session.accessToken)).status, 401);
  assert.equal((await api(endpoint, refreshed.accessToken)).status, 200);
  delete process.env.FUSION_CHAT_SYNC_ENABLED;
  assert.equal((await api(endpoint, refreshed.accessToken)).status, 404);
  assert.equal(await store.scopedOwner(refreshed.accessToken, async (value) => value, VAULT_SYNC_CAPABILITY, async () => {}), nativeOwnerId(identity.user.id), "disabling chat does not disable separately consented vault access");
  process.env.FUSION_CHAT_SYNC_ENABLED = "true";
  revokeDuringValidation = refreshed.accessToken;
  assert.equal((await api(endpoint, refreshed.accessToken)).status, 401, "revocation during authority validation wins");
  revokeDuringValidation = undefined;
  console.log("Chat sync auth passed: default-off discovery, explicit independent and combined consent, web owner parity, scope separation, current authority, refresh and revocation.");
} finally {
  await store.close();
  if (!process.env.FUSION_NATIVE_AUTH_TEST_ROOT) await rm(root, { recursive: true, force: true });
}
