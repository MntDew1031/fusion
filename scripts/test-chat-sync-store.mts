import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import assert from "node:assert/strict";
import { createClient } from "@libsql/client";
import { LibSQLStore } from "@mastra/libsql";
import { MessageList } from "@mastra/core/agent/message-list";
import { withChatSyncTransaction, ChatSyncStoreError, chatSyncDeleted, deleteSyncedChat, undoSyncedChat, patchSyncedChatPresentation } from "@/lib/chat-sync-store";
import { presentChatHistory, recallChatHistory } from "@/lib/chat-history";
import { serverChatInputMessages } from "@/lib/chat-persistence";
import { withChatThreadPresentation } from "@/lib/chat-threads";
import type { ChatSyncEntry, ChatSyncChat, ChatSyncMessage } from "@/lib/chat-sync-contract";

const directory = mkdtempSync(join(tmpdir(), "fusion-chat-sync-store-"));
const client = createClient({ url: pathToFileURL(join(directory, "fixture.db")).href });
const storage = new LibSQLStore({ id: "synthetic-chat-sync", client });
const memory = await storage.getStore("memory");
assert.ok(memory);
await memory.init();
const owner = "synthetic-owner";
const now = Date.parse("2026-11-21T12:00:00.000Z");
const tx = <T,>(work: Parameters<typeof withChatSyncTransaction<T>>[1]) => withChatSyncTransaction(owner, work, client);
const baseChat: ChatSyncChat = { kind: "chat", chatId: "native-chat", revision: "0".repeat(64), title: "Native fixture", createdAt: now, updatedAt: now, pinned: false, archived: false };
const message: ChatSyncMessage = { kind: "message", chatId: baseChat.chatId, messageId: "native-message", createdAt: now, role: "user", text: "Synthetic native text", reasoningSummary: "Safe synthetic summary", attachments: [{ fileName: "fixture.txt", size: 123 }], toolSummaries: ["Read fixture"], citations: [{label:"Fixture",url:"https://example.invalid/fixture"}] };
try {
  await memory.saveThread({ thread: { id: "browser-chat", resourceId: owner, title: "Browser fixture", createdAt: new Date(now), updatedAt: new Date(now), metadata: {} } });
  await memory.saveThread({ thread: { id: "other-chat", resourceId: "other-owner", title: "Private fixture", createdAt: new Date(now), updatedAt: new Date(now), metadata: {} } });
  await memory.saveMessages({ messages: new MessageList({ threadId: "browser-chat", resourceId: owner }).add([{
    id: "browser-message", role: "assistant", parts: [{ type: "text", text: "<think>PRIVATE_INLINE_FIXTURE</think>Synthetic browser text" }, { type: "reasoning", text: "PRIVATE_REASONING_FIXTURE" }, { type: "data-fusion-attachment", data: {name:"browser.txt",bytes:10,kind:"text",mediaType:"text/plain"} }, {type:"text",text:"[Fusion attachment: browser.txt] PRIVATE_ATTACHMENT_BYTES"}],
  }], "input").get.all.db() });
  let first: ChatSyncEntry[] = [];
  let initialHead = 0;
  const generation = await tx(async (store) => {
    await store.reconcile();
    first = await store.entries(); initialHead = await store.head();
    await store.saveSnapshot("snapshot-one", { head: initialHead }, Date.now() + 60_000);
    return store.generation();
  });
  assert.equal(first.length, 2);
  assert.ok(first.some((entry) => entry.kind === "message" && entry.text === "Synthetic browser text"));
  assert.ok(!JSON.stringify(first).includes("PRIVATE_REASONING_FIXTURE"));
  assert.ok(!JSON.stringify(first).includes("PRIVATE_INLINE_FIXTURE"));
  assert.ok(!JSON.stringify(first).includes("PRIVATE_ATTACHMENT_BYTES"));
  assert.ok(JSON.stringify(first).includes("browser.txt"));
  assert.ok(!JSON.stringify(first).includes("other-chat"));
  assert.equal(await tx((store) => store.generation()), generation);
  await tx(async (store) => {
    const result = await store.apply({ kind: "write", expectedRevision: null, entry: baseChat }); assert.equal(result.status, "applied");
    assert.equal((await store.apply({ kind: "write", expectedRevision: null, entry: message })).status, "applied");
    await store.recordReceipt("receipt-fixture", "fingerprint", { status: "complete" });
  });
  const nativeHistory = await recallChatHistory({ threadId: baseChat.chatId, resourceId: owner, perPage: false }, { memory, withReadClient: async (read) => read(client) });
  const firstPart = presentChatHistory(nativeHistory)[0].parts[0];
  assert.ok(firstPart.type === "text");
  assert.equal(firstPart.text, message.text);
  assert.ok(JSON.stringify(presentChatHistory(nativeHistory)).includes("Safe synthetic summary"));
  assert.ok(JSON.stringify(presentChatHistory(nativeHistory)).includes("fixture.txt"));
  await tx(async (store) => {
    assert.equal((await store.apply({ kind: "write", expectedRevision: null, entry: message })).status, "unchanged");
    assert.equal((await store.apply({ kind: "write", expectedRevision: null, entry: { ...message, text: "different" } })).code, "message_id_conflict");
    assert.equal((await store.apply({ kind: "write", expectedRevision: null, entry: { ...baseChat, chatId: "other-chat" } })).code, "chat_unavailable");
    assert.deepEqual(await store.receipt("receipt-fixture"), { fingerprint: "fingerprint", receipt: { status: "complete" } });
    assert.equal((await store.snapshotEntries("snapshot-one", 0, 200)).length, 2);
    assert.equal((await store.changes(initialHead, 100)).length, 2);
    const current = await store.current(`chat:${baseChat.chatId}`) as ChatSyncChat;
    assert.equal((await store.apply({ kind: "delete", chatId: baseChat.chatId, expectedRevision: "0".repeat(64) })).code, "revision_conflict");
    assert.equal((await store.apply({ kind: "delete", chatId: baseChat.chatId, expectedRevision: current.revision })).status, "applied");
  });
  const deleted = await memory.getThreadById({ threadId: baseChat.chatId });
  assert.ok(chatSyncDeleted(deleted?.metadata));
  assert.deepEqual(await recallChatHistory({ threadId: baseChat.chatId, resourceId: owner, perPage: false }, { memory, withReadClient: async (read) => read(client) }), []);
  await assert.rejects(memory.updateThread({ id: baseChat.chatId, metadata: { fusionChatSync: {} }, title: "Stale update" }));
  await tx(async (store) => {
    await store.reconcile();
    const current = await store.current(`chat:${baseChat.chatId}`);
    assert.ok(current?.kind === "tombstone");
    assert.equal((await store.apply({ kind: "undo", chatId: baseChat.chatId, expectedRevision: current.revision })).status, "applied");
  });
  assert.equal((await recallChatHistory({ threadId: baseChat.chatId, resourceId: owner, perPage: false }, { memory, withReadClient: async (read) => read(client) })).length, 1);
  await assert.rejects(tx(async (store) => {
    await store.apply({ kind: "write", expectedRevision: null, entry: { ...baseChat, chatId: "rollback-chat" } });
    await store.recordReceipt("rollback-receipt", "fingerprint", { status: "complete" });
    throw new Error("injected failure");
  }));
  assert.equal(await memory.getThreadById({ threadId: "rollback-chat" }), null);
  assert.equal(await tx((store) => store.receipt("rollback-receipt")), null);
  await patchSyncedChatPresentation(owner, "browser-chat", { title: "Browser rename", pinned: true }, client);
  await tx(async (store) => {
    await store.reconcile();
    const changes = await store.changes(initialHead, 100);
    assert.ok(changes.some(({ entry }) => entry.kind === "chat" && entry.title === "Browser rename" && entry.pinned));
    assert.equal((await store.snapshotEntries("snapshot-one", 0, 200)).length, 2);
  });
  // Reproductions: stale browser metadata used to erase native pin/summary; rich
  // presentation became durable text; undo replay sorted IDs instead of source order.
  const staleBrowser = await memory.getThreadById({ threadId: baseChat.chatId });
  await tx(async (store) => {
    const current = await store.current(`chat:${baseChat.chatId}`) as ChatSyncChat;
    await store.apply({ kind: "write", expectedRevision: current.revision, entry: { ...current, pinned: true, summary: { text: "Latest native summary", throughMessageId: message.messageId, createdAt: now } } });
  });
  await assert.rejects(memory.updateThread({ id: baseChat.chatId, title: "Stale browser rename", metadata: withChatThreadPresentation(staleBrowser!.metadata, { renamed: true }) }));
  await assert.rejects(memory.saveThread({ thread: { ...staleBrowser!, title: "Stale replacement" } }));
  await patchSyncedChatPresentation(owner, baseChat.chatId, { title: "Safe browser rename" }, client);
  await tx(async (store) => {
    const current = await store.current(`chat:${baseChat.chatId}`) as ChatSyncChat;
    assert.equal(current.pinned, true); assert.equal(current.summary?.text, "Latest native summary");
    const appended = { ...message, messageId: "a-last-insertion", role: "assistant" as const, text: "Reply", createdAt: Date.now() + 1000 };
    await store.apply({ kind: "write", expectedRevision: null, entry: appended });
    assert.equal((await store.current(`chat:${baseChat.chatId}`) as ChatSyncChat).revision, current.revision, "message-only activity must not invalidate metadata CAS");
    await store.apply({ kind: "delete", chatId: baseChat.chatId, expectedRevision: current.revision });
    const tombstone = await store.current(`chat:${baseChat.chatId}`);
    assert.ok(tombstone?.kind === "tombstone"); const beforeUndo = await store.head();
    await store.apply({ kind: "undo", chatId: baseChat.chatId, expectedRevision: tombstone.revision });
    assert.deepEqual((await store.changes(beforeUndo, 100)).filter(({ entry }) => entry.kind === "message").map(({ entry }) => (entry as ChatSyncMessage).messageId), [message.messageId, appended.messageId]);
  });
  const richRecords = await recallChatHistory({ threadId: baseChat.chatId, resourceId: owner, perPage: false }, { memory, withReadClient: (read) => read(client) });
  const richPresentation = presentChatHistory(richRecords);
  assert.ok(JSON.stringify(richPresentation).includes("Reasoning summary:"));
  const canonicalInputs = serverChatInputMessages(richPresentation, undefined, richRecords);
  assert.ok(!JSON.stringify(canonicalInputs.map(({ parts }) => parts)).includes("Reasoning summary:"));
  await memory.saveMessages({ messages: new MessageList({ threadId: baseChat.chatId, resourceId: owner }).add(canonicalInputs, "input").get.input.db() });
  await tx(async (store) => { await store.reconcile(); assert.equal((await store.apply({ kind: "write", expectedRevision: null, entry: message })).status, "unchanged"); });
  await memory.saveMessages({ messages: new MessageList({ threadId: "browser-chat", resourceId: owner }).add([{
    id: "streaming-message", role: "assistant", parts: [{ type: "text", text: "Incomplete text" }], metadata: { status: "streaming" },
  }], "input").get.all.db() });
  await tx(async (store) => { await store.reconcile(); assert.ok(!(await store.entries()).some((entry) => entry.kind === "message" && entry.messageId === "streaming-message")); });
  await withChatSyncTransaction("other-owner", async (store) => { await store.reconcile(); assert.deepEqual((await store.changes(0, 200)).map((change) => change.sequence), [1]); }, client);
  await tx(async (store) => { assert.ok(!(await store.entries()).some((entry) => entry.chatId === "other-chat")); });
  await client.execute({ sql: "UPDATE fusion_chat_sync_journal SET recorded_at=0 WHERE owner=?", args: [owner] });
  await tx(async (store) => { await store.reconcile(); await assert.rejects(store.changes(0, 100), (error) => error instanceof ChatSyncStoreError && error.code === "feed_gap"); });
  const undoOwner = "synthetic-browser-undo";
  const undoChat = { ...baseChat, chatId: "browser-undo-chat" };
  const undoMessage = { ...message, chatId: undoChat.chatId, messageId: "browser-undo-message" };
  await withChatSyncTransaction(undoOwner, async (store) => {
    await store.apply({ kind: "write", expectedRevision: null, entry: undoChat });
    await store.apply({ kind: "write", expectedRevision: null, entry: undoMessage });
  }, client);
  const deletedForUndo = await deleteSyncedChat(undoOwner, undoChat.chatId, client);
  assert.ok(deletedForUndo?.revision);
  await assert.rejects(undoSyncedChat("foreign-owner", undoChat.chatId, deletedForUndo.revision, client), (error) => error instanceof ChatSyncStoreError && error.status === 404);
  await assert.rejects(undoSyncedChat(undoOwner, undoChat.chatId, "f".repeat(64), client), (error) => error instanceof ChatSyncStoreError && error.code === "revision_conflict");
  const beforeBrowserUndo = await withChatSyncTransaction(undoOwner, (store) => store.head(), client);
  assert.equal((await undoSyncedChat(undoOwner, undoChat.chatId, deletedForUndo.revision, client)).status, "applied");
  const restoredFeed = await withChatSyncTransaction(undoOwner, (store) => store.changes(beforeBrowserUndo, 100), client);
  assert.deepEqual(restoredFeed.map(({ entry }) => entry.kind), ["chat", "message"]);
  assert.deepEqual(restoredFeed[1].entry, undoMessage);
  await deleteSyncedChat(undoOwner, undoChat.chatId, client);
  await client.batch([
    { sql: "INSERT INTO fusion_chat_sync_thread_writes(thread_id) VALUES(?)", args: [undoChat.chatId] },
    { sql: "UPDATE mastra_threads SET metadata=jsonb_set(metadata,'$.fusionChatSync.deletedAt',?) WHERE id=?", args: [Date.now() - 30 * 24 * 60 * 60 * 1000 - 1, undoChat.chatId] },
    { sql: "DELETE FROM fusion_chat_sync_thread_writes WHERE thread_id=?", args: [undoChat.chatId] },
  ], "write");
  const expiredTombstone = await withChatSyncTransaction(undoOwner, (store) => store.reconcileChat(undoChat.chatId), client);
  assert.ok(expiredTombstone?.kind === "tombstone");
  await assert.rejects(undoSyncedChat(undoOwner, undoChat.chatId, expiredTombstone.revision, client), (error) => error instanceof ChatSyncStoreError && error.code === "undo_expired");
  assert.ok(chatSyncDeleted((await memory.getThreadById({ threadId: undoChat.chatId }))?.metadata));
  console.log("chat-sync synthetic Mastra/store checks passed");
} finally { client.close(); }
