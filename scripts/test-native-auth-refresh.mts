import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { mkdtemp, readFile, readdir, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import type { NativeIdentity, NativeIdentityValidator } from "../src/lib/native-auth/contracts";

process.env.FUSION_CONNECTION_SECRET = "native-refresh-test-only-secret-at-least-32-characters";
const { NativeAuthStore } = await import("../src/lib/native-auth/store");
const { NativeAuthError } = await import("../src/lib/native-auth/errors");
const { challengeFor } = await import("../src/lib/native-auth/crypto");
const { validateNativeIdentity } = await import("../src/lib/native-auth/upstream");
const { createNativeHandlers } = await import("../src/lib/native-auth/handlers");
const { classifyNativeApiPath } = await import("../src/lib/native-auth/http");
const issuer = "https://fusion.example.test";
const opaque = () => randomBytes(32).toString("base64url");
const denied = (code: string) => (error: unknown) => error instanceof NativeAuthError && error.code === code;
const valid: NativeIdentityValidator = async (value) => value;
async function fixture(run: (f: Awaited<ReturnType<typeof setup>>) => Promise<void>) {
  const f = await setup();
  try {
    await run(f);
  } finally {
    await f.store.close();
    await f.other.close();
    if (!process.env.FUSION_NATIVE_AUTH_TEST_ROOT) await rm(f.root, { recursive: true, force: true });
  }
}
async function setup() {
  let now = Date.now();
  const root = await mkdtemp(path.join(process.env.FUSION_NATIVE_AUTH_TEST_ROOT ?? tmpdir(), "fusion-native-refresh-"));
  const url = pathToFileURL(path.join(root, "auth.db")).href;
  const options = { url, issuer, now: () => now };
  const store = await NativeAuthStore.open(options);
  const other = await NativeAuthStore.open(options);
  const identity: NativeIdentity = { user: { id: "fixture-user", email: "fixture@example.test", emailVerified: true, firstName: "Fixture", lastName: null }, workosSessionId: "fixture-workos-session", workosSessionExpiresAt: now + 86_400_000, organizationId: null, grant: { kind: "allowlist-user", userId: "fixture-user" } };
  async function signIn(refresh = true) {
    const verifier = opaque();
    const start = await store.start({ protocolVersion: 1, state: opaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256" });
    const consent = await store.prepareConsent(start.transactionId, identity);
    const callback = new URL(await store.authorize(start.transactionId, consent.nonce, identity, true));
    const request = { protocolVersion: 1, transactionId: start.transactionId, code: callback.searchParams.get("code"), codeVerifier: verifier };
    const credential = await store.exchange(request, valid, refresh, true);
    return { credential, request, cancel: { protocolVersion: 1, transactionId: start.transactionId, codeVerifier: verifier } };
  }
  return { root, url, options, store, other, identity, signIn, now: () => now, advance: (ms: number) => { now += ms; } };
}
const requestFor = (credential: { sessionId: string; refreshToken?: string }) => ({ protocolVersion: 1, sessionId: credential.sessionId, refreshToken: credential.refreshToken });

if (process.platform !== "win32") await fixture(async (f) => {
  const first = (await f.signIn()).credential;
  const second = (await f.signIn(false)).credential;
  {
    const legacy = createClient({ url: f.url });
    try {
      // Recreate the schema-1 rollback shape while the first two stores are open.
      await legacy.execute("ALTER TABLE native_transactions DROP COLUMN scope");
      await legacy.execute("ALTER TABLE native_transactions DROP COLUMN consented_scope");
      await legacy.execute("ALTER TABLE native_sessions DROP COLUMN scope");
      assert.equal((await legacy.execute("PRAGMA user_version")).rows[0].user_version, 1);
    } finally { legacy.close(); }
  }

  // Let libSQL finalize closed writer handles before checking the live stores.
  await globalThis.gc!({ execution: "async" });
  const sidecars = ["auth.db-shm", "auth.db-wal"].map((name) => path.join(f.root, name));
  const inodes = await Promise.all(sidecars.map(async (file) => (await stat(file)).ino));
  const third = await NativeAuthStore.open(f.options);
  try {
    assert.deepEqual(await Promise.all(sidecars.map(async (file) => (await stat(file)).ino)), inodes);
    assert.equal((await f.store.session(first.accessToken, valid)).sessionId, first.sessionId);
    assert.equal((await f.other.session(second.accessToken, valid)).sessionId, second.sessionId);
    assert.equal((await third.refresh(requestFor(first), valid, true)).sessionId, first.sessionId);
    const rollback = createClient({ url: f.url });
    try {
      assert.equal((await rollback.execute("PRAGMA user_version")).rows[0].user_version, 1);
      assert.equal((await rollback.execute({ sql: "SELECT id FROM native_sessions WHERE id = ?", args: [second.sessionId] })).rows[0].id, second.sessionId);
      await rollback.execute({ sql: "UPDATE native_sessions SET revoked_at = ? WHERE id = ?", args: [f.now(), second.sessionId] });
    } finally { rollback.close(); }
    await assert.rejects(() => third.session(second.accessToken, valid), denied("session_revoked"));
  } finally { await third.close(); }
  await globalThis.gc!({ execution: "async" });
  assert.deepEqual(await Promise.all(sidecars.map(async (file) => (await stat(file)).ino)), inodes);
});

await fixture(async (f) => {
  const { credential, cancel } = await f.signIn();
  assert.match(credential.refreshToken ?? "", /^fnr1_[A-Za-z0-9_-]{43}$/, "opt-in exchange must issue a refresh grant (RED on 0.18.0)");
  assert.equal(Date.parse(credential.refreshExpiresAt!), f.identity.workosSessionExpiresAt, "Refresh must remain usable through the WorkOS session, not end after thirty minutes.");
  f.advance(14 * 60_000);
  const rotated = await f.store.refresh(requestFor(credential), valid, true);
  assert.equal(rotated.sessionId, credential.sessionId);
  assert.equal(rotated.account.ownerId, credential.account.ownerId);
  assert.notEqual(rotated.accessToken, credential.accessToken);
  assert.notEqual(rotated.refreshToken, credential.refreshToken);
  assert.equal(Date.parse(rotated.expiresAt), f.now() + 900_000);
  await assert.rejects(() => f.store.refresh(requestFor(credential), valid, true), denied("invalid_grant"));
  await assert.rejects(() => f.store.session(credential.accessToken, valid), denied("session_revoked"));
  f.advance(2 * 60_000);
  assert.equal((await f.store.session(rotated.accessToken, valid)).sessionId, credential.sessionId);
  // Reopening the same file preserves refresh authority; schema 1 remains rollback-readable.
  const reopened = await NativeAuthStore.open(f.options);
  const next = await reopened.refresh(requestFor(rotated), valid, true);
  await reopened.close();
  const db = createClient({ url: f.url });
  assert.equal((await db.execute("PRAGMA user_version")).rows[0].user_version, 1);
  db.close();
  for (const name of await readdir(f.root)) {
    const bytes = await readFile(path.join(f.root, name));
    for (const secret of [credential.accessToken, credential.refreshToken!, rotated.accessToken, rotated.refreshToken, next.refreshToken]) assert.equal(bytes.includes(Buffer.from(secret)), false, "database/WAL must never contain credentials");
  }
  // Start/pruning after the initial access expiry must retain the original cancel authority.
  await f.signIn(false);
  await f.other.cancel(cancel);
  await assert.rejects(() => f.store.refresh(requestFor(next), valid, true), denied("session_revoked"));
  const legacy = await f.signIn(false);
  assert.equal(Object.hasOwn(legacy.credential, "refreshToken"), false);
  assert.equal(Object.hasOwn(legacy.credential, "refreshExpiresAt"), false);
});

await fixture(async (f) => {
  const { credential } = await f.signIn();
  const results = await Promise.allSettled([f.store.refresh(requestFor(credential), valid, true), f.other.refresh(requestFor(credential), valid, true)]);
  assert.equal(results.filter((result) => result.status === "fulfilled").length, 1, "one atomic winner across connections");
  const winner = results.find((result) => result.status === "fulfilled")!.value;
  await f.other.revoke(credential.accessToken);
  await assert.rejects(() => f.store.refresh(requestFor(winner), valid, true), denied("session_revoked"));
  await assert.rejects(() => f.store.session(winner.accessToken, valid), denied("session_revoked"));
});

for (const action of ["logout", "cancel", "authority-denied"] as const) await fixture(async (f) => {
  const { credential, cancel } = await f.signIn();
  let started!: () => void; let resume!: () => void;
  const paused = new Promise<void>((resolve) => { started = resolve; });
  const released = new Promise<void>((resolve) => { resume = resolve; });
  const pending = f.store.refresh(requestFor(credential), async (identity) => { started(); await released; return identity; }, true);
  await paused;
  if (action === "logout") await f.other.revoke(credential.accessToken);
  if (action === "cancel") await f.other.cancel(cancel);
  if (action === "authority-denied") await assert.rejects(() => f.other.refresh(requestFor(credential), async () => { throw new NativeAuthError("access_denied"); }, true), denied("access_denied"));
  resume();
  await assert.rejects(() => pending, denied("session_revoked"));
});

for (const field of ["user", "workosSessionId", "organizationId", "grant"] as const) await fixture(async (f) => {
  const { credential } = await f.signIn();
  const changes = { user: { ...f.identity.user, id: "different-user" }, workosSessionId: "different-session", organizationId: "different-org", grant: { kind: "allowlist-user" as const, userId: "different-user" } };
  await assert.rejects(() => f.store.refresh(requestFor(credential), async (identity) => ({ ...identity, [field]: changes[field] }), true), denied("access_denied"));
  await assert.rejects(() => f.store.refresh(requestFor(credential), valid, true), denied("session_revoked"));
});

for (const removal of ["allowlist", "workos"] as const) await fixture(async (f) => {
  const { credential } = await f.signIn();
  const validate: NativeIdentityValidator = (identity) => validateNativeIdentity(identity, {
    now: f.now, memberships: async () => [], allowlist: () => ({ configured: true, userIds: new Set(removal === "allowlist" ? [] : [identity.user.id]), emails: new Set() }),
    workos: { getUser: async () => identity.user, listSessions: async () => ({ data: [{ id: identity.workosSessionId, userId: identity.user.id, status: removal === "workos" ? "revoked" : "active", expiresAt: new Date(identity.workosSessionExpiresAt).toISOString() }], listMetadata: {} }) },
  });
  await assert.rejects(() => f.store.refresh(requestFor(credential), validate, true), denied(removal === "allowlist" ? "access_denied" : "session_revoked"));
  await assert.rejects(() => f.store.refresh(requestFor(credential), valid, true), denied("session_revoked"));
});

await fixture(async (f) => {
  const { credential } = await f.signIn();
  await assert.rejects(() => f.store.refresh({ ...requestFor(credential), sessionId: randomUUID() }, valid, true), denied("invalid_grant"));
  await assert.rejects(() => f.store.refresh(requestFor(credential), async () => { throw new NativeAuthError("backend_unavailable"); }, true), denied("backend_unavailable"));
  f.advance(16 * 60_000);
  await f.signIn(false); // Prune must retain access-expired sessions with live refresh grants.
  const refreshed = await f.store.refresh(requestFor(credential), valid, true);
  f.advance(45 * 60_000);
  const afterSleep = await f.store.refresh(requestFor(refreshed), valid, true);
  assert.equal(Date.parse(afterSleep.refreshExpiresAt), f.identity.workosSessionExpiresAt);
  f.advance(f.identity.workosSessionExpiresAt - f.now());
  await assert.rejects(() => f.store.refresh(requestFor(afterSleep), valid, true), denied("session_expired"));
});

await fixture(async (f) => {
  f.identity.workosSessionExpiresAt = f.now() + 5000;
  const { credential } = await f.signIn();
  assert.equal(credential.expiresAt, credential.refreshExpiresAt);
  f.advance(5000);
  await assert.rejects(() => f.store.refresh(requestFor(credential), valid, true), denied("session_expired"));
});

await fixture(async (f) => {
  let { credential } = await f.signIn();
  for (let index = 0; index < 63; index++) {
    if (index % 9 === 0) f.advance(60_001);
    credential = await f.store.refresh(requestFor(credential), valid, true);
  }
  await assert.rejects(() => f.store.refresh(requestFor(credential), valid, true), denied("rate_limited"));
  f.advance(24 * 60_000);
  const recovered = await f.store.refresh(requestFor(credential), valid, true);
  assert.equal(recovered.sessionId, credential.sessionId, "expired aliases prune without losing the live grant");
});

await fixture(async (f) => {
  let { credential } = await f.signIn();
  for (let index = 0; index < 70; index++) {
    f.advance(14 * 60_000);
    credential = await f.store.refresh(requestFor(credential), valid, true);
    assert.ok(credential.refreshExpiresAt);
    assert.equal(Date.parse(credential.refreshExpiresAt), f.identity.workosSessionExpiresAt);
  }
  const db = createClient({ url: f.url });
  const retained = Number((await db.execute("SELECT COUNT(*) AS count FROM native_refresh_grants")).rows[0].count);
  db.close();
  assert.ok(retained <= 3, "normal renewal beyond 64 rotations must stay bounded without cutting off a valid WorkOS session");
  assert.equal(credential.sessionId, (await f.store.session(credential.accessToken, valid)).sessionId);
});

await fixture(async (f) => {
  assert.equal(classifyNativeApiPath("/api/native/v1/auth/refresh"), true);
  const { credential } = await f.signIn();
  const handlers = createNativeHandlers({ issuer, store: f.store, browserIdentity: async () => f.identity, validateIdentity: valid });
  const response = await handlers.api(new Request(`${issuer}/api/native/v1/auth/refresh`, { method: "POST", headers: { "content-type": "application/json", "x-fusion-native-protocol": "1" }, body: JSON.stringify(requestFor(credential)) }));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.equal((await response.json()).sessionId, credential.sessionId);
  for (const refreshSupported of [false, true]) for (const window of [undefined, "unknown", "workos"]) {
    const headers = { "content-type": "application/json", ...(refreshSupported ? { "x-fusion-native-refresh": "1" } : {}), ...(window ? { "x-fusion-native-refresh-window": window } : {}) };
    const capabilities = await handlers.api(new Request(`${issuer}/api/native/v1/capabilities`, { headers }));
    assert.equal((await capabilities.json()).authentication.refreshSupported, refreshSupported, "295 keeps the original capability descriptor");
    const verifier = opaque();
    const start = await f.store.start({ protocolVersion: 1, state: opaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256" });
    const consent = await f.store.prepareConsent(start.transactionId, f.identity);
    const callback = new URL(await f.store.authorize(start.transactionId, consent.nonce, f.identity, true));
    const exchange = await handlers.api(new Request(`${issuer}/api/native/v1/auth/exchange`, { method: "POST", headers, body: JSON.stringify({ protocolVersion: 1, transactionId: start.transactionId, code: callback.searchParams.get("code"), codeVerifier: verifier }) }));
    assert.equal(exchange.status, 200);
    const body = await exchange.json();
    assert.equal(Object.hasOwn(body, "refreshToken"), refreshSupported);
    assert.equal(Object.hasOwn(body, "refreshExpiresAt"), refreshSupported);
    const legacyKeys = ["protocolVersion", "issuer", "sessionId", "account", "expiresAt", "capabilities", "tokenType", "accessToken"];
    assert.deepEqual(Object.keys(body).sort(), [...legacyKeys, ...(refreshSupported ? ["refreshToken", "refreshExpiresAt"] : [])].sort());
    if (refreshSupported) {
      assert.equal(Date.parse(body.refreshExpiresAt), window === "workos" ? f.identity.workosSessionExpiresAt : f.now() + 1_800_000);
      const renewed = await handlers.api(new Request(`${issuer}/api/native/v1/auth/refresh`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(requestFor(body)) }));
      assert.equal(renewed.status, 200);
      assert.equal(Date.parse((await renewed.json()).refreshExpiresAt), f.now() + 1_800_000, "no new window header preserves the 296 response bound, even after a WorkOS-window grant");
    }
  }
});
console.log("Native refresh passed: opt-in legacy compatibility, renewal, atomic rotation/replay, binding, logout/cancel/denial races, upstream removal, expiry, restart, schema 1 and hash-only storage.");
