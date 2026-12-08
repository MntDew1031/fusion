import assert from "node:assert/strict";
import { seedChatSyncFixture } from "./chat-sync-synthetic-fixture";
import { randomUUID } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { LibSQLStore } from "@mastra/libsql";
import { handleChatSync } from "../src/lib/native-auth/chat-sync";
import { withChatSyncTransaction } from "../src/lib/chat-sync-store";
import { CHAT_SYNC_MAX_TITLE_BYTES, CHAT_SYNC_MAX_MESSAGE_BYTES, CHAT_SYNC_MAX_CHATS, CHAT_SYNC_MAX_MESSAGES, CHAT_SYNC_MAX_OWNER_BYTES, CHAT_SYNC_MAX_PAGE_BYTES, type ChatSyncChat, type ChatSyncMessage, type ChatSyncEntry } from "../src/lib/chat-sync-contract";

const specification = await readFile(new URL("../docs/chat-sync-v1.md", import.meta.url), "utf8");
const documented = (key: string) => Number(specification.match(new RegExp(`\\| ${key} \\| (\\d+) \\|`))?.[1]);
assert.equal(CHAT_SYNC_MAX_TITLE_BYTES, documented("maxTitleBytes"));
assert.equal(CHAT_SYNC_MAX_MESSAGE_BYTES, documented("maxMessageBytes"));
assert.equal(CHAT_SYNC_MAX_CHATS, documented("maxChats"));
assert.equal(CHAT_SYNC_MAX_MESSAGES, documented("maxMessages"));
assert.equal(CHAT_SYNC_MAX_OWNER_BYTES, documented("maxOwnerBytes"));
const root = await mkdtemp(path.join(tmpdir(), "fusion-chat-scale-"));
const client = createClient({ url: pathToFileURL(path.join(root, "fixture.db")).href });
const storage = new LibSQLStore({ id: "chat-scale-fixture", client });
const memory = await storage.getStore("memory");
assert.ok(memory);
await memory.init();
const owner = "synthetic-scale-owner";
const issuer = "https://chat-scale.example.test";
const now = 1_800_000_000_000;
const transaction: typeof withChatSyncTransaction = (id, operation) => withChatSyncTransaction(id, operation, client);
const bytes = (entry: unknown) => Buffer.byteLength(JSON.stringify(entry));
const chat = (id: string): ChatSyncChat => ({ kind: "chat", chatId: id, revision: "0".repeat(64), title: "Synthetic bounded owner", createdAt: now, updatedAt: now, pinned: false, archived: false });
const message = (id: string, chatId: string): ChatSyncMessage => ({ kind: "message", messageId: id, chatId, createdAt: now, role: "user", text: "" });
const regression = process.argv.includes("--regression-101");
const chats = Array.from({ length: regression ? 101 : CHAT_SYNC_MAX_CHATS }, (_, index) => chat(`scale-chat-${String(index).padStart(4, "0")}`));
const messageAt = (index: number) => message(`scale-message-${String(index).padStart(6, "0")}`, chats[index % chats.length].chatId);
const baseBytes = chats.reduce((sum, entry) => sum + bytes(entry), 0) + (regression ? 0 : Array.from({ length: CHAT_SYNC_MAX_MESSAGES }, (_, index) => bytes(messageAt(index))).reduce((a, b) => a + b, 0));
const padding = CHAT_SYNC_MAX_OWNER_BYTES - baseBytes;
const expectedMessage = (index: number) => ({ ...messageAt(index), text: "x".repeat(Math.floor(padding / CHAT_SYNC_MAX_MESSAGES) + (index < padding % CHAT_SYNC_MAX_MESSAGES ? 1 : 0)) });
const seed = (id: string, threads: ChatSyncChat[], count: number, rowAt = expectedMessage) => seedChatSyncFixture(client, id, threads, count, rowAt);
async function call(query = "", body?: unknown, id = owner) {
  return handleChatSync(new Request(issuer + "/api/native/v1/chat-sync" + query, { method: body ? "POST" : "GET", ...(body ? { headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {}) }), id, issuer, transaction);
}
const operation = (entry: ChatSyncChat | ChatSyncMessage, expectedRevision: string | null = null) => ({ action: "batch", operationId: `${Date.now()}:${randomUUID()}`, changes: [{ kind: "write", expectedRevision, entry }] });
async function rejected(response: Response) {
  assert.equal(response.status, 413);
  const { error } = await response.json();
  assert.equal(error.code, "owner_limit");
  assert.deepEqual(error.limits, { chats: CHAT_SYNC_MAX_CHATS, messages: CHAT_SYNC_MAX_MESSAGES, bytes: CHAT_SYNC_MAX_OWNER_BYTES });
  assert.ok(Number.isInteger(error.actual.chats) && Number.isInteger(error.actual.messages));
  assert.ok(error.actual.chats > CHAT_SYNC_MAX_CHATS || error.actual.messages > CHAT_SYNC_MAX_MESSAGES || error.actual.bytes > CHAT_SYNC_MAX_OWNER_BYTES);
  return error;

}
try {
  if (regression) {
    await seed(owner, chats, 0);
    let token: string | null = null;
    let count = 0;
    do {
      const response = await call("?snapshot=1&limit=100" + (token ? "&pageToken=" + encodeURIComponent(token) : ""));
      assert.equal(response.status, 200, "101 existing browser chats must synchronize");
      const page = await response.json(); count += page.entries.length; token = page.nextPageToken;
    } while (token);
    assert.equal(count, 101);
    console.log(JSON.stringify({ regression: "101 browser chats", status: 200, entries: count }));
    process.exitCode = 0;
  } else {
  const seedStarted = performance.now();
  await seed(owner, chats, CHAT_SYNC_MAX_MESSAGES);
  const seedMs = performance.now() - seedStarted;
  const started = performance.now();
  const seen = new Set<string>();
  const capturedChats: ChatSyncChat[] = [];
  let entryBytes = 0;
  let messageCount = 0;
  let token: string | null = null;
  let cursor: string | null = null;
  let pages = 0;
  let responseBytes = 0;
  let snapshotId: string | undefined;
  do {
    const response = await call("?snapshot=1&limit=100" + (token ? "&pageToken=" + encodeURIComponent(token) : ""));
    assert.equal(response.status, 200);
    const body = await response.text();
    assert.ok(Buffer.byteLength(body) <= CHAT_SYNC_MAX_PAGE_BYTES);
    responseBytes += Buffer.byteLength(body);
    const page = JSON.parse(body);
    snapshotId ??= page.snapshotId;
    assert.equal(page.snapshotId, snapshotId);
    for (const entry of page.entries as ChatSyncEntry[]) {
      const id = entry.kind === "message" ? entry.messageId : entry.chatId;
      assert.ok(!seen.has(id)); seen.add(id);
      entryBytes += bytes(entry);
      if (entry.kind === "message") {
        const index = Number(entry.messageId.slice("scale-message-".length));
        assert.deepEqual(entry, expectedMessage(index));
        messageCount++;
      } else if (entry.kind === "chat") capturedChats.push(entry);
      else assert.fail("unexpected tombstone");
    }
    token = page.nextPageToken;
    cursor = page.cursor;
    assert.equal(Boolean(token), page.hasMore);
    assert.equal(cursor === null, page.hasMore);
    pages++;
  } while (token);
  const snapshotMs = performance.now() - started;
  assert.equal(capturedChats.length, CHAT_SYNC_MAX_CHATS);
  assert.equal(messageCount, CHAT_SYNC_MAX_MESSAGES);
  assert.equal(entryBytes, CHAT_SYNC_MAX_OWNER_BYTES);
  assert.equal(seen.size, CHAT_SYNC_MAX_CHATS + CHAT_SYNC_MAX_MESSAGES);
  assert.ok(cursor);
  const incrementalStarted = performance.now();
  const unchanged = await call("?cursor=" + encodeURIComponent(cursor));
  assert.equal(unchanged.status, 200);
  assert.deepEqual((await unchanged.json()).changes, []);
  const emptyIncrementalMs = performance.now() - incrementalStarted;
  const existing = capturedChats[0];
  const update = operation({ ...existing, title: "Synthetic bounded OWNER" }, existing.revision);
  assert.equal(bytes(update.changes[0].entry), bytes(existing));
  assert.equal((await call("", update)).status, 200);
  const changedStarted = performance.now();
  const changed = await call("?cursor=" + encodeURIComponent(cursor));
  assert.equal(changed.status, 200);
  const changedPage = await changed.json();
  assert.equal(changedPage.changes.length, 1);
  assert.equal(changedPage.changes[0].entry.title, "Synthetic bounded OWNER");
  assert.equal(changedPage.hasMore, false);
  const changedIncrementalMs = performance.now() - changedStarted;
  const qualificationMs = performance.now() - started;
  assert.ok(qualificationMs < 300_000, "snapshot and incrementals must finish within five minutes");
  console.log(JSON.stringify({ progress: "boundary snapshot and incrementals", snapshotMs, emptyIncrementalMs, changedIncrementalMs, qualificationMs, peakRSSBytes: process.resourceUsage().maxRSS * 1024 }));
  for (const request of [operation(chat("one-chat-too-many")), operation(message("one-message-too-many", existing.chatId)), operation({ ...changedPage.changes[0].entry, title: "Synthetic bounded OWNER!" }, changedPage.changes[0].entry.revision)]) {
    const error = await rejected(await call("", request));
    const entry = request.changes[0].entry;
    if (entry.chatId === "one-chat-too-many") assert.deepEqual(error.actual, { chats: CHAT_SYNC_MAX_CHATS + 1, messages: CHAT_SYNC_MAX_MESSAGES });
    else if (entry.kind === "message") assert.deepEqual(error.actual, { chats: CHAT_SYNC_MAX_CHATS, messages: CHAT_SYNC_MAX_MESSAGES + 1 });
    else assert.deepEqual(error.actual, { chats: CHAT_SYNC_MAX_CHATS, messages: CHAT_SYNC_MAX_MESSAGES, bytes: CHAT_SYNC_MAX_OWNER_BYTES + 1 });
    assert.equal((await call("?operationId=" + encodeURIComponent(request.operationId))).status, 404, "rejected owner overflow cannot commit a receipt");
  }
  const headAfterRejected = await (await call("?cursor=" + encodeURIComponent(changedPage.cursor))).json();
  assert.deepEqual(headAfterRejected.changes, [], "rejected writes leave no journal changes");
  const foreign = await call("?snapshot=1", undefined, "synthetic-isolated-owner");
  assert.equal(foreign.status, 200);
  assert.deepEqual((await foreign.json()).entries, []);
  assert.equal((await call("?operationId=" + encodeURIComponent(update.operationId), undefined, "synthetic-isolated-owner")).status, 404);
  // Existing browser data beyond the ceiling must fail without truncation or replacement.
  await client.execute({ sql: 'UPDATE mastra_threads SET title=title||\'!\' WHERE id=?', args: [existing.chatId] });
  for (const query of ["", "?snapshot=1"]) await rejected(await call(query));
  const retained = await client.execute({ sql: "SELECT COUNT(*) AS count,SUM(length(CAST(entry AS BLOB))) AS bytes FROM fusion_chat_sync_snapshot_rows WHERE owner=?", args: [owner] });
  assert.equal(Number(retained.rows[0].count), seen.size);
  assert.equal(Number(retained.rows[0].bytes), CHAT_SYNC_MAX_OWNER_BYTES);
  await client.execute({ sql: "UPDATE fusion_chat_sync_current SET entry=json_set(entry,'$.title',json_extract(entry,'$.title')||'!') WHERE owner=? AND entry_key=?", args: [owner, `chat:${existing.chatId}`] });
  assert.equal((await call("?operationId=" + encodeURIComponent(update.operationId))).status, 200, "legacy owner overflow cannot hide committed receipts");
  assert.equal((await call("", update)).status, 200, "legacy owner overflow cannot change exact replay");
  await rejected(await call("?snapshot=1"));
  const chatOwner = "synthetic-over-chat-count";
  await seed(chatOwner, Array.from({ length: CHAT_SYNC_MAX_CHATS + 1 }, (_, index) => chat(`legacy-chat-${index}`)), 0);
  await rejected(await call("?snapshot=1", undefined, chatOwner));
  const messageOwner = "synthetic-over-message-count";
  await seed(messageOwner, [chat("legacy-message-chat")], CHAT_SYNC_MAX_MESSAGES + 1, (index) => message(`legacy-message-${index}`, "legacy-message-chat"));
  await rejected(await call("?snapshot=1", undefined, messageOwner));
  console.log(JSON.stringify({ envelope: { maxChats: chats.length, maxMessages: messageCount, maxOwnerBytes: CHAT_SYNC_MAX_OWNER_BYTES }, seedMs, snapshot: { pages, entries: seen.size, responseBytes, milliseconds: snapshotMs }, emptyIncrementalMs, changedIncrementalMs, qualificationMs, peakRSSBytes: process.resourceUsage().maxRSS * 1024, assertions: "exact boundary snapshot, complete inventory/text, unchanged and changed incrementals, all three upload ceilings with receipt/journal rollback, all three oversized legacy ceilings, prior snapshot preserved, oversized legacy receipt lookup/replay preserved" }, null, 2));
  }
} finally {
  await storage.close();
  client.close();
  await rm(root, { recursive: true, force: true });
}
