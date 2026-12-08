import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import { mock } from "node:test";
import { pathToFileURL } from "node:url";
import { createArtifactCitationEvidence } from "../../../src/lib/artifact-citations";
import { readSharedConversation } from "../../../src/lib/conversation-shares";
import { challengeFor, nativeOwnerId, randomOpaque } from "../../../src/lib/native-auth/crypto";
import type { NativeIdentity } from "../../../src/lib/native-auth/contracts";
import { createNativeHandlers } from "../../../src/lib/native-auth/handlers";
import { NativeAuthStore } from "../../../src/lib/native-auth/store";

const root = await mkdtemp(path.join(tmpdir(), "fusion-share-loopback-"));
const day = 86_400_000;
process.env.FUSION_CONNECTION_SECRET = "fixture-only-share-secret-32-characters";
process.env.FUSION_CHAT_SHARE_DATA_ROOT = path.join(root, "shares");
process.env.FUSION_CITATION_DATA_ROOT = path.join(root, "citations");
delete process.env.FUSION_SHARE_ENABLED;
const issuer = "https://share-loopback.example.test";
const store = await NativeAuthStore.open({ issuer, url: pathToFileURL(path.join(root, "sessions.db")).href });
const identity = (id: string): NativeIdentity => ({
  user: { id, email: `${id}@example.test`, emailVerified: true, firstName: null, lastName: null },
  workosSessionId: `fixture-${id}`, workosSessionExpiresAt: Date.now() + day,
  organizationId: null, grant: { kind: "allowlist-user", userId: id },
});
const first = identity("owner-a");
let browser = first;
const handlers = createNativeHandlers({
  issuer, store, browserIdentity: async () => browser, validateIdentity: async (value) => value,
  authorizeScoped: async () => {},
});
const server = createServer(async (incoming, outgoing) => {
  try {
    const url = incoming.url;
    const method = incoming.method ?? "";
    if (!url?.startsWith("/api/native/v1/") || !["GET", "POST", "PATCH", "DELETE"].includes(method)) {
      outgoing.writeHead(404).end();
      return;
    }
    const parts: Buffer[] = [];
    let size = 0;
    for await (const part of incoming) {
      size += part.length;
      if (size > 512_000) { outgoing.writeHead(413).end(); return; }
      parts.push(part);
    }
    const authorization = incoming.headers.authorization;
    const type = incoming.headers["content-type"];
    const response = await handlers.api(new Request(issuer + url, {
      method,
      headers: {
        ...(authorization && { authorization }), ...(type && { "content-type": type }), "X-Fusion-Hosted-Protocol": "1",
      },
      ...(size && { body: Buffer.concat(parts) }),
    }));
    outgoing.writeHead(response.status, Object.fromEntries(response.headers));
    outgoing.end(Buffer.from(await response.arrayBuffer()));
  } catch {
    outgoing.writeHead(500).end();
  }
});
await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
const address = server.address();
assert.ok(address && typeof address !== "string");
const base = `http://127.0.0.1:${address.port}`;
const native = "/api/native/v1";
const shares = native + "/shares";
const citations = native + "/citations/storage";

function call(pathname: string, method = "GET", bearer?: string, body?: object) {
  return fetch(base + pathname, {
    redirect: "error", method,
    headers: { ...(bearer && { authorization: `Bearer ${bearer}` }), ...(body && { "content-type": "application/json" }) },
    ...(body && { body: JSON.stringify(body) }),
  });
}
async function connect(owner: NativeIdentity, scoped: boolean) {
  browser = owner;
  const verifier = randomOpaque();
  const start = await call(native + "/auth/start", "POST", undefined, {
    protocolVersion: 1, state: randomOpaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256",
    ...(scoped && { scope: "share-v1" }),
  });
  assert.equal(start.status, 200);
  const transaction = await start.json();
  const consent = await handlers.browser(new Request(transaction.authorizationUrl));
  const nonce = /name="nonce" value="([^"]+)"/.exec(await consent.text())?.[1];
  assert.ok(nonce);
  const approved = await handlers.browser(new Request(issuer + "/native/auth/authorize", {
    method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ transactionId: transaction.transactionId, nonce, decision: "allow" }),
  }));
  assert.equal(approved.status, 303);
  const code = new URL(approved.headers.get("location")!).searchParams.get("code");
  const exchanged = await call(native + "/auth/exchange", "POST", undefined, {
    protocolVersion: 1, transactionId: transaction.transactionId, code, codeVerifier: verifier,
  });
  assert.equal(exchanged.status, 200);
  return (await exchanged.json()).accessToken as string;
}
async function bodyAt(request: Promise<Response>, status: number) {
  const response = await request;
  assert.equal(response.status, status);
  return response.json();
}

