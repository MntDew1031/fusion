import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { randomUUID } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { LibSQLStore } from "@mastra/libsql";
import { MessageList } from "@mastra/core/agent/message-list";
import { handleChatSync } from "../src/lib/native-auth/chat-sync";
import { nativeErrorResponse } from "../src/lib/native-auth/errors";
import { presentChatHistory, recallChatHistory } from "../src/lib/chat-history";
import { withChatSyncTransaction } from "../src/lib/chat-sync-store";
import { CHAT_SYNC_MAX_MESSAGE_BYTES, CHAT_SYNC_MAX_PAGE_BYTES, CHAT_SYNC_REPLAY_MS, CHAT_SYNC_SNAPSHOT_MS, chatSyncBatch, type ChatSyncChat, type ChatSyncMessage } from "../src/lib/chat-sync-contract";

const require = createRequire(import.meta.url);
const sdkRequire = createRequire(require.resolve("@modelcontextprotocol/sdk/validation/ajv"));
const Ajv = sdkRequire("ajv/dist/2020");
const schema = JSON.parse(await readFile(new URL("../docs/chat-sync-v1.schema.json", import.meta.url), "utf8"));
const fixtures = JSON.parse(await readFile(new URL("../tests/fixtures/chat-sync-v1.json", import.meta.url), "utf8"));
const validator = new Ajv({ strict: false });
validator.addSchema(schema);
function contract(definition: string, value: unknown) {
  const valid = validator.validate({ $ref: `${schema.$id}#/$defs/${definition}` }, value);
  assert.ok(valid, JSON.stringify(validator.errors));
}
for (const [name, value] of Object.entries(fixtures)) {
  const definition = name.startsWith("snapshot") && name.endsWith("Page") ? "snapshotResponse"
    : ["feedGap", "requestLimit"].includes(name) ? "errorResponse" : name;
  contract(definition, value);
}
assert.equal(chatSyncBatch.safeParse(fixtures.batchRequest).success, true);

const root = await mkdtemp(path.join(tmpdir(), "fusion-chat-wire-"));
const client = createClient({ url: pathToFileURL(path.join(root, "fixture.db")).href });
const storage = new LibSQLStore({ id: "chat-wire-fixture", client });
const memory = await storage.getStore("memory");
assert.ok(memory);
await memory.init();
const owner = "synthetic-wire-owner";
const other = "synthetic-wire-other";
const issuer = "https://chat-wire.example.test";
const transaction: typeof withChatSyncTransaction = (id, operation) => withChatSyncTransaction(id, operation, client);
const operationId = (now = Date.now()) => `${now}:${randomUUID()}`;
const batch = (changes: unknown[]) => ({ action: "batch", operationId: operationId(), changes });
const chat = { ...fixtures.chat, updatedAt: fixtures.message.createdAt } as ChatSyncChat;
const message = fixtures.message as ChatSyncMessage;
const create = (entry: ChatSyncChat | ChatSyncMessage, expectedRevision: string | null = null) => ({ kind: "write", expectedRevision, entry });

async function call(query = "", body?: object | string | Uint8Array, id = owner, now = Date.now()) {
  const request = new Request(issuer + "/api/native/v1/chat-sync" + query, {
    method: body === undefined ? "GET" : "POST",
    ...(body !== undefined && { headers: { "content-type": "application/json" }, body: body instanceof Uint8Array ? new Uint8Array(body).buffer : typeof body === "string" ? body : JSON.stringify(body) }),
  });
  let response: Response;
  try { response = await handleChatSync(request, id, issuer, transaction, now); }
  catch (error) { response = nativeErrorResponse(error); }
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.equal(response.headers.get("pragma"), "no-cache");
  return response;
}
async function error(response: Response, status: number, code: string) {
  assert.equal(response.status, status);
  const body = await response.json();
  contract("errorResponse", body);
  assert.equal(body.error.code, code);
  return body.error;
}
async function journalCount() {
  return Number((await client.execute({ sql: "SELECT COUNT(*) AS count FROM fusion_chat_sync_journal WHERE owner=?", args: [owner] })).rows[0].count);
}

