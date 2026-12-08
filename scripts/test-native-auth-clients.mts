import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { mkdtemp } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import type { NativeIdentity, NativeIdentityValidator } from "../src/lib/native-auth/contracts";

process.env.FUSION_CONNECTION_SECRET = "native-clients-test-only-secret-at-least-32-characters";
const { startRequestSchema, NATIVE_CALLBACK, NATIVE_CALLBACKS } = await import("../src/lib/native-auth/contracts");
const { NativeAuthError } = await import("../src/lib/native-auth/errors");
const { challengeFor } = await import("../src/lib/native-auth/crypto");
const { selectNativeGrant } = await import("../src/lib/native-auth/grants");
const { NativeAuthStore } = await import("../src/lib/native-auth/store");
const { createNativeHandlers } = await import("../src/lib/native-auth/handlers");
const { NATIVE_CONSENT_CSP } = await import("../src/lib/native-auth/consent");

const MAC = "com.obsidian-raven.fusion.mac.dev:/auth/callback";
const IOS = "com.obsidian-raven.fusion.ios:/auth/callback";
const issuer = "https://fusion.example.test";
let clock = Date.now();
const root = await mkdtemp(path.join(process.env.FUSION_NATIVE_AUTH_TEST_ROOT ?? tmpdir(), "fusion-native-clients-test-"));
const store = await NativeAuthStore.open({ url: pathToFileURL(path.join(root, "native-auth.db")).href, issuer, now: () => clock });
const user = { id: "user-native-ios", email: "ios@example.test", emailVerified: true, firstName: "Synthetic", lastName: null };
const grant = selectNativeGrant(user, [], { userIds: new Set([user.id]), emails: new Set<string>(), configured: true });
const identity: NativeIdentity = { user, workosSessionId: "session-native-ios", workosSessionExpiresAt: clock + 86_400_000, organizationId: null, grant };
const validate: NativeIdentityValidator = async (value) => value;
const handlers = createNativeHandlers({ issuer, store, browserIdentity: async () => identity, validateIdentity: validate });
const opaque = () => randomBytes(32).toString("base64url");
const denied = (code: string) => (error: unknown) => error instanceof NativeAuthError && error.code === code;
const begin = (client?: unknown) => {
  const verifier = opaque();
  const body: Record<string, unknown> = { protocolVersion: 1, state: opaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256" };
  if (client !== undefined) body.client = client;
  return { verifier, body };
};
// Today's construction, reproduced literally, so the Mac callback stays byte-identical.
function legacyMacCallback(transactionId: string, state: string, extra: [string, string]) {
  const url = new URL(MAC);
  url.searchParams.set("transactionId", transactionId); url.searchParams.set("state", state); url.searchParams.set("issuer", issuer);
  url.searchParams.set(...extra);
  return url.toString();
}
async function consented(client?: unknown, selectedStore = store) {
  clock += 61_000; // stay under the per-user consent budget (15/minute)
  const request = begin(client);
  const started = await selectedStore.start(request.body);
  const consent = await selectedStore.prepareConsent(started.transactionId, identity);
  return { request, started, consent };
}

try {
  // Fixed map only; the Mac value is unchanged.
  assert.deepEqual({ ...NATIVE_CALLBACKS }, { macos: MAC, ios: IOS });
  assert.equal(NATIVE_CALLBACK, MAC);
  assert.equal(Object.isFrozen(NATIVE_CALLBACKS), true);

  // Strict schema: optional client, only "macos" | "ios".
  for (const ok of [undefined, "macos", "ios"]) assert.equal(startRequestSchema.safeParse(begin(ok).body).success, true, `client ${ok}`);
  for (const bad of ["android", "", "IOS", "ios ", 1, null, ["ios"], { app: "ios" }, IOS]) assert.equal(startRequestSchema.safeParse(begin(bad).body).success, false, `client ${JSON.stringify(bad)}`);
  assert.equal(startRequestSchema.safeParse({ ...begin("ios").body, redirectUri: IOS }).success, false);
  await assert.rejects(() => store.start(begin("android").body), denied("invalid_request"));

  // macos without client (today's Mac) and with an explicit client: byte-identical callback.
  for (const client of [undefined, "macos"]) {
    const { request, started, consent } = await consented(client);
    const callback = await store.authorize(started.transactionId, consent.nonce, identity, true);
    const code = new URL(callback).searchParams.get("code")!;
    assert.equal(callback, legacyMacCallback(started.transactionId, request.body.state as string, ["code", code]));
    assert.equal(Object.keys(started).sort().join(","), "authorizationUrl,expiresAt,issuer,protocolVersion,transactionId");
  }
  {
    const { request, started, consent } = await consented();
    const callback = await store.authorize(started.transactionId, consent.nonce, identity, false);
    assert.equal(callback, legacyMacCallback(started.transactionId, request.body.state as string, ["error", "access_denied"]));
  }

  // ios: approve and deny both land on the iOS callback only.
  const ios = await consented("ios");
  const iosCallback = new URL(await store.authorize(ios.started.transactionId, ios.consent.nonce, identity, true));
  assert.equal(`${iosCallback.protocol}${iosCallback.pathname}`, IOS);
  assert.equal(iosCallback.searchParams.get("state"), ios.request.body.state);
  assert.equal(iosCallback.searchParams.get("issuer"), issuer);
  assert.match(iosCallback.searchParams.get("code")!, /^[A-Za-z0-9_-]{43}$/);
  const iosDenied = await consented("ios");
  const iosDeniedCallback = await store.authorize(iosDenied.started.transactionId, iosDenied.consent.nonce, identity, false);
  assert.ok(iosDeniedCallback.startsWith(`${IOS}?`));
  assert.equal(new URL(iosDeniedCallback).searchParams.get("error"), "access_denied");

  // Interleaved transactions never cross schemes.
  const pairs = await Promise.all(["ios", "macos", "ios", undefined].map((client) => consented(client)));
  for (const [index, pair] of pairs.entries()) {
    const callback = await store.authorize(pair.started.transactionId, pair.consent.nonce, identity, index % 2 === 0);
    const expected = pair.request.body.client === "ios" ? IOS : MAC;
    assert.ok(callback.startsWith(`${expected}?`), callback);
    assert.ok(!callback.includes(expected === IOS ? "fusion.mac.dev" : "fusion.ios"), callback);
  }

  // The browser form cannot choose a client: extra fields are rejected, and the stored client wins.
  {
    const { started } = await consented("ios");
    const page = await handlers.browser(new Request(`${issuer}/native/auth/authorize?transactionId=${started.transactionId}`));
    const html = await page.text();
    assert.equal(page.status, 200);
    assert.match(html, /<title>Connect Fusion for iPhone<\/title>/);
    assert.match(html, /Connect Fusion for iPhone\?/);
    assert.equal(html.includes("Fusion Mac"), false);
    const nonce = /name="nonce" value="([^"]+)"/.exec(html)![1];
    const post = (fields: Record<string, string>) => handlers.browser(new Request(`${issuer}/native/auth/authorize`, {
      method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" }, body: new URLSearchParams(fields),
    }));
    const tampered = await post({ transactionId: started.transactionId, nonce, decision: "allow", client: "macos" });
    assert.notEqual(tampered.status, 303);
    const redirected = await post({ transactionId: started.transactionId, nonce, decision: "allow" });
    assert.equal(redirected.status, 303);
    assert.ok(redirected.headers.get("location")!.startsWith(`${IOS}?`));
    assert.equal(redirected.headers.get("content-security-policy"), NATIVE_CONSENT_CSP);
  }
  {
    const { started } = await consented();
    const html = await (await handlers.browser(new Request(`${issuer}/native/auth/authorize?transactionId=${started.transactionId}`))).text();
    assert.match(html, /Connect Fusion Mac\?/);
    assert.equal(html.includes("iPhone"), false);
  }
  // Both fixed schemes, and nothing else, may receive the consent form's redirect.
  assert.match(NATIVE_CONSENT_CSP, /form-action 'self' com\.obsidian-raven\.fusion\.mac\.dev: com\.obsidian-raven\.fusion\.ios:;/);

  // Exchange, refresh and cancel work unchanged for an iOS transaction.
  {
    const { request, started, consent } = await consented("ios");
    const callback = new URL(await store.authorize(started.transactionId, consent.nonce, identity, true));
    const session = await store.exchange({ protocolVersion: 1, transactionId: started.transactionId, code: callback.searchParams.get("code")!, codeVerifier: request.verifier }, validate, true);
    assert.match(session.accessToken, /^fna1_/); assert.match(session.refreshToken!, /^fnr1_/);
    assert.equal(session.account.displayName, "Synthetic");
    const refreshed = await store.refresh({ protocolVersion: 1, sessionId: session.sessionId, refreshToken: session.refreshToken }, validate);
    assert.equal(refreshed.sessionId, session.sessionId);
    await store.session(refreshed.accessToken, validate);
    await store.revoke(refreshed.accessToken);
    await assert.rejects(() => store.session(refreshed.accessToken, validate), denied("session_revoked"));
    const cancelled = await consented("ios");
    await store.cancel({ protocolVersion: 1, transactionId: cancelled.started.transactionId, codeVerifier: cancelled.request.verifier });
    await assert.rejects(() => store.authorize(cancelled.started.transactionId, cancelled.consent.nonce, identity, true), denied("consent_used"));
  }

  // A stored value outside the map fails closed instead of redirecting anywhere.
  {
    const { started, consent } = await consented("ios");
    const raw = createClient({ url: pathToFileURL(path.join(root, "native-auth.db")).href });
    await raw.execute({ sql: "UPDATE native_transactions SET client = 'android' WHERE id = ?", args: [started.transactionId] });
    raw.close();
    await assert.rejects(() => store.authorize(started.transactionId, consent.nonce, identity, true));
  }

  // Pre-migration database: rows without the column read as macos, and the column defaults to macos.
  {
    const legacyUrl = pathToFileURL(path.join(root, "legacy.db")).href;
    const legacy = createClient({ url: legacyUrl });
    await legacy.execute("CREATE TABLE native_transactions (id TEXT PRIMARY KEY, issuer TEXT NOT NULL, state TEXT NOT NULL, challenge TEXT NOT NULL, expires_at INTEGER NOT NULL, retain_until INTEGER NOT NULL, status TEXT NOT NULL, consent_hash TEXT, identity TEXT, code_hash TEXT UNIQUE, code_expires_at INTEGER, session_id TEXT, scope TEXT, consented_scope TEXT)");
    await legacy.execute("CREATE TABLE native_sessions (id TEXT PRIMARY KEY, issuer TEXT NOT NULL, token_hash TEXT NOT NULL UNIQUE, owner_id TEXT NOT NULL, identity TEXT NOT NULL, expires_at INTEGER NOT NULL, revoked_at INTEGER, scope TEXT)");
    await legacy.execute("CREATE TABLE native_admission (key TEXT PRIMARY KEY, count INTEGER NOT NULL, expires_at INTEGER NOT NULL)");
    await legacy.execute("PRAGMA user_version = 1");
    const oldId = "00000000-0000-4000-8000-0000000000aa"; const oldState = opaque();
    await legacy.execute({ sql: "INSERT INTO native_transactions (id, issuer, state, challenge, expires_at, retain_until, status) VALUES (?, ?, ?, ?, ?, ?, 'pending')", args: [oldId, issuer, oldState, challengeFor(opaque()), clock + 300_000, clock + 300_000] });
    legacy.close();
    const migrated = await NativeAuthStore.open({ url: legacyUrl, issuer, now: () => clock });
    try {
      const check = createClient({ url: legacyUrl });
      const column = (await check.execute("PRAGMA table_info(native_transactions)")).rows.find((row) => row.name === "client");
      assert.equal(column?.dflt_value, "'macos'");
      assert.equal((await check.execute({ sql: "SELECT client FROM native_transactions WHERE id = ?", args: [oldId] })).rows[0].client, "macos");
      assert.equal((await check.execute("PRAGMA user_version")).rows[0].user_version, 1);
      // An older deployment's INSERT (no client column named) also reads as macos.
      await check.execute({ sql: "INSERT INTO native_transactions (id, issuer, state, challenge, expires_at, retain_until, status) VALUES (?, ?, ?, ?, ?, ?, 'pending')", args: ["00000000-0000-4000-8000-0000000000bb", issuer, opaque(), challengeFor(opaque()), clock + 300_000, clock + 300_000] });
      assert.equal((await check.execute("SELECT client FROM native_transactions WHERE id = '00000000-0000-4000-8000-0000000000bb'")).rows[0].client, "macos");
      check.close();
      const consent = await migrated.prepareConsent(oldId, identity);
      const callback = await migrated.authorize(oldId, consent.nonce, identity, true);
      assert.equal(callback, legacyMacCallback(oldId, oldState, ["code", new URL(callback).searchParams.get("code")!]));
      // Reopening an already-migrated database is a no-op.
      await (await NativeAuthStore.open({ url: legacyUrl, issuer, now: () => clock })).close();
    } finally { await migrated.close(); }
  }
  console.log("Native client callbacks passed: fixed macos/ios map, strict client field, byte-identical Mac callback, no cross-scheme redirects, iPhone consent label, iOS exchange/refresh/cancel, fail-closed stored values and default-macos migration.");
} finally {
  await store.close();
}
