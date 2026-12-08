import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { mkdtemp, readFile, rm, stat } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { createArtifactCitationEvidence } from "../src/lib/artifact-citations";
import { CONVERSATION_SHARE_LIMIT, createConversationShare, listConversationShares, readSharedConversation, refreshConversationShare } from "../src/lib/conversation-shares";
import { challengeFor, nativeOwnerId, randomOpaque } from "../src/lib/native-auth/crypto";
import type { NativeIdentity } from "../src/lib/native-auth/contracts";
import { NativeAuthError } from "../src/lib/native-auth/errors";
import { createNativeHandlers } from "../src/lib/native-auth/handlers";
import { classifyNativeApiPath } from "../src/lib/native-auth/http";
import { NativeAuthStore } from "../src/lib/native-auth/store";
import { SHARE_CAPABILITY } from "../src/lib/share-feature";
import { VAULT_SYNC_CAPABILITY } from "../src/lib/vault-sync-feature";

const require = createRequire(import.meta.url);
const sdkRequire = createRequire(require.resolve("@modelcontextprotocol/sdk/validation/ajv"));
const Ajv = sdkRequire("ajv/dist/2020");
const ajv = new Ajv({ strict: false });
sdkRequire("ajv-formats")(ajv);
const contract = JSON.parse(await readFile(new URL("../docs/share-v1.schema.json", import.meta.url), "utf8"));
const fixtures = JSON.parse(await readFile(new URL("../tests/fixtures/share-v1.json", import.meta.url), "utf8"));
const validateContract = ajv.compile(contract);
function assertContract(value: unknown) { assert.ok(validateContract(value), JSON.stringify(validateContract.errors)); }
for (const value of Object.values(fixtures)) if (typeof value === "object") assertContract(value);

const root = await mkdtemp(path.join(process.env.FUSION_NATIVE_AUTH_TEST_ROOT ?? tmpdir(), "fusion-native-share-"));
process.env.FUSION_CONNECTION_SECRET = "fixture-only-share-secret-32-characters";
process.env.FUSION_CHAT_SHARE_DATA_ROOT = path.join(root, "shares");
process.env.FUSION_CITATION_DATA_ROOT = path.join(root, "citations");
process.env.FUSION_VAULT_SYNC_ENABLED = "true";
delete process.env.FUSION_SHARE_ENABLED;
const issuer = "https://share-fixture.example.test";
const url = pathToFileURL(path.join(root, "sessions.db")).href;
const now = Date.now();
const day = 86_400_000;
const store = await NativeAuthStore.open({ issuer, url, now: () => now });
const shares = "/api/native/v1/shares";
const citation = "/api/native/v1/citations/storage";
const auth = "/api/native/v1/auth";
const session = "/api/native/v1/session";
const handshake = "/api/native/v1/handshake";
const who = (id: string): NativeIdentity => ({
  user: { id, email: `${id}@example.test`, emailVerified: true, firstName: null, lastName: null },
  workosSessionId: `fixture-session-${id}`, workosSessionExpiresAt: now + day,
  organizationId: null, grant: { kind: "allowlist-user", userId: id },
});
const alice = who("share-owner-a");
const bob = who("share-owner-b");
const owner = nativeOwnerId(alice.user.id);
let browser = alice;
let identityChecks = 0;
let roleChecks = 0;
let rolesAllowed = true;
let pauseRole: (() => Promise<void>) | undefined;
const handlers = createNativeHandlers({
  issuer, store,
  browserIdentity: async () => browser,
  validateIdentity: async (identity) => { identityChecks++; return identity; },
  authorizeScoped: async () => {
    roleChecks++;
    await pauseRole?.();
    if (!rolesAllowed) throw new NativeAuthError("access_denied");
  },
});

function api(route: string, method = "GET", token?: string, body?: object, headers: Record<string, string> = {}) {
  return handlers.api(new Request(issuer + route, {
    method,
    headers: { ...(token && { authorization: `Bearer ${token}` }), ...(body && { "content-type": "application/json" }), ...headers },
    ...(body && { body: JSON.stringify(body) }),
  }));
}