try {
  const request = batch([create(chat), create(message)]);
  const bytes = JSON.stringify(request);
  const created = await call("", bytes);
  assert.equal(created.status, 200);
  const result = await created.json();
  contract("batchResponse", result);
  assert.deepEqual(result.results.map((row: { status: string }) => row.status), ["applied", "applied"]);
  const count = await journalCount();
  const legacyCompleted = await (await call("", batch([create({ ...message, status: "completed" })]))).json();
  assert.equal(legacyCompleted.results[0].status, "unchanged", "omitted status and completed retain legacy identity");
  assert.deepEqual(await (await call("", bytes)).json(), result);
  assert.equal(await journalCount(), count, "exact-byte replay does not append events");
  await error(await call("", JSON.stringify(request, null, 2)), 409, "operation_id_conflict");
  const lookup = await call("?operationId=" + encodeURIComponent(request.operationId));
  assert.equal(lookup.status, 200);
  const receipt = await lookup.json();
  contract("operationResponse", receipt);
  assert.deepEqual(receipt.result, result);
  assert.ok(!JSON.stringify(receipt).includes(message.text), "durable receipts contain no transcript copy");
  await error(await call("?operationId=" + encodeURIComponent(request.operationId), undefined, other), 404, "operation_not_found");

  const initialFeed = await (await call()).json();
  contract("feedResponse", initialFeed);
  assert.deepEqual(initialFeed.changes.map((row: { sequence: number }) => row.sequence), [1, 2]);
  const first = await (await call("?snapshot=1&limit=1")).json();
  contract("snapshotResponse", first);
  assert.equal(first.cursor, null);
  assert.equal(first.hasMore, true);
  const renamed = await call("", batch([create({ ...chat, title: "After capture" }, result.results[0].revision)]));
  assert.equal(renamed.status, 200);
  const renameResult = await renamed.json();
  const last = await (await call("?snapshot=1&pageToken=" + encodeURIComponent(first.nextPageToken))).json();
  contract("snapshotResponse", last);
  assert.equal(last.snapshotId, first.snapshotId);
  assert.deepEqual([...first.entries, ...last.entries].map((entry: { kind: string; title?: string; text?: string }) => entry.kind === "chat" ? entry.title : entry.text), [chat.title, message.text]);
  assert.equal(last.cursor, initialFeed.cursor, "the lease cursor stays at capture time");
  const afterCapture = await (await call("?cursor=" + encodeURIComponent(last.cursor))).json();
  assert.equal(afterCapture.changes.length, 1);
  assert.equal(afterCapture.changes[0].entry.title, "After capture");
  await error(await call("?snapshot=1&pageToken=" + encodeURIComponent(first.nextPageToken), undefined, other), 409, "snapshot_invalid");
  await error(await call("?snapshot=1&pageToken=" + encodeURIComponent(first.nextPageToken), undefined, owner, first.expiresAt), 409, "snapshot_invalid");
  await call("?snapshot=1");
  await error(await call("?snapshot=1&pageToken=" + encodeURIComponent(first.nextPageToken)), 409, "snapshot_invalid");
  assert.equal(first.expiresAt - first.capturedAt, CHAT_SYNC_SNAPSHOT_MS);

  const foreignChat = { ...chat, chatId: "other-chat", title: "Other owner private fixture" };
  assert.equal((await call("", batch([create(foreignChat)]), other)).status, 200);
  const newChat = { ...chat, chatId: "second-chat" };
  assert.equal((await call("", batch([create(newChat)]))).status, 200);
  const interleaved = await call("?cursor=" + encodeURIComponent(afterCapture.cursor));
  assert.equal(interleaved.status, 200, "other-owner events cannot create apparent feed gaps");
  const interleavedBody = await interleaved.json();
  assert.equal(interleavedBody.changes.length, 1);
  assert.equal(interleavedBody.changes[0].entry.chatId, newChat.chatId);
  assert.ok(!JSON.stringify(interleavedBody).includes(foreignChat.title));
  const crossOwner = await call("", batch([create({ ...foreignChat, title: "Forbidden overwrite" })]));
  const crossOwnerBody = await crossOwner.json();
  assert.equal(crossOwner.status, 409);
  assert.equal(crossOwnerBody.results[0].code, "chat_unavailable");
  assert.equal(crossOwnerBody.results[0].currentRevision, undefined);
  assert.ok(!JSON.stringify(crossOwnerBody).includes(foreignChat.title));
  const otherFeed = await (await call("", undefined, other)).json();
  await error(await call("?cursor=" + encodeURIComponent(otherFeed.cursor)), 409, "cursor_invalid");
  await error(await call("?cursor=invalid"), 409, "cursor_invalid");
  await error(await call("?cursor=" + initialFeed.cursor.split(":")[0] + ":999999"), 409, "cursor_invalid");

  const conflictRequest = batch([create({ ...chat, title: "Stale writer" }, "f".repeat(64))]);
  const conflict = await call("", conflictRequest);
  assert.equal(conflict.status, 409);
  const conflictResult = await conflict.json();
  contract("batchResponse", conflictResult);
  assert.equal((await call("", conflictRequest)).status, 409, "completed conflict status replays exactly");
  const mixed = await call("", batch([...conflictRequest.changes, create({ ...chat, chatId: "third-chat" })]));
  assert.equal(mixed.status, 200);
  assert.deepEqual((await mixed.json()).results.map((row: { status: string }) => row.status), ["conflict", "applied"]);
  const deletion = await call("", batch([{ kind: "delete", chatId: chat.chatId, expectedRevision: renameResult.results[0].revision }]));
  assert.equal(deletion.status, 200);
  const deleted = await (await call("?snapshot=1")).json();
  assert.ok(deleted.entries.some((entry: { kind: string; chatId: string }) => entry.kind === "tombstone" && entry.chatId === chat.chatId));
  assert.ok(!deleted.entries.some((entry: { kind: string; chatId: string }) => entry.kind === "message" && entry.chatId === chat.chatId));

  await error(await call("", " ".repeat(CHAT_SYNC_MAX_PAGE_BYTES + 1)), 413, "request_limit");
  await error(await call("", batch([create({ ...message, text: "x".repeat(CHAT_SYNC_MAX_MESSAGE_BYTES) })])), 413, "message_limit");
  await error(await call("", new Uint8Array([0x7b, 0xff, 0x7d])), 400, "invalid_request");
  for (const entry of [
    { ...message, attachmentDetailsUnavailable: false } as unknown as ChatSyncMessage,
    { ...message, rawReasoning: "PRIVATE_RAW_REASONING" },
    { ...message, attachments: [{ fileName: "/private/fixture.txt", size: 12 }] },
    { ...message, attachments: [{ fileName: "ok.txt", size: 12, path: "/private/fixture.txt" }] },
    { ...message, citations: [{ label: "private", url: "file:///private/fixture.txt" }] },
    { ...message, citations: [{ label: "credential", url: "https://user:password@example.test/path" }] },
    { ...message, citations: [{ label: "token", url: "https://example.test/path?token=PRIVATE_QUERY" }] },
  ]) {
    const refused = await call("", batch([create(entry)]));
    const detail = await error(refused, 400, "invalid_request");
    assert.ok(!JSON.stringify(detail).includes("PRIVATE_"));
  }
  for (const query of ["?limit=0", "?limit=101", "?limit=1&limit=2", "?snapshot=1&cursor=x", "?ownerId=foreign"]) {
    await error(await call(query), 400, "invalid_request");
  }
  await error(await call("?limit=1", batch([create(chat)])), 400, "invalid_request");
  const now = Date.now();
  const expired = { ...request, operationId: operationId(now - CHAT_SYNC_REPLAY_MS) };
  await error(await call("", expired, owner, now), 410, "operation_expired");
  await error(await call("?operationId=" + encodeURIComponent(expired.operationId), undefined, owner, now), 410, "operation_expired");
  await error(await call("", { ...request, operationId: operationId(now + 300_001) }, owner, now), 410, "operation_expired");

  const largeOwner = "synthetic-large-owner";
  const largeChat = { ...chat, chatId: "large-page-chat" };
  assert.equal((await call("", batch([create(largeChat)]), largeOwner)).status, 200);
  for (let index = 0; index < 4; index++) {
    const entry = { ...message, chatId: largeChat.chatId, messageId: `large-message-${index}`, text: "" };
    entry.text = "x".repeat(CHAT_SYNC_MAX_MESSAGE_BYTES - Buffer.byteLength(JSON.stringify(entry)));
    assert.equal(Buffer.byteLength(JSON.stringify(entry)), CHAT_SYNC_MAX_MESSAGE_BYTES);
    assert.equal((await call("", batch([create(entry)]), largeOwner)).status, 200, "a complete message at the byte ceiling is accepted");
  }
  for (const query of ["?limit=100", "?snapshot=1&limit=100"]) {
    const response = await call(query, undefined, largeOwner);
    assert.equal(response.status, 200);
    const body = await response.text();
    assert.ok(Buffer.byteLength(body) <= CHAT_SYNC_MAX_PAGE_BYTES);
    const page = JSON.parse(body);
    assert.equal(page.hasMore, true, "byte-limited pages advertise omitted rows");
    if (query.includes("snapshot")) {
      contract("snapshotResponse", page);
      const final = await (await call("?snapshot=1&pageToken=" + encodeURIComponent(page.nextPageToken), undefined, largeOwner)).json();
      assert.equal(page.entries.length + final.entries.length, 5);
      assert.equal(final.hasMore, false);
    } else {
      contract("feedResponse", page);
      const final = await (await call("?cursor=" + encodeURIComponent(page.cursor), undefined, largeOwner)).json();
      assert.equal(page.changes.length + final.changes.length, 5);
      assert.equal(final.hasMore, false);
    }
  }

  await memory.saveThread({ thread: { id: "web-projection", resourceId: owner, title: "Safe browser title", createdAt: new Date(), updatedAt: new Date(), metadata: { privateFixture: "PRIVATE_BROWSER_METADATA" } } });
  await memory.saveMessages({ messages: new MessageList({ threadId: "web-projection", resourceId: owner }).add([{
    id: "web-projection-message", role: "assistant", parts: [
      { type: "text", text: "Safe browser text" },
      { type: "reasoning", text: "PRIVATE_BROWSER_REASONING" },
      { type: "text", text: "[Fusion attachment: /private/PRIVATE_ATTACHMENT_PATH]" },
    ],
  }], "input").get.all.db() });
  const projection = await (await call()).text();
  assert.ok(projection.includes("Safe browser text"));
  assert.ok(!projection.includes("PRIVATE_"), "browser projection excludes raw reasoning, attachment paths and unrelated metadata");

  const statusOwner = "synthetic-status-owner";
  const statusChat = { ...chat, chatId: "status-chat" };
  assert.equal((await call("", batch([create(statusChat)]), statusOwner)).status, 200);
  for (const status of ["completed", "failed", "partial"] as const) {
    const entry = { ...message, chatId: statusChat.chatId, messageId: `status-${status}`, role: "assistant" as const, attachmentDetailsUnavailable: true as const, status };
    assert.equal((await call("", batch([create(entry)]), statusOwner)).status, 200);
    const page = await (await call("?snapshot=1", undefined, statusOwner)).json();
    contract("snapshotResponse", page);
    assert.deepEqual(page.entries.find((row: ChatSyncMessage) => row.messageId === entry.messageId), entry);
    const history = await recallChatHistory({ threadId: statusChat.chatId, resourceId: statusOwner, perPage: false }, { memory, withReadClient: async (read) => read(client) });
    const presented = presentChatHistory(history).find((row) => row.id === entry.messageId)!;
    assert.ok(JSON.stringify(presented.parts).includes("Attachment details unavailable"));
    assert.ok(JSON.stringify(presented.parts).includes(entry.reasoningSummary!), "terminal status cannot suppress portable summaries");
    const stored = await client.execute({ sql: "SELECT content FROM mastra_messages WHERE id=?", args: [entry.messageId] });
    assert.equal(JSON.parse(String(stored.rows[0].content)).metadata.status, status === "failed" ? "error" : status === "partial" ? "cancelled" : "complete");
  }
  await error(await call("", batch([create({ ...message, chatId: statusChat.chatId, messageId: "status-streaming", status: "streaming" } as unknown as ChatSyncMessage)]), statusOwner), 400, "invalid_request");

  await client.execute({ sql: "DELETE FROM fusion_chat_sync_journal WHERE owner=? AND sequence=2", args: [owner] });
  const gap = await error(await call(), 409, "feed_gap");
  assert.equal(gap.recovery, "full_resync");
  const recovery = await (await call("?snapshot=1")).json();
  contract("snapshotResponse", recovery);
  assert.equal(recovery.hasMore, false);
  assert.ok(recovery.entries.some((entry: { kind: string }) => entry.kind === "tombstone"));
  assert.equal((await call("?cursor=" + encodeURIComponent(recovery.cursor))).status, 200);

  console.log("Chat sync wire passed JSON Schema fixtures, real libSQL batches/replay, owner isolation, limits, strict privacy fields, contiguous feeds, leased snapshots and full resync.");
} finally {
  await storage.close();
  client.close();
  await rm(root, { recursive: true, force: true });
}
