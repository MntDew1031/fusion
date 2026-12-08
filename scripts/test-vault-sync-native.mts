import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { challengeFor, randomOpaque } from "../src/lib/native-auth/crypto";
import type { NativeIdentity } from "../src/lib/native-auth/contracts";
import { NativeAuthError } from "../src/lib/native-auth/errors";
import { createNativeHandlers } from "../src/lib/native-auth/handlers";
import { NativeAuthStore } from "../src/lib/native-auth/store";
import { VAULT_SYNC_CAPABILITY } from "../src/lib/vault-sync-feature";

const root = await mkdtemp(path.join(process.env.FUSION_NATIVE_AUTH_TEST_ROOT ?? tmpdir(), "fusion-vault-native-"));
process.env.FUSION_MEMORY_DATA_ROOT = path.join(root, "vault");
process.env.FUSION_CONNECTION_SECRET = "fixture-only-vault-session-secret-32-characters";
delete process.env.FUSION_VAULT_SYNC_ENABLED;

const issuer = "https://vault-fixture.example.test";
const url = pathToFileURL(path.join(root, "sessions.db")).href;
const clock = Date.now();
const store = await NativeAuthStore.open({ issuer, url, now: () => clock });
const vault = "/api/native/v1/vault-sync";
const handshake = "/api/native/v1/handshake";
const signIn = "/api/native/v1/auth/start";
const exchange = "/api/native/v1/auth/exchange";
const refresh = "/api/native/v1/auth/refresh";
const session = "/api/native/v1/session";
const who = (id: string): NativeIdentity => ({
  user: { id, email: `${id}@example.test`, emailVerified: true, firstName: null, lastName: null },
  workosSessionId: `fixture-session-${id}`, workosSessionExpiresAt: clock + 3_600_000,
  organizationId: null, grant: { kind: "allowlist-user", userId: id },
});
const alice = who("alice");
const bob = who("bob");
let browser = alice;
let roleChecks = 0;
const eligible = new Set([alice.user.id, bob.user.id]);
const handlers = createNativeHandlers({
  issuer, store, browserIdentity: async () => browser, validateIdentity: async (identity) => identity,
  authorizeScoped: async (identity) => {
    roleChecks++;
    if (!eligible.has(identity.user.id)) throw new NativeAuthError("access_denied");
  },
});

function native(route: string, { body, bearer, headers, method }: {
  body?: object; bearer?: string; headers?: Record<string, string>; method?: string;
} = {}) {
  return handlers.api(new Request(issuer + route, {
    method: method ?? (body ? "POST" : "GET"),
    headers: { ...(body && { "content-type": "application/json" }), ...(bearer && { authorization: `Bearer ${bearer}` }), ...headers },
    ...(body && { body: JSON.stringify(body) }),
  }));
}

function startBody(verifier: string, scoped = false) {
  return {
    protocolVersion: 1, state: randomOpaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256",
    ...(scoped && { scope: VAULT_SYNC_CAPABILITY }),
  };
}

async function approval(identity: NativeIdentity, scoped: boolean) {
  browser = identity;
  const verifier = randomOpaque();
  const requested = await native(signIn, { body: startBody(verifier, scoped) });
  assert.equal(requested.status, 200);
  const started = await requested.json();
  const page = await handlers.browser(new Request(started.authorizationUrl));
  assert.equal(page.status, 200);
  const text = await page.text();
  if (scoped) {
    assert.match(text, /read, create, change, rename and delete notes in your hosted Memory Vault/);
  } else {
    assert.match(text, /for identity and session information only/);
    assert.doesNotMatch(text, /read, create, change, rename and delete notes/);
  }
  const nonce = /name="nonce" value="([^"]+)"/.exec(text)?.[1];
  assert.ok(nonce);
  const form = new URLSearchParams({ transactionId: started.transactionId, nonce, decision: "allow" });
  const approved = await handlers.browser(new Request(`${issuer}/native/auth/authorize`, {
    method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" }, body: form,
  }));
  assert.equal(approved.status, 303);
  const callback = new URL(approved.headers.get("location")!);
  return { protocolVersion: 1, transactionId: started.transactionId, code: callback.searchParams.get("code"), codeVerifier: verifier };
}