function startBody(verifier: string, scope?: string) {
  return { protocolVersion: 1, state: randomOpaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256", ...(scope && { scope }) };
}

async function startConsent(identity: NativeIdentity, scope?: string) {
  browser = identity;
  const verifier = randomOpaque();
  const response = await api(auth + "/start", "POST", undefined, startBody(verifier, scope));
  assert.equal(response.status, 200);
  const { transactionId, authorizationUrl } = await response.json();
  const page = await handlers.browser(new Request(authorizationUrl));
  assert.equal(page.status, 200);
  const text = await page.text();
  if (scope === SHARE_CAPABILITY) {
    assert.match(text, /publish selected messages as shared links/);
    assert.match(text, /delete your hosted citation evidence/);
    assert.doesNotMatch(text, /delete notes in your hosted Memory Vault/);
  } else {
    assert.doesNotMatch(text, /publish selected messages/);
  }
  const nonce = /name="nonce" value="([^"]+)"/.exec(text)?.[1];
  assert.ok(nonce);
  return { transactionId, verifier, nonce };
}

async function connect(identity: NativeIdentity, scope?: string) {
  const { transactionId, verifier, nonce } = await startConsent(identity, scope);
  const approved = await handlers.browser(new Request(issuer + "/native/auth/authorize", {
    method: "POST", headers: { origin: issuer }, body: new URLSearchParams({ transactionId, nonce, decision: "allow" }),
  }));
  assert.equal(approved.status, 303);
  const code = new URL(approved.headers.get("location")!).searchParams.get("code");
  const exchanged = await api(auth + "/exchange", "POST", undefined, { protocolVersion: 1, transactionId, code, codeVerifier: verifier }, { "x-fusion-native-refresh": "1" });
  assert.equal(exchanged.status, 200);
  return exchanged.json();
}

async function expectStatus(request: Promise<Response>, status: number, code?: string) {
  const response = await request;
  assert.equal(response.status, status);
  assert.equal(response.headers.get("cache-control"), "no-store");
  if (code) {
    const data = await response.json();
    assertContract(data);
    assert.equal(data.error.code, code);
  }
  return response;
}

const publicSuffix = (viewerPath: string) => viewerPath.split("/").at(-1)!;
const missingShare = { status: 404 };
const create = {
  confirmation: "CREATE SHARE LINK",
  threadId: randomUUID(),
  title: "Review for fixture-title@example.test",
  messages: [
    { role: "assistant", text: "Selected plain text. [File: cite_abcdefghijklmnop/file_abcdefgh|hidden target] cite_abcdefghijklmnop/file_abcdefgh" },
    { role: "user", text: "Bearer fixture-bearer-12345 password=fixture-password https://fixture:fixture-password@fixture.test sk-abcdefghijklmnopqrstu\n-----BEGIN PRIVATE KEY-----\nfixture-body\n-----END PRIVATE KEY-----\nAuthorization: Basic ZmljdHVyZS1vbmx5\nclient_secret='fixture with spaces'" },
  ],
};

