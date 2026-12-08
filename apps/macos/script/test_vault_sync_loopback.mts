import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { mkdtemp, readFile, rename, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { challengeFor, randomOpaque } from "../../../src/lib/native-auth/crypto";
import type { NativeIdentity } from "../../../src/lib/native-auth/contracts";
import { createNativeHandlers } from "../../../src/lib/native-auth/handlers";
import { NativeAuthStore } from "../../../src/lib/native-auth/store";
import { vaultJournalRoot } from "../../../src/lib/memory-vault-journal";
import { VAULT_SYNC_CAPABILITY } from "../../../src/lib/vault-sync-feature";

// Disposable socket boundary around the existing server handler.
const root = await mkdtemp(path.join(tmpdir(), "fusion-vault-loopback-"));
const vaultRoot = path.join(root, "vault");
process.env.FUSION_MEMORY_DATA_ROOT = vaultRoot;
process.env.FUSION_CONNECTION_SECRET = "fixture-only-vault-session-secret-32-characters";
delete process.env.FUSION_VAULT_SYNC_ENABLED;
const issuer = "https://vault-loopback.example.test";
const store = await NativeAuthStore.open({ issuer, url: pathToFileURL(path.join(root, "sessions.db")).href });
const route = "/api/native/v1/vault-sync";
const fixtures = JSON.parse(await readFile(new URL("../../../tests/fixtures/vault-sync-v1.json", import.meta.url), "utf8"));
const identity = (id: string): NativeIdentity => ({
  user: { id, email: `${id}@example.test`, emailVerified: true, firstName: null, lastName: null },
  workosSessionId: `fixture-${id}`, workosSessionExpiresAt: Date.now() + 3_600_000,
  organizationId: null, grant: { kind: "allowlist-user", userId: id },
});
const browser = identity("writer");
const handlers = createNativeHandlers({
  issuer, store, browserIdentity: async () => browser, validateIdentity: async (value) => value,
  authorizeScoped: async () => {},
});
let dropNextVaultWriteResponse = false;
const server = createServer(async (incoming, outgoing) => {
  try {
    const url = incoming.url;
    if (!url?.startsWith("/api/native/v1/") || !["GET", "POST"].includes(incoming.method ?? "")) {
      outgoing.writeHead(404).end();
      return;
    }
    const parts: Buffer[] = [];
    let size = 0;
    for await (const part of incoming) {
      size += part.length;
      if (size > 12_500_000) { outgoing.writeHead(413).end(); return; }
      parts.push(part);
    }
    const authorization = incoming.headers.authorization;
    const type = incoming.headers["content-type"];
    const request = new Request(issuer + url, {
      method: incoming.method,
      headers: { ...(authorization && { authorization }), ...(type && { "content-type": type }) },
      ...(size && { body: Buffer.concat(parts) }),
    });
    const response = await handlers.api(request);
    if (dropNextVaultWriteResponse && url === route && incoming.method === "POST" && response.ok) {
      dropNextVaultWriteResponse = false;
      outgoing.destroy();
      return;
    }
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
function call(pathname: string, bearer?: string, body?: object | string) {
  return fetch(base + pathname, {
    redirect: "error",
    method: body ? "POST" : "GET",
    headers: { ...(bearer && { authorization: `Bearer ${bearer}` }), ...(body && { "content-type": "application/json" }) },
    ...(body && { body: typeof body === "string" ? body : JSON.stringify(body) }),
  });
}
async function connect(scoped: boolean) {
  const verifier = randomOpaque();
  const start = await call("/api/native/v1/auth/start", undefined, {
    protocolVersion: 1, state: randomOpaque(), codeChallenge: challengeFor(verifier), codeChallengeMethod: "S256",
    ...(scoped && { scope: VAULT_SYNC_CAPABILITY }),
  });
  assert.equal(start.status, 200);
  const started = await start.json();
  const consent = await handlers.browser(new Request(started.authorizationUrl));
  assert.equal(consent.status, 200);
  const nonce = /name="nonce" value="([^"]+)"/.exec(await consent.text())?.[1];
  assert.ok(nonce);
  const approved = await handlers.browser(new Request(`${issuer}/native/auth/authorize`, {
    method: "POST", headers: { origin: issuer, "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ transactionId: started.transactionId, nonce, decision: "allow" }),
  }));
  assert.equal(approved.status, 303);
  const code = new URL(approved.headers.get("location")!).searchParams.get("code");
  const exchanged = await call("/api/native/v1/auth/exchange", undefined, {
    protocolVersion: 1, transactionId: started.transactionId, code, codeVerifier: verifier,
  });
  assert.equal(exchanged.status, 200);
  return exchanged.json();
}
const batch = (changes: object[]) => ({ action: "batch", changes });
const operationId = () => `${Date.now()}:${randomUUID()}`;
const receiptURL = (id: string, checkpoint = false) =>
  route + `?operationId=${encodeURIComponent(id)}${checkpoint ? "&checkpoint=1" : ""}`;
const note = (name: string) => `${route}?path=${encodeURIComponent(name)}`;
const hash = (value: string) => createHash("sha256").update(value).digest("hex");
const errorCode = async (response: Response) => (await response.json()).error.code;

try {
  assert.equal((await call(route)).status, 404, "capability-off route is hidden");
  assert.equal((await call("/api/native/v1/auth/start", undefined, {
    protocolVersion: 1, state: randomOpaque(), codeChallenge: challengeFor(randomOpaque()),
    codeChallengeMethod: "S256", scope: VAULT_SYNC_CAPABILITY,
  })).status, 403);
  const legacy = await connect(false);
  assert.ok(!legacy.capabilities.includes(VAULT_SYNC_CAPABILITY));
  process.env.FUSION_VAULT_SYNC_ENABLED = "true";
  assert.equal((await call(route, legacy.accessToken)).status, 403);
  const first = await connect(true);
  const second = await connect(true);
  assert.ok(first.capabilities.includes(VAULT_SYNC_CAPABILITY));
  assert.equal(first.account.ownerId, second.account.ownerId);
  assert.equal((await call(route)).status, 401);
  const a = first.accessToken;
  const b = second.accessToken;

  const file = "shared/loopback.md";
  const created = await call(route, a, batch([{ kind: "write", path: file, expectedRevision: null, content: "base" }]));
  assert.equal(created.status, 200);
  const original = (await created.json()).results[0].revision;
  assert.equal(original, hash("base"));
  const firstPage = await call(route + "?limit=1", b);
  assert.equal(firstPage.status, 200);
  const page = await firstPage.json();
  assert.equal(page.changes[0].path, file);
  assert.equal(page.cursor.split(":")[1], "1");
  const writers = await Promise.all(["writer one", "writer two"].map((content, index) =>
    call(route, index ? b : a, batch([{ kind: "write", path: file, expectedRevision: original, content }]))));
  assert.deepEqual(writers.map((response) => response.status).sort(), [200, 409]);
  const winner = (await (await call(note(file), a)).json()).note;
  assert.ok(["writer one", "writer two"].includes(winner.content));
  const conflict = await writers.find((response) => response.status === 409)!.json();
  assert.equal(conflict.results[0].conflict.currentRevision, winner.revision);
  assert.equal(conflict.results[0].conflict.currentContent, winner.content);
  const staleDelete = await call(route, b, batch([{ kind: "delete", path: file, expectedRevision: original }]));
  assert.equal(staleDelete.status, 409);
  assert.equal((await staleDelete.json()).results[0].conflict.currentRevision, winner.revision);

  const lostId = operationId();
  const lostBytes = JSON.stringify({ ...batch([{ kind: "write", path: file, expectedRevision: winner.revision,
    content: "response lost" }]), operationId: lostId });
  assert.equal(await errorCode(await call(receiptURL(lostId), a)), "operation_not_found");
  dropNextVaultWriteResponse = true;
  await assert.rejects(call(route, a, lostBytes));
  assert.equal(dropNextVaultWriteResponse, false, "socket was dropped only after server commit");
  const receipt = await (await call(receiptURL(lostId), a)).json();
  assert.equal(receipt.status, "completed");
  assert.equal(receipt.httpStatus, 200);
  assert.equal(receipt.result.results[0].revision, hash("response lost"));
  const retry = await call(route, a, lostBytes);
  assert.equal(retry.status, 200);
  assert.deepEqual(await retry.json(), receipt.result);
  assert.equal(await errorCode(await call(route, a, lostBytes + "\n")), "operation_id_conflict");
  assert.equal((await (await call(note(file), b)).json()).note.content, "response lost");
  assert.equal(await errorCode(await call(route + "?cursor=not-a-cursor", a)), "cursor_invalid");
  const latest = await (await call(route, a)).json();
  const head = latest.cursor.split(":")[0];
  assert.equal(await errorCode(await call(route + `?cursor=${head}:999999`, b)), "cursor_invalid");
  const ledger = vaultJournalRoot(path.join(vaultRoot, hash(first.account.ownerId)));
  const event = path.join(ledger, "event-2.json");
  const held = path.join(root, "held-event.json");
  await rename(event, held);
  try {
    const gap = await call(route + `?recovery=snapshot&cursor=${encodeURIComponent(page.cursor)}`, a);
    assert.equal(gap.status, 409);
    const gapBody = await gap.json();
    assert.equal(gapBody.error.code, "feed_gap");
    assert.equal(gapBody.error.recovery, "full_resync");
    const snapshot = await (await call(route + "?snapshot=1&limit=1", a)).json();
    assert.equal(snapshot.notes[0].revision, hash("response lost"));
    assert.equal(snapshot.hasMore, false);
    const follow = await call(route + `?recovery=snapshot&cursor=${encodeURIComponent(snapshot.cursor)}`, a);
    assert.equal(follow.status, 200);
    assert.deepEqual((await follow.json()).changes, []);
  } finally { await rename(held, event); }
  assert.equal((await call(route + `?cursor=${encodeURIComponent(page.cursor)}`, a)).status, 200);

  const review = structuredClone(fixtures.migrationPreviewRequest);
  const migrationFile = review.expectedRevisions[0].path;
  const seeded = await call(route, a, batch([{ kind: "write", path: migrationFile, expectedRevision: null, content: "Hosted draft" }]));
  assert.equal(seeded.status, 200);
  assert.equal((await seeded.json()).results[0].revision, review.expectedRevisions[0].revision);
  const otherSeed = await call(route, b, batch([
    { kind: "write", path: "handoffs/keep/for-review.md", expectedRevision: null, content: "Hosted draft" },
    { kind: "write", path: "shared/migration/same.md", expectedRevision: null, content: "Original archive" },
  ]));
  assert.equal(otherSeed.status, 200);
  const previewResponse = await call(route, a, review);
  assert.equal(previewResponse.status, 200);
  const preview = await previewResponse.json();
  assert.equal(preview.counts.update, 1);
  assert.equal(preview.counts.create, 1);
  assert.equal(preview.counts.conflict, 1);
  assert.equal(preview.counts.unchanged, 1);
  const apply = (planId: string) => ({ ...review, action: "applyMigration", planId,
    selectedPaths: [migrationFile, "workspaces/hosted-project/import/main.md"] });
  const intervening = await call(route, b, batch([{ kind: "write", path: "shared/intervening.md", expectedRevision: null, content: "keep" }]));
  assert.equal(intervening.status, 200);
  assert.equal(await errorCode(await call(route, a, apply(preview.planId))), "migration_conflict");
  const fresh = await (await call(route, a, review)).json();
  const applyId = operationId();
  const applyBytes = JSON.stringify({ ...apply(fresh.planId), operationId: applyId });
  dropNextVaultWriteResponse = true;
  await assert.rejects(call(route, a, applyBytes));
  assert.equal(dropNextVaultWriteResponse, false);
  const applyReceipt = await (await call(receiptURL(applyId), a)).json();
  assert.equal(applyReceipt.httpStatus, 200);
  const checkpoint = await (await call(receiptURL(applyId, true), a)).json();
  assert.equal(checkpoint.checkpointId, applyReceipt.result.checkpointId);
  assert.equal((await (await call(note(migrationFile), b)).json()).note.content, "Mac update");
  const undoBytes = JSON.stringify({ action: "undoMigration", checkpointId: checkpoint.checkpointId, operationId: operationId() });
  const undone = await call(route, b, undoBytes);
  assert.equal(undone.status, 200);
  assert.equal((await undone.json()).undone, true);
  assert.equal((await call(route, b, undoBytes)).status, 200);
  assert.equal(await errorCode(await call(receiptURL(applyId, true), a)), "checkpoint_not_found");
  assert.equal((await (await call(note(migrationFile), a)).json()).note.content, "Hosted draft");
  assert.equal((await call(note("workspaces/hosted-project/import/main.md"), a)).status, 404);
  assert.equal((await (await call(note("shared/intervening.md"), a)).json()).note.content, "keep");
  assert.equal((await call(route + "?archive=1&limit=1", legacy.accessToken)).status, 403);
  const archive = new Map<string, string>();
  let token: string | null = null;
  let snapshot: string | undefined;
  let archiveCursor: string | null = null;
  let pageCount = 0;
  do {
    const pageURL = route + "?archive=1&limit=1" + (token ? "&pageToken=" + encodeURIComponent(token) : "");
    const response = await call(pageURL, a);
    assert.equal(response.status, 200);
    const archivePage = await response.json();
    snapshot ??= archivePage.snapshotId;
    assert.equal(archivePage.snapshotId, snapshot);
    assert.equal(archivePage.hasMore, archivePage.nextPageToken !== null);
    assert.equal(archivePage.cursor === null, archivePage.hasMore);
    for (const document of archivePage.archive.documents) {
      assert.equal(hash(document.content), document.hash);
      assert.ok(!archive.has(document.path));
      archive.set(document.path, document.hash);
    }
    archiveCursor = archivePage.cursor;
    token = archivePage.nextPageToken;
    assert.ok(++pageCount < 100);
  } while (token);
  assert.ok(pageCount > 1);
  assert.equal(archive.get(file), hash("response lost"));
  assert.equal(archive.get(migrationFile), hash("Hosted draft"));
  assert.ok(archiveCursor);
  const afterArchive = await call(route + "?cursor=" + encodeURIComponent(archiveCursor), a);
  assert.equal(afterArchive.status, 200);
  assert.deepEqual((await afterArchive.json()).changes, []);
  const initialSettings = await (await call(route + "?settings=1", a)).json();
  assert.deepEqual(initialSettings, { sourceOfTruth: "mac", preferredResolution: "review_mac" });
  const set = (expectedSourceOfTruth: string, sourceOfTruth: string) =>
    call(route, a, { action: "setSourceOfTruth", expectedSourceOfTruth, sourceOfTruth, operationId: operationId() });
  const hosted = await set("mac", "hosted");
  assert.equal(hosted.status, 200);
  assert.deepEqual(await hosted.json(), { sourceOfTruth: "hosted", preferredResolution: "keep_hosted" });
  assert.equal(await errorCode(await set("mac", "mac")), "authority_conflict");
  console.log("Vault sync loopback passed scoped CAS, typed gap and snapshot recovery, byte-stable lost batch replay, lost apply checkpoint lookup, durable Undo, scoped paged archive and cursor, and owner authority CAS.");
} finally {
  await store.close();
  await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  await rm(root, { recursive: true, force: true });
}
