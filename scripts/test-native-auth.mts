import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { spawn } from "node:child_process";
import { createClient } from "@libsql/client";
import type { NativeIdentity, NativeIdentityValidator } from "../src/lib/native-auth/contracts";

process.env.FUSION_CONNECTION_SECRET = "native-auth-test-only-secret-at-least-32-characters";
const { startRequestSchema, exchangeRequestSchema, NATIVE_CALLBACK, NATIVE_CAPABILITIES } = await import("../src/lib/native-auth/contracts");
const { NativeAuthError } = await import("../src/lib/native-auth/errors");
const { sha256, challengeFor } = await import("../src/lib/native-auth/crypto");
const { selectNativeGrant, revalidateNativeGrant } = await import("../src/lib/native-auth/grants");
const { NativeAuthStore } = await import("../src/lib/native-auth/store");
const { canonicalIssuer, readNativeJson, assertBrowserOrigin, escapeHtml, classifyNativeApiPath } = await import("../src/lib/native-auth/http");
const { nativeDisplayName, nativeTextFits } = await import("../src/lib/native-auth/text");
const issuer = "https://fusion.example.test";
let clock = Date.now();
const root = await mkdtemp(path.join(process.env.FUSION_NATIVE_AUTH_TEST_ROOT ?? tmpdir(), "fusion-native-auth-test-"));
const url = pathToFileURL(path.join(root, "native-auth.db")).href;
const store = await NativeAuthStore.open({ url, issuer, now: () => clock });
const other = await NativeAuthStore.open({ url, issuer, now: () => clock });
const user = { id: "user-native-a", email: "a@example.test", emailVerified: true, firstName: "A <script>", lastName: null };
const allowlist = { userIds: new Set([user.id]), emails: new Set<string>(), configured: true };
const grant = selectNativeGrant(user, [], allowlist);
const identity: NativeIdentity = { user, workosSessionId: "session-native-a", workosSessionExpiresAt: clock + 3_600_000, organizationId: null, grant };
const validate: NativeIdentityValidator = async (value) => value;
const token = () => randomBytes(32).toString("base64url");
const input = () => { const verifier = token(); return { verifier, body: { protocolVersion: 1 as const, state: token(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256" as const } }; };
const denied = (code: string) => (error: unknown) => error instanceof NativeAuthError && error.code === code;
async function authorized(selectedStore = store) {
  const request = input();
  const started = await selectedStore.start(request.body);
  const consent = await selectedStore.prepareConsent(started.transactionId, identity);
  const callback = new URL(await selectedStore.authorize(started.transactionId, consent.nonce, identity, true));
  assert.equal(`${callback.protocol}${callback.pathname}`, NATIVE_CALLBACK);
  assert.equal(callback.searchParams.get("state"), request.body.state);
  const exchange = { protocolVersion: 1 as const, transactionId: started.transactionId, code: callback.searchParams.get("code")!, codeVerifier: request.verifier };
  return { request, started, callback, exchange };
}
try {
  assert.equal(startRequestSchema.safeParse(input().body).success, true);
  for (const bad of [{ ...input().body, protocolVersion: 0 }, { ...input().body, redirectUri: "evil:/callback" }, { ...input().body, codeChallengeMethod: "plain" }, { ...input().body, state: "a" }]) assert.equal(startRequestSchema.safeParse(bad).success, false);
  assert.equal(exchangeRequestSchema.safeParse({ protocolVersion: 1, transactionId: randomUUID(), code: token(), codeVerifier: "!".repeat(43) }).success, false);
  assert.equal(canonicalIssuer(issuer), issuer);
  for (const invalid of ["http://fusion.example.test", `${issuer}/path`, `${issuer}?x=1`, "https://u:p@fusion.example.test", `${issuer}/`, "https://FUSION.example.test"]) assert.throws(() => canonicalIssuer(invalid), denied("backend_unavailable"));
  assert.equal(classifyNativeApiPath("/api/native/v1/session"), true);
  assert.equal(classifyNativeApiPath("/api/native/v1/session/foreign"), false);
  assert.equal(classifyNativeApiPath("/api/native/v2/session"), false);
  assert.equal(escapeHtml('<script>"&'), "&lt;script&gt;&quot;&amp;");
  assert.equal(nativeDisplayName(["😀".repeat(100), "名".repeat(100)], user.email), "😀".repeat(64));
  assert.equal(nativeDisplayName(["\u0000\u200e\n", null], user.email), user.email);
  assert.equal(nativeDisplayName(["a".repeat(254) + "😀", null], user.email), "a".repeat(254));
  assert.equal(nativeTextFits("é".repeat(161), 320), false);
  assert.equal(nativeTextFits("fixture\u200e", 320), false);
  assert.throws(() => assertBrowserOrigin(new Request(issuer, { method: "POST" }), issuer), denied("access_denied"));
  assert.throws(() => assertBrowserOrigin(new Request(issuer, { method: "POST", headers: { origin: "https://evil.test" } }), issuer), denied("access_denied"));
  assertBrowserOrigin(new Request(issuer, { method: "POST", headers: { origin: issuer } }), issuer);
  await assert.rejects(() => readNativeJson(new Request(issuer, { method: "POST", headers: { "content-type": "application/json" }, body: '"' + "x".repeat(8192) + '"' }), issuer), denied("invalid_request"));
  await assert.rejects(() => readNativeJson(new Request(issuer, { method: "POST", headers: { "content-type": "application/json", origin: "null" }, body: "{}" }), issuer), denied("access_denied"));

  const member = { id: randomUUID(), userId: user.id, email: user.email, role: "member" as const, status: "active" as const, expiresAt: null, acceptedAt: null, createdAt: new Date(clock).toISOString(), updatedAt: new Date(clock).toISOString() };
  const memberGrant = selectNativeGrant(user, [member], allowlist);
  assert.equal(memberGrant.kind, "membership");
  assert.throws(() => selectNativeGrant(user, [{ ...member, status: "suspended" }], allowlist), denied("access_denied"));
  assert.throws(() => selectNativeGrant(user, [{ ...member, userId: "other-user" }], allowlist), denied("access_denied"));
  assert.throws(() => revalidateNativeGrant(memberGrant, user, [], allowlist), denied("access_denied"));
  const emailAllowlist = { userIds: new Set<string>(), emails: new Set([user.email]), configured: true };
  const emailGrant = selectNativeGrant(user, [], emailAllowlist);
  assert.throws(() => selectNativeGrant({ ...user, emailVerified: false }, [], emailAllowlist), denied("access_denied"));
  assert.throws(() => revalidateNativeGrant(emailGrant, { ...user, email: "new@example.test" }, [], emailAllowlist), denied("access_denied"));
  assert.throws(() => selectNativeGrant(user, [{ ...member, status: "invited", userId: null }], { ...allowlist, userIds: new Set<string>() }), denied("access_denied"));

  const flow = await authorized();
  await assert.rejects(() => store.exchange({ ...flow.exchange, codeVerifier: token() }, validate), denied("invalid_grant"));
  const concurrent = await Promise.allSettled([store.exchange(flow.exchange, validate), other.exchange(flow.exchange, validate)]);
  assert.equal(concurrent.filter((result) => result.status === "fulfilled").length, 1, "one successful exchange across independent connections");
  const session = concurrent.find((result) => result.status === "fulfilled")!.value;
  assert.match(session.accessToken, /^fna1_[A-Za-z0-9_-]{43}$/);
  assert.deepEqual(session.capabilities, [...NATIVE_CAPABILITIES]);
  assert.equal(Date.parse(session.expiresAt), clock + 15 * 60_000);
  assert.equal((await other.session(session.accessToken, validate)).account.ownerId, session.account.ownerId);
  await assert.rejects(() => other.exchange(flow.exchange, validate), denied("invalid_grant"));
  await assert.rejects(() => store.prepareConsent(flow.started.transactionId, identity), denied("consent_used"), "exchanged consent is already used");
  await store.cancel({ protocolVersion: 1, transactionId: flow.started.transactionId, codeVerifier: flow.request.verifier });
  await assert.rejects(() => other.session(session.accessToken, validate), denied("session_revoked"));
  await store.revoke(session.accessToken);
  await other.revoke(session.accessToken);

  const csrf = input(); const csrfStart = await store.start(csrf.body); const preview = await store.prepareConsent(csrfStart.transactionId, identity);
  await assert.rejects(() => store.authorize(csrfStart.transactionId, token(), identity, true), denied("invalid_grant"));
  await assert.rejects(() => store.authorize(csrfStart.transactionId, preview.nonce, { ...identity, workosSessionId: "changed-session" }, true), denied("invalid_grant"));
  const deniedCallback = new URL(await store.authorize(csrfStart.transactionId, preview.nonce, identity, false));
  assert.equal(deniedCallback.searchParams.get("error"), "access_denied");
  assert.equal(deniedCallback.searchParams.has("code"), false);
  await assert.rejects(() => store.authorize(csrfStart.transactionId, preview.nonce, identity, true), denied("consent_used"));

  const alreadyAuthorized = await authorized();
  await assert.rejects(() => store.prepareConsent(alreadyAuthorized.started.transactionId, identity), denied("consent_used"));
  await assert.rejects(() => store.authorize(alreadyAuthorized.started.transactionId, token(), identity, true), denied("consent_used"));
  const pendingExpired = await store.start(input().body);
  const pendingPreview = await store.prepareConsent(pendingExpired.transactionId, identity);
  const savedClock = clock;
  clock = Date.parse(pendingExpired.expiresAt) + 1;
  await assert.rejects(() => store.authorize(pendingExpired.transactionId, pendingPreview.nonce, identity, true), denied("session_expired"));
  clock = savedClock;

  const cancelled = await authorized();
  await store.cancel({ protocolVersion: 1, transactionId: cancelled.started.transactionId, codeVerifier: cancelled.request.verifier });
  await assert.rejects(() => other.exchange(cancelled.exchange, validate), denied("invalid_grant"));
  const expired = await authorized(); clock += 60_001;
  await assert.rejects(() => other.exchange(expired.exchange, validate), denied("invalid_grant"));
  const shortIdentity = { ...identity, workosSessionExpiresAt: clock + 8_000 };
  const short = await authorized(); const shortSession = await store.exchange(short.exchange, async () => shortIdentity);
  assert.equal(Date.parse(shortSession.expiresAt), clock + 8_000);
  clock += 8_001;
  await assert.rejects(() => other.session(shortSession.accessToken, validate), denied("session_expired"));

  const raced = await authorized();
  const race = await Promise.allSettled([store.exchange(raced.exchange, validate), other.cancel({ protocolVersion: 1, transactionId: raced.started.transactionId, codeVerifier: raced.request.verifier })]);
  if (race[0].status === "fulfilled") {
    const raceToken = race[0].value.accessToken;
    await assert.rejects(() => store.session(raceToken, validate), denied("session_revoked"));
  }
  assert.equal(race[1].status, "fulfilled");

  const processFlow = await authorized();
  function worker(action: "exchange" | "cancel" | "crash-before-commit", request = processFlow.exchange) {
    return new Promise<{ ok: boolean; token?: string }>((resolve, reject) => {
      const child = spawn(process.execPath, ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", "--import=./scripts/register-ts-test-loader.mjs", "scripts/test-native-auth-worker.mts"], { cwd: process.cwd(), env: { ...process.env, NATIVE_TEST_URL: url, NATIVE_TEST_ISSUER: issuer, NATIVE_TEST_NOW: String(clock), NATIVE_TEST_ACTION: action }, stdio: ["pipe", "pipe", "pipe"] });
      let stdout = ""; let stderr = "";
      child.stdout.on("data", (value) => { stdout += value; }); child.stderr.on("data", (value) => { stderr += value; });
      child.on("error", reject); child.on("close", (code) => { if (code !== 0) reject(new Error(stderr)); else resolve(JSON.parse(stdout)); });
      child.stdin.end(JSON.stringify(request));
    });
  }
  const children = await Promise.all([worker("exchange"), worker("exchange")]);
  assert.equal(children.filter((result) => result.ok).length, 1, "one successful redemption across separate OS processes");
  const childToken = children.find((result) => result.ok)!.token!;
  await other.close();
  const reopened = await NativeAuthStore.open({ url, issuer, now: () => clock });
  assert.equal((await reopened.session(childToken, validate)).account.ownerId, session.account.ownerId);
  await reopened.cancel({ protocolVersion: 1, transactionId: processFlow.started.transactionId, codeVerifier: processFlow.request.verifier });
  await assert.rejects(() => reopened.session(childToken, validate), denied("session_revoked"));
  await reopened.close();

  const processRace = await authorized();
  const raceChildren = await Promise.all([worker("exchange", processRace.exchange), worker("cancel", processRace.exchange)]);
  assert.equal(raceChildren[1].ok, true, "cancellation completes across a competing OS process");
  if (raceChildren[0].ok) await assert.rejects(() => store.session(raceChildren[0].token!, validate), denied("session_revoked"));
  await assert.rejects(() => store.exchange(processRace.exchange, validate), denied("invalid_grant"));

  const tombstone = await authorized();
  const tombstoneSession = await store.exchange(tombstone.exchange, validate);
  clock += 300_001;
  await store.start(input().body); // prune original five-minute transaction deadline
  assert.equal((await store.session(tombstoneSession.accessToken, validate)).sessionId, tombstoneSession.sessionId);
  await store.cancel({ protocolVersion: 1, transactionId: tombstone.started.transactionId, codeVerifier: tombstone.request.verifier });
  await assert.rejects(() => store.session(tombstoneSession.accessToken, validate), denied("session_revoked"));

  const rollback = await authorized();
  const diagnostic = createClient({ url });
  const beforeRollback = (await diagnostic.execute("SELECT COUNT(*) AS count FROM native_sessions")).rows[0].count;
  await diagnostic.execute("CREATE TRIGGER native_test_abort BEFORE UPDATE OF status ON native_transactions WHEN NEW.status = 'consumed' BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END");
  await assert.rejects(() => store.exchange(rollback.exchange, validate));
  assert.equal((await diagnostic.execute("SELECT COUNT(*) AS count FROM native_sessions")).rows[0].count, beforeRollback, "failed consumption rolls back session insertion");
  await diagnostic.execute("DROP TRIGGER native_test_abort");
  diagnostic.close();
  const recovered = await store.exchange(rollback.exchange, validate);
  await store.revoke(recovered.accessToken);

  await worker("crash-before-commit");
  const crashReopened = await NativeAuthStore.open({ url, issuer, now: () => clock });
  const crashProbe = createClient({ url });
  assert.equal((await crashProbe.execute("SELECT count FROM native_admission WHERE key = 'uncommitted-process-fixture'")).rows.length, 0, "process exit cannot persist an uncommitted write");
  crashProbe.close();
  await assert.rejects(() => crashReopened.session(recovered.accessToken, validate), denied("session_revoked"));
  await crashReopened.close();
  const files = await readdir(root);
  assert.ok(files.includes("native-auth.db"), "the fixture database must be inspected");
  for (const name of files) {
    let bytes: Buffer;
    try {
      bytes = await readFile(path.join(root, name));
    } catch (error) {
      // SQLite may remove a transient sidecar as a closing connection settles.
      if ((name === "native-auth.db-shm" || name === "native-auth.db-wal") &&
          (error as NodeJS.ErrnoException).code === "ENOENT") continue;
      throw error;
    }
    for (const secret of [flow.exchange.code, session.accessToken, childToken, user.email, user.id, identity.workosSessionId]) assert.equal(bytes.includes(Buffer.from(secret)), false, "no raw credential or identity payload in SQLite artifacts");
  }
  assert.equal(sha256("x").length, 64);
  console.log("Native authentication tests passed: contracts, grant binding, consent, expiry, durable two-process replay/cancel races, cancellation tombstones, rollback/crash restart, encrypted identity and hashed credentials.");
} finally {
  await store.close();
  await other.close();
  if (!process.env.FUSION_NATIVE_AUTH_TEST_ROOT) await rm(root, { recursive: true, force: true });
}