try {
  for (const route of [shares, citation]) {
    assert.equal(classifyNativeApiPath(route), true);
    await expectStatus(api(route), 404, "share_disabled");
  }
  await expectStatus(api(auth + "/start", "POST", undefined, startBody(randomOpaque(), SHARE_CAPABILITY)), 403, "access_denied");
  const identityOnly = await connect(alice);
  const disabledHandshake = await (await expectStatus(api(handshake, "GET", identityOnly.accessToken), 200)).json();
  assert.ok(!disabledHandshake.capabilities.includes(SHARE_CAPABILITY));
  process.env.FUSION_SHARE_ENABLED = "true";
  const enabledHandshake = await (await expectStatus(api(handshake, "GET", identityOnly.accessToken), 200)).json();
  assert.ok(enabledHandshake.capabilities.includes(SHARE_CAPABILITY));
  const vaultSession = await connect(alice, VAULT_SYNC_CAPABILITY);
  for (const route of [shares, citation]) {
    await expectStatus(api(route, "GET", identityOnly.accessToken), 403, "access_denied");
    await expectStatus(api(route, "GET", vaultSession.accessToken), 403, "access_denied");
    await expectStatus(api(route, "GET", undefined, undefined, { cookie: "fixture=simulated" }), 401, "session_revoked");
  }
  for (const [token, status, code] of [
    [undefined, 401, "session_revoked"], [identityOnly.accessToken, 403, "access_denied"], [vaultSession.accessToken, 403, "access_denied"],
  ] as const) {
    let pulls = 0;
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulls += 1;
        controller.enqueue(new TextEncoder().encode("{invalid-json"));
        controller.close();
      },
    }, { highWaterMark: 0 });
    await expectStatus(handlers.api(new Request(issuer + shares, {
      method: "POST", duplex: "half", body,
      headers: { "content-type": "application/json", ...(token && { authorization: `Bearer ${token}` }) },
    } as RequestInit & { duplex: "half" })), status, code);
    assert.equal(pulls, 0, "Unauthorized share requests must not consume the body.");
  }

  const swapped = await startConsent(alice, SHARE_CAPABILITY);
  const database = createClient({ url });
  try {
    await database.execute({ sql: "UPDATE native_transactions SET scope = ? WHERE id = ?", args: [VAULT_SYNC_CAPABILITY, swapped.transactionId] });
  } finally { database.close(); }
  await assert.rejects(store.authorize(swapped.transactionId, swapped.nonce, alice, true), (error) => error instanceof NativeAuthError && error.code === "invalid_grant");

  const aliceSession = await connect(alice, SHARE_CAPABILITY);
  assert.ok(aliceSession.capabilities.includes(SHARE_CAPABILITY));
  const bobSession = await connect(bob, SHARE_CAPABILITY);
  const a = aliceSession.accessToken;
  const b = bobSession.accessToken;
  await expectStatus(api("/api/native/v1/vault-sync", "GET", a), 403, "access_denied");
  await expectStatus(api(shares, "GET", a, undefined, { origin: "https://foreign.example.test" }), 403, "access_denied");
  await expectStatus(api(shares, "GET", a, undefined, { "x-fusion-hosted-protocol": "2" }), 426, "unsupported_protocol");
  await expectStatus(api(shares + "?owner=foreign", "GET", a), 400, "invalid_request");
  await expectStatus(api(shares, "POST", a, { ...create, confirmation: false }), 400, "invalid_request");
  await expectStatus(api(shares, "POST", a, { ...create, messages: [{ role: "user", text: "only text", attachments: ["hidden"] }] }), 400, "invalid_request");
  await expectStatus(api(shares, "POST", a, { ...create, messages: [{ role: "system", text: "hidden instructions" }] }), 400, "invalid_request");
  await expectStatus(api(shares, "POST", a, { ...create, ownerId: "another-account" }), 400, "invalid_request");

  const pair = await Promise.all([api(shares, "POST", a, create), api(shares, "POST", a, create)]);
  assert.deepEqual(pair.map(({ status }) => status).sort(), [201, 409]);
  const { share } = await pair.find(({ status }) => status === 201)!.json();
  assertContract({ share });
  assert.match(share.viewerPath, /^\/share\/[A-Za-z0-9_-]{43}$/);
  assert.equal(share.threadId, create.threadId);
  assert.ok(Math.abs(Date.parse(share.expiresAt) - Date.parse(share.createdAt) - 7 * day) < 1_000);
  const record = await readSharedConversation(publicSuffix(share.viewerPath));
  assert.notEqual(record.conversation.threadId, create.threadId);
  assert.deepEqual(record.conversation.messages.map(({ role }) => role), ["assistant", "user"]);
  const snapshot = JSON.stringify(record.conversation);
  assert.match(snapshot, /Selected plain text/);
  for (const value of ["fixture-title@example.test", "hidden target", "cite_abcdefghijklmnop", "fixture-bearer-12345", "fixture-password", "sk-abcdefghijklmnopqrstu", "fixture-body", "ZmljdHVyZS1vbmx5", "fixture with spaces", "modelId", "providerKind"]) {
    assert.ok(!snapshot.includes(value), "Public content must exclude private data.");
  }
  assert.ok(record.conversation.messages.every((message) => message.attachments.length === 0 && !message.metadata));
  const hash = createHash("sha256").update(publicSuffix(share.viewerPath)).digest("hex");
  assert.equal((await stat(path.join(root, "shares", "native-tokens", hash + ".json"))).isFile(), true);
  await assert.rejects(stat(path.join(root, "shares", "tokens", hash + ".json")), { code: "ENOENT" });
  const equivalent = { ...record.conversation, threadId: create.threadId };
  const webShare = await createConversationShare(owner, equivalent, "week");
  assert.deepEqual(await listConversationShares(owner), [webShare]);
  await assert.rejects(refreshConversationShare(owner, share.id, equivalent, "month"), missingShare);
  await expectStatus(api(shares, "DELETE", a, { id: webShare.id }), 404, "share_not_found");
  assert.deepEqual((await (await expectStatus(api(shares, "GET", b), 200)).json()).shares, []);
  await expectStatus(api(shares, "DELETE", b, { id: share.id }), 404, "share_not_found");
  const listed = await (await expectStatus(api(shares, "GET", a), 200)).json();
  assertContract(listed);
  assert.deepEqual(listed.shares, [share]);
  const beforeDisable = [identityChecks, roleChecks];
  delete process.env.FUSION_SHARE_ENABLED;
  await expectStatus(api(shares, "GET", a), 404, "share_disabled");
  await assert.rejects(readSharedConversation(publicSuffix(share.viewerPath)), missingShare);
  assert.equal((await readSharedConversation(publicSuffix(webShare.viewerPath))).id, webShare.id);
  assert.deepEqual([identityChecks, roleChecks], beforeDisable);
  process.env.FUSION_SHARE_ENABLED = "true";
  await expectStatus(api(shares, "DELETE", a, { id: share.id }), 204);
  await assert.rejects(readSharedConversation(publicSuffix(share.viewerPath)), missingShare);

  const { share: expiring } = await (await expectStatus(api(shares, "POST", a, { ...create, expiration: "month" }), 201)).json();
  assert.ok(Math.abs(Date.parse(expiring.expiresAt) - Date.parse(expiring.createdAt) - 30 * day) < 1_000);
  const time = Date.now;
  try {
    Date.now = () => time() + 31 * day;
    await assert.rejects(readSharedConversation(publicSuffix(expiring.viewerPath)), missingShare);
    assert.deepEqual((await (await expectStatus(api(shares, "GET", a), 200)).json()).shares, []);
  } finally { Date.now = time; }

  async function seed(ownerId: string) {
    return createArtifactCitationEvidence({ ownerId, threadId: randomUUID(), workspaceKey: "browser-browser", attachments: [], urls: [] });
  }
  await seed(owner);
  await seed(nativeOwnerId(bob.user.id));
  const { storage } = await (await expectStatus(api(citation, "GET", a), 200)).json();
  assertContract({ storage });
  assert.equal(storage.recordCount, 1);
  assert.ok(storage.maxRecords > 0 && storage.maxBytes > 0);
  assert.deepEqual(storage.allowedRetentionDays, [7, 30, 90]);
  await expectStatus(api(citation, "PATCH", a, { retentionDays: 8 }), 400, "invalid_request");
  for (const retentionDays of [90, 30, 7]) {
    const result = await (await expectStatus(api(citation, "PATCH", a, { retentionDays }), 200)).json();
    assertContract(result);
    assert.equal(result.storage.retentionDays, retentionDays);
  }
  try {
    Date.now = () => time() + 8 * day;
    const result = await (await expectStatus(api(citation, "DELETE", a, { scope: "expired" }), 200)).json();
    assert.equal(result.removedRecords, 1);
  } finally { Date.now = time; }
  await seed(owner);
  await expectStatus(api(citation, "DELETE", a, { scope: "all" }), 400, "invalid_request");
  assert.equal((await (await expectStatus(api(citation, "GET", a), 200)).json()).storage.recordCount, 1);
  const cleared = await (await expectStatus(api(citation, "DELETE", a, { scope: "all", confirmation: "DELETE CITATION EVIDENCE" }), 200)).json();
  assert.equal(cleared.storage.recordCount, 0);
  assert.equal(cleared.storage.retentionDays, 7);
  assert.equal((await (await expectStatus(api(citation, "GET", b), 200)).json()).storage.recordCount, 1);

  const rotated = await (await expectStatus(api(auth + "/refresh", "POST", undefined, { protocolVersion: 1, sessionId: aliceSession.sessionId, refreshToken: aliceSession.refreshToken }), 200)).json();
  assert.ok(rotated.capabilities.includes(SHARE_CAPABILITY));
  await expectStatus(api(shares, "GET", a), 401, "session_revoked");
  rolesAllowed = false;
  await expectStatus(api(citation, "GET", rotated.accessToken), 403, "access_denied");
  rolesAllowed = true;
  const beforeRole = [identityChecks, roleChecks];
  await expectStatus(api(citation, "GET", rotated.accessToken), 200);
  assert.deepEqual([identityChecks, roleChecks], beforeRole.map((count) => count + 1));

  let entered!: () => void;
  let release!: () => void;
  const checking = new Promise<void>((resolve) => { entered = resolve; });
  const resume = new Promise<void>((resolve) => { release = resolve; });
  pauseRole = async () => { entered(); await resume; };
  const pending = api(shares, "POST", rotated.accessToken, create);
  try {
    await checking;
    await expectStatus(api(session, "DELETE", rotated.accessToken), 204);
  } finally { release(); pauseRole = undefined; }
  await expectStatus(pending, 401, "session_revoked");

  let body!: ReadableStreamDefaultController<Uint8Array>;
  const delayed = new ReadableStream<Uint8Array>({ start(controller) { body = controller; } });
  const receiving = handlers.api(new Request(issuer + shares, {
    method: "POST", duplex: "half", headers: { authorization: `Bearer ${b}`, "content-type": "application/json" }, body: delayed,
  } as RequestInit & { duplex: "half" }));
  await expectStatus(api(session, "DELETE", b), 204);
  body.enqueue(new TextEncoder().encode(JSON.stringify(create)));
  body.close();
  await expectStatus(receiving, 401, "session_revoked");
  const fresh = await connect(alice, SHARE_CAPABILITY);
  assert.deepEqual((await (await expectStatus(api(shares, "GET", fresh.accessToken), 200)).json()).shares, []);
  for (let index = 1; index < CONVERSATION_SHARE_LIMIT - 1; index++) {
    await createConversationShare(owner, { ...equivalent, threadId: randomUUID() }, "week");
  }
  const published = await (await expectStatus(api(shares, "POST", fresh.accessToken, fixtures.createShareRequest), fixtures.createShareStatus)).json();
  assertContract(published);
  assert.equal(published.share.title, fixtures.createShareRequest.title);
  await expectStatus(api(shares, "POST", fresh.accessToken, { ...create, threadId: randomUUID() }), fixtures.conflictStatus, "share_conflict");
  await expectStatus(api(shares, "DELETE", fresh.accessToken, { id: published.share.id }), fixtures.revokeShareStatus);
  console.log("Native share passed default-off gating, isolated consent, text redaction, owner scoping, expiry, retention and logout races.");
} finally {
  await store.close();
  if (!process.env.FUSION_NATIVE_AUTH_TEST_ROOT) await rm(root, { recursive: true, force: true, maxRetries: 3 });
}