async function connect(identity: NativeIdentity, scoped: boolean) {
  const response = await native(exchange, { body: await approval(identity, scoped), headers: { "x-fusion-native-refresh": "1" } });
  assert.equal(response.status, 200);
  return response.json();
}

function batch(changes: object[]) {
  return { action: "batch", changes };
}

try {
  const legacy = await connect(alice, false);
  const originalCapabilities = ["identity.read", "capabilities.read", "session.revoke"];
  assert.deepEqual(legacy.capabilities, originalCapabilities);
  assert.equal((await native(vault, { bearer: legacy.accessToken })).status, 404);
  assert.equal((await native(vault + "?snapshot=1", { bearer: legacy.accessToken })).status, 404);
  assert.equal((await native(vault + "?archive=1", { bearer: legacy.accessToken })).status, 404);
  assert.equal((await native(signIn, { body: startBody(randomOpaque(), true) })).status, 403);
  assert.ok(!(await (await native(handshake, { bearer: legacy.accessToken })).json()).capabilities.includes(VAULT_SYNC_CAPABILITY));
  process.env.FUSION_VAULT_SYNC_ENABLED = "true";
  assert.ok((await (await native(handshake, { bearer: legacy.accessToken })).json()).capabilities.includes(VAULT_SYNC_CAPABILITY));
  assert.equal((await native(vault)).status, 401);
  assert.equal((await native(vault, { bearer: legacy.accessToken })).status, 403);
  assert.equal((await native(vault + "?snapshot=1")).status, 401);
  assert.equal((await native(vault + "?snapshot=1", { bearer: legacy.accessToken })).status, 403);
  assert.equal((await native(vault + "?archive=1")).status, 401);
  assert.equal((await native(vault + "?archive=1", { bearer: legacy.accessToken })).status, 403);
  const receiptQuery = vault + "?operationId=" + encodeURIComponent(`${clock}:${randomUUID()}`);
  assert.equal((await native(receiptQuery, { bearer: legacy.accessToken })).status, 403);
  assert.equal(roleChecks, 0, "legacy grants never reach vault authorization");

  const rolledBack = await approval(alice, true);
  const db = createClient({ url });
  try {
    // A previous binary could approve identity-only consent but never sets this marker.
    await db.execute({ sql: "UPDATE native_transactions SET consented_scope = NULL WHERE id = ?", args: [rolledBack.transactionId] });
  } finally { db.close(); }
  assert.equal((await native(exchange, { body: rolledBack })).status, 403);

  const first = await connect(alice, true);
  const second = await connect(bob, true);
  assert.deepEqual(first.capabilities, [...originalCapabilities, VAULT_SYNC_CAPABILITY]);
  assert.deepEqual(second.capabilities, first.capabilities);
  assert.deepEqual((await (await native("/api/native/v1/capabilities")).json()).capabilities, originalCapabilities);
  const firstBearer = first.accessToken;
  const secondBearer = second.accessToken;
  assert.equal((await native(vault, { bearer: firstBearer, headers: { origin: "https://other.example.test" } })).status, 403);
  assert.equal((await native(vault, { bearer: firstBearer, headers: { "x-fusion-hosted-protocol": "2" } })).status, 426);
  for (const query of ["?limit=101", "?path=shared%2Fa.md&limit=1", "?limit=1&limit=2", "?path=shared%2F.%2Fa.md"]) {
    assert.equal((await native(vault + query, { bearer: firstBearer })).status, 400);
  }

  const notePath = "shared/note.md";
  const location = `${vault}?path=${encodeURIComponent(notePath)}`;
  const write = { kind: "write", path: notePath, expectedRevision: null, content: "Fixture owner A text." };
  const create = await native(vault, { bearer: firstBearer, body: batch([write]) });
  assert.equal(create.status, 200);
  assert.equal(create.headers.get("cache-control"), "no-store");
  const [created] = (await create.json()).results;
  assert.equal(created.status, "applied");
  assert.match(created.revision, /^[a-f0-9]{64}$/);
  const original = (await (await native(location, { bearer: firstBearer })).json()).note;
  assert.equal(original.revision, created.revision);
  assert.equal(original.content, write.content);
  const conflicted = await native(vault, { bearer: firstBearer, body: batch([write]) });
  assert.equal(conflicted.status, 409);
  assert.deepEqual((await conflicted.json()).results[0], {
    index: 0, status: "conflict",
    conflict: { code: "revision_conflict", path: notePath, expectedRevision: null, currentRevision: created.revision, currentContent: write.content },
  });
  const batchResult = await native(vault, { bearer: firstBearer, body: batch([
    write, { ...write, path: "workspaces/browser-browser/new.md" },
  ]) });
  assert.equal(batchResult.status, 200);
  assert.deepEqual((await batchResult.json()).results.map(({ status }: { status: string }) => status), ["conflict", "applied"]);
  assert.equal((await native(vault, { bearer: secondBearer, body: { ...batch([write]), ownerId: first.account.ownerId } })).status, 400);
  assert.equal((await native(location, { bearer: secondBearer })).status, 404);
  const snapshot = await (await native(vault + "?snapshot=1&limit=1", { bearer: firstBearer })).json();
  assert.equal(snapshot.hasMore, true);
  assert.equal((await native(vault + "?snapshot=1&pageToken=" + encodeURIComponent(snapshot.nextPageToken), { bearer: secondBearer })).status, 409);
  const archive = await (await native(vault + "?archive=1&limit=1", { bearer: firstBearer })).json();
  assert.equal(archive.hasMore, true);
  const archivePage = vault + "?archive=1&pageToken=" + encodeURIComponent(archive.nextPageToken);
  assert.equal((await native(archivePage, { bearer: secondBearer })).status, 409);
  eligible.delete(alice.user.id);
  assert.equal((await native(archivePage, { bearer: firstBearer })).status, 403);
  eligible.add(alice.user.id);
  assert.equal((await native(archivePage, { bearer: firstBearer })).status, 200);
  const firstFeed = (await (await native(vault + "?limit=1", { bearer: firstBearer })).json());
  assert.equal(firstFeed.hasMore, true);
  assert.equal(firstFeed.changes[0].path, notePath);
  assert.equal((await native(vault + "?cursor=" + encodeURIComponent(firstFeed.cursor), { bearer: secondBearer })).status, 409);
  assert.deepEqual((await (await native(vault, { bearer: secondBearer })).json()).changes, []);
  assert.equal((await native(vault, { bearer: secondBearer, body: { action: "undoMigration", checkpointId: randomUUID() } })).status, 404);

  eligible.delete(alice.user.id);
  assert.equal((await native(location, { bearer: firstBearer })).status, 403);
  eligible.add(alice.user.id);
  const renewed = await native(refresh, { body: { protocolVersion: 1, sessionId: first.sessionId, refreshToken: first.refreshToken } });
  assert.equal(renewed.status, 200);
  const rotated = await renewed.json();
  assert.deepEqual(rotated.capabilities, first.capabilities);
  assert.equal((await native(location, { bearer: firstBearer })).status, 401);
  assert.equal((await native(location, { bearer: rotated.accessToken })).status, 200);
  assert.equal((await native(session, { bearer: rotated.accessToken, method: "DELETE" })).status, 204);
  assert.equal((await native(location, { bearer: rotated.accessToken })).status, 401);
  assert.equal((await native(archivePage, { bearer: rotated.accessToken })).status, 401);
  console.log("Native vault sync passed explicit scoped consent, role and refresh checks, rollback-safe scope, batch HTTP behavior, and two-owner isolation.");
} finally {
  await store.close();
  if (!process.env.FUSION_NATIVE_AUTH_TEST_ROOT) await rm(root, { recursive: true, force: true });
}
