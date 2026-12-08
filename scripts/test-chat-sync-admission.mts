import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtemp, rename } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { LibSQLStore } from "@mastra/libsql";
import { MessageList } from "@mastra/core/agent/message-list";
import { handleChatSync } from "../src/lib/native-auth/chat-sync";
import { recallChatHistory } from "../src/lib/chat-history";
import { withChatSyncTransaction, type ChatSyncTransaction } from "../src/lib/chat-sync-store";

const issuer = "https://chat-admission.example.test";
const now = Date.now();
const generation = randomUUID();
const leaseId = randomUUID();
const lease = { capturedAt: now, expiresAt: now + 60_000, cursor: `${generation}:0` };
const store = {
  reconcile: async () => {}, generation: async () => generation, head: async () => 0,
  saveSnapshot: async () => {}, snapshot: async () => lease, snapshotEntries: async () => [],
  receipt: async () => ({ fingerprint: "synthetic", receipt: { httpStatus: 200, result: { results: [] } } }),
  changes: async () => [],
} as unknown as ChatSyncTransaction;

function gate() {
  let enter!: () => void;
  let release!: () => void;
  const entered = new Promise<void>((resolve) => { enter = resolve; });
  const held = new Promise<void>((resolve) => { release = resolve; });
  return { entered, held, enter, release };
}
const held = new Map<string, ReturnType<typeof gate>>();
const invoked: string[] = [];
const transaction: typeof withChatSyncTransaction = async (ownerId, operation) => {
  invoked.push(ownerId);
  const barrier = held.get(ownerId);
  if (barrier && invoked.filter((id) => id === ownerId).length === 1) { barrier.enter(); await barrier.held; }
  if (ownerId === "synthetic-failing-owner") throw new Error("injected transaction failure");
  return operation(store);
};
function call(ownerId: string, query = "?snapshot=1", tx = transaction) {
  return handleChatSync(new Request(issuer + "/api/native/v1/chat-sync" + query), ownerId, issuer, tx, now);
}
async function busy(response: Response) {
  assert.equal(response.status, 503);
  assert.equal(response.headers.get("Retry-After"), "5");
  const body = await response.json();
  assert.equal(body.error.code, "snapshot_busy");
  assert.equal(body.error.retryAfter, 5);
}

const firstGate = gate();
const secondGate = gate();
held.set("synthetic-first-owner", firstGate);
held.set("synthetic-second-owner", secondGate);
const first = call("synthetic-first-owner");
await firstGate.entered;
const second = call("synthetic-second-owner");
await secondGate.entered;
assert.deepEqual(invoked, ["synthetic-first-owner", "synthetic-second-owner"]);

await busy(await call("synthetic-first-owner"));
await busy(await call("synthetic-third-owner"));
assert.deepEqual(invoked, ["synthetic-first-owner", "synthetic-second-owner"], "busy captures never enter a transaction");

const continuation = await call("synthetic-third-owner", `?snapshot=1&pageToken=${leaseId}:0`);
assert.equal(continuation.status, 200, "lease continuation does not consume capture capacity");
assert.equal((await continuation.json()).snapshotId, leaseId);
const receipt = await call("synthetic-third-owner", `?operationId=${now}:${randomUUID()}`);
assert.equal(receipt.status, 200, "receipt lookup does not consume capture capacity");
assert.equal((await call("synthetic-third-owner", "")).status, 200, "feed does not consume capture capacity");

firstGate.release();
assert.equal((await first).status, 200);
held.delete("synthetic-first-owner");
assert.equal((await call("synthetic-third-owner")).status, 200, "a completed capture frees its slot");
assert.equal((await call("synthetic-first-owner")).status, 200, "the completed owner can capture again");
secondGate.release();
assert.equal((await second).status, 200);
held.delete("synthetic-second-owner");

const failureGate = gate();
held.set("synthetic-failing-owner", failureGate);
const failing = call("synthetic-failing-owner");
await failureGate.entered;
await busy(await call("synthetic-failing-owner"));
failureGate.release();
await assert.rejects(failing, /injected transaction failure/);
held.delete("synthetic-failing-owner");
await assert.rejects(call("synthetic-failing-owner"), /injected transaction failure/, "a failed transaction releases its owner admission");