try {
  for (const route of [shares, citations]) {
    const disabled = await bodyAt(call(route), 404);
    assert.equal(disabled.error.code, "share_disabled");
  }
  const legacy = await connect(first, false);
  process.env.FUSION_SHARE_ENABLED = "true";
  assert.equal((await call(shares, "GET", legacy)).status, 403);
  const a = await connect(first, true);
  const b = await connect(identity("owner-b"), true);
  const handshake = await bodyAt(call(native + "/handshake", "GET", legacy), 200);
  assert.ok(handshake.capabilities.includes("share-v1"));
  for (const [expiration, hours] of [["hour", 1], ["day", 24], ["week", 168], ["month", 720]] as const) {
    const request = {
      confirmation: "CREATE SHARE LINK", threadId: randomUUID(), title: "Reviewed fixture",
      messages: [{ role: "user", text: "Selected fixture message" }], expiration,
    };
    assert.equal((await call(shares, "POST", a, { ...request, confirmation: "" })).status, 400);
    const { share } = await bodyAt(call(shares, "POST", a, request), 201);
    assert.ok(Math.abs(Date.parse(share.expiresAt) - Date.parse(share.createdAt) - hours * 3_600_000) < 1_000);
    assert.match(share.viewerPath, /^\/share\/[A-Za-z0-9_-]{43}$/);
    const snapshot = await readSharedConversation(share.viewerPath.slice("/share/".length));
    assert.deepEqual(snapshot.conversation.messages.map(({ role, text }) => ({ role, text })), request.messages);
    const listed = await bodyAt(call(shares, "GET", a), 200);
    assert.equal(listed.shares.length, 1);
    assert.equal(listed.shares[0].id, share.id);
    assert.deepEqual(await bodyAt(call(shares, "GET", b), 200), { shares: [] });
    assert.equal((await call(shares, "DELETE", b, { id: share.id })).status, 404);
    assert.equal((await call(shares, "DELETE", a, { id: share.id })).status, 204);
    assert.deepEqual(await bodyAt(call(shares, "GET", a), 200), { shares: [] });
  }
  const original = (await bodyAt(call(citations, "GET", a), 200)).storage;
  assert.equal(original.retentionDays, 30);
  assert.ok(original.maxRecords > 0 && original.maxBytes > 0);
  for (const retentionDays of [7, 30, 90]) {
    const changed = await bodyAt(call(citations, "PATCH", a, { retentionDays }), 200);
    assert.equal(changed.storage.retentionDays, retentionDays);
  }
  const addEvidence = () => createArtifactCitationEvidence({
    ownerId: nativeOwnerId(first.user.id), threadId: randomUUID(), workspaceKey: "browser-browser",
    attachments: [], urls: [],
  });
  mock.timers.enable({ apis: ["Date"], now: Date.now() - 91 * day });
  try { await addEvidence(); }
  finally { mock.timers.reset(); }
  const expired = await bodyAt(call(citations, "DELETE", a, { scope: "expired" }), 200);
  assert.equal(expired.removedRecords, 1);
  assert.equal(expired.storage.recordCount, 0);
  await addEvidence();
  const clearedB = await bodyAt(call(citations, "DELETE", b, { scope: "all", confirmation: "DELETE CITATION EVIDENCE" }), 200);
  assert.equal(clearedB.removedRecords, 0);
  assert.equal((await call(citations, "DELETE", a, { scope: "all" })).status, 400);
  const clearedA = await bodyAt(call(citations, "DELETE", a, { scope: "all", confirmation: "DELETE CITATION EVIDENCE" }), 200);
  assert.equal(clearedA.removedRecords, 1);
  assert.equal(clearedA.storage.recordCount, 0);
  console.log("Loopback share/citation isolation, confirmation, expiry and retention checks passed.");
} finally {
  await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  await rm(root, { recursive: true, force: true });
}