const root = await mkdtemp(path.join(tmpdir(), "fusion-chat-admission-"));
const databaseUrl = pathToFileURL(path.join(root, "fixture.db"));
const client = createClient({ url: databaseUrl.href });
const writerClient = createClient({ url: databaseUrl.href });
const storage = new LibSQLStore({ id: "synthetic-chat-admission", client });
const writerStorage = new LibSQLStore({ id: "synthetic-chat-admission-writer", client: writerClient });
try {
  const memory = await storage.getStore("memory");
  const writerMemory = await writerStorage.getStore("memory");
  assert.ok(memory);
  assert.ok(writerMemory);
  await memory.init();
  await writerMemory.init();
  const realTransaction: typeof withChatSyncTransaction = (ownerId, operation) => withChatSyncTransaction(ownerId, operation, databaseUrl);
  for (const owner of ["synthetic-expired-owner", "synthetic-live-owner"]) {
    await memory.saveThread({ thread: { id: `${owner}-chat`, resourceId: owner, title: "Synthetic chat", createdAt: new Date(now), updatedAt: new Date(now), metadata: {} } });
    assert.equal(Number((await client.execute({ sql: 'SELECT COUNT(*) AS count FROM mastra_threads WHERE "resourceId"=?', args: [owner] })).rows[0].count), 1);
    const response = await call(owner, "?snapshot=1", realTransaction);
    assert.equal(response.status, 200);
    assert.equal(Number((await client.execute({ sql: "SELECT COUNT(*) AS count FROM fusion_chat_sync_current WHERE owner=?", args: [owner] })).rows[0].count), 1, `${owner} is reconciled`);
    assert.equal((await response.json()).entries.length, 1, `${owner} snapshot includes its browser chat`);
  }
  const rowCount = async (table: string, owner: string) => Number((await client.execute({ sql: `SELECT COUNT(*) AS count FROM ${table} WHERE owner=?`, args: [owner] })).rows[0].count);
  assert.equal(await rowCount("fusion_chat_sync_snapshot_rows", "synthetic-expired-owner"), 1);
  assert.equal(await rowCount("fusion_chat_sync_snapshot_rows", "synthetic-live-owner"), 1);
  await client.execute({ sql: "UPDATE fusion_chat_sync_snapshots SET expires_at=? WHERE owner=?", args: [now - 1, "synthetic-expired-owner"] });
  assert.equal((await call("synthetic-empty-owner", "?snapshot=1", realTransaction)).status, 200, "an initially empty owner can capture");
  assert.equal(await rowCount("fusion_chat_sync_snapshots", "synthetic-expired-owner"), 0, "a new capture removes expired leases");
  assert.equal(await rowCount("fusion_chat_sync_snapshot_rows", "synthetic-expired-owner"), 0, "a new capture removes expired snapshot rows");
  assert.equal(await rowCount("fusion_chat_sync_snapshots", "synthetic-live-owner"), 1, "active leases survive cleanup");
  assert.equal(await rowCount("fusion_chat_sync_snapshot_rows", "synthetic-live-owner"), 1);

  const concurrentOwner = "synthetic-concurrent-writer";
  const concurrentChat = "synthetic-concurrent-chat";
  await memory.saveThread({ thread: { id: concurrentChat, resourceId: concurrentOwner, title: "Synthetic concurrent chat", createdAt: new Date(now), updatedAt: new Date(now), metadata: {} } });
  const baseline = await (await call(concurrentOwner, "", realTransaction)).json();
  const capture = call(concurrentOwner, "?snapshot=1", realTransaction);
  const browserWrite = writerMemory.saveMessages({ messages: new MessageList({ threadId: concurrentChat, resourceId: concurrentOwner }).add([{
    id: "synthetic-concurrent-message", role: "user", parts: [{ type: "text", text: "Browser writer survived capture" }],
  }], "input").get.all.db() });
  const [concurrentCapture] = await Promise.all([capture, browserWrite]);
  assert.equal(concurrentCapture.status, 200, "a capture and separate-client browser write both complete");
  const afterWrite = await (await call(concurrentOwner, `?cursor=${encodeURIComponent(baseline.cursor)}`, realTransaction)).json();
  assert.ok(afterWrite.changes.some((change: { entry: { kind: string; messageId?: string; text?: string } }) =>
    change.entry.kind === "message" && change.entry.messageId === "synthetic-concurrent-message" && change.entry.text === "Browser writer survived capture"),
  "the next feed publishes the concurrent browser message");

  const rawOwner = "synthetic-raw-owner";
  const rawChat = "synthetic-raw-chat";
  await memory.saveThread({ thread: { id: rawChat, resourceId: rawOwner, title: "Synthetic raw fixture", createdAt: new Date(now), updatedAt: new Date(now), metadata: {} } });
  const ignoredToolOutput = "x".repeat(5 * 1024 * 1024);
  for (let index = 0; index < 4; index++) {
    const content = { format: 2, parts: [{ type: "text", text: `Portable ${index}` }], metadata: { status: "complete", ...(index < 3 ? { ignoredToolOutput } : {}) } };
    await client.execute({ sql: 'INSERT INTO mastra_messages(id,thread_id,content,role,type,"createdAt","resourceId") VALUES(?,?,?,?,?,?,?)',
      args: [`raw-message-${index}`, rawChat, JSON.stringify(content), "user", "v2", new Date(now + index).toISOString(), rawOwner] });
  }
  const rawResponse = await call(rawOwner, "?snapshot=1&limit=100", realTransaction);
  assert.equal(rawResponse.status, 200, "large ignored raw payloads do not block a small portable snapshot");
  const rawSnapshot = await rawResponse.json();
  assert.deepEqual(rawSnapshot.entries.filter((entry: { kind: string }) => entry.kind === "message")
    .map((entry: { text: string }) => entry.text), ["Portable 0", "Portable 1", "Portable 2", "Portable 3"], "capture resumes after its raw byte boundary");
  const history = await recallChatHistory({ threadId: rawChat, resourceId: rawOwner, perPage: false }, { memory, withReadClient: async (read) => read(client) });
  assert.deepEqual(history.map((message) => message.id), ["raw-message-0", "raw-message-1", "raw-message-2", "raw-message-3"], "browser read-back retains all original rows");
  assert.equal(history[0].content.metadata?.ignoredToolOutput, ignoredToolOutput, "browser read-back retains ignored raw metadata");
} finally {
  await writerStorage.close();
  writerClient.close();
  await storage.close();
  client.close();
  await rename(root, path.join(homedir(), ".Trash", path.basename(root)));
}

console.log("Chat sync admission passed concurrent capture, retry, lease bypass, release and expiry cleanup checks.");
