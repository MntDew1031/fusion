import assert from "node:assert/strict";
import { after, test } from "node:test";
import { createClient } from "@libsql/client";
import type { MastraDBMessage } from "@mastra/core/agent/message-list";
import { LibSQLStore } from "@mastra/libsql";
import { chatBranchMessageIds, copyMessagesToBranch, editableMessageParts } from "@/lib/chat-branching";
import { presentChatHistory as present, recallChatHistory } from "@/lib/chat-history";
import { sanitizeMessagesForMastra } from "@/lib/chat-message-safety";

const resourceId = "fixture-owner";
const storageTime = "2026-11-12T02:00:04.927Z";
const replyTime = "2026-11-12T02:00:08.780Z";
const clientTime = "2026-11-12T03:00:00.000Z";
const streamTime = "2026-11-12T02:00:04.907Z";
const client = createClient({ url: ":memory:" });
const storage = new LibSQLStore({ id: "fixture", client });
const memory = await storage.getStore("memory");
assert.ok(memory);
await memory.init();
after(() => storage.close());

function record(
  threadId: string,
  id: string,
  role: "user" | "assistant",
  createdAt: string,
  parts: MastraDBMessage["content"]["parts"] = [{ type: "text", text: id }],
  metadata?: Record<string, unknown>,
): MastraDBMessage {
  return { id, role, createdAt: new Date(createdAt), threadId, resourceId, content: { format: 2, parts, metadata } };
}

async function save(threadId: string, messages: MastraDBMessage[]) {
  await memory!.saveThread({ thread: {
    id: threadId, title: "Fixture", resourceId, createdAt: new Date(storageTime), updatedAt: new Date(replyTime),
  } });
  await memory!.saveMessages({ messages });
}

async function read(threadId: string) {
  return recallChatHistory({ threadId, resourceId, perPage: 100 }, {
    memory: memory!,
    withReadClient: (read) => read(client),
  });
}

async function legacyTurn(threadId: string) {
  await save(threadId, [
    record(threadId, `${threadId}-u`, "user", storageTime, undefined, { createdAt: clientTime }),
    record(threadId, `${threadId}-a`, "assistant", replyTime, [
      { type: "reasoning", reasoning: "fixture reasoning", details: [{ type: "text", text: "fixture reasoning" }] },
      { type: "text", text: "fixture answer" },
    ], { createdAt: streamTime }),
  ]);
  // Reproduces the old updateMessages serialization of a Date.
  const oldUpdate = { id: `${threadId}-a`, createdAt: new Date(replyTime) };
  await memory!.updateMessages({ messages: [oldUpdate] });
}

test("equal timestamps preserve the two turns in insertion order", async () => {
  const threadId = "tie";
  await save(threadId, [
    record(threadId, "tie-z", "user", storageTime),
    record(threadId, "tie-b", "assistant", storageTime),
    record(threadId, "tie-c", "user", storageTime),
    record(threadId, "tie-a", "assistant", storageTime),
  ]);
  // A valid database index can change SQLite's ordering of rows that tie.
  await client.execute('DROP INDEX idx_messages_thread_resource_created_at');
  await client.execute('CREATE INDEX "fixture_tie" ON "mastra_messages" (thread_id, "resourceId", "createdAt", id)');
  try {
    const messages = present(await read(threadId));
    assert.deepEqual(messages.map(({ id }) => id), ["tie-z", "tie-b", "tie-c", "tie-a"]);
  } finally {
    await client.execute('DROP INDEX "fixture_tie"');
  }
});

test("legacy skew and a quoted timestamp cannot move the reply before its user", async () => {
  const threadId = "skew";
  await legacyTurn(threadId);
  const messages = present(await read(threadId));
  assert.deepEqual(messages.map(({ role }) => role), ["user", "assistant"]);
  assert.deepEqual(messages.map(({ metadata }) => metadata?.createdAt), [storageTime, replyTime]);
  assert.equal(messages[1].metadata?.startedAt, streamTime);
});

test("stored assistant reasoning survives hydration but is still withheld from later model history", async () => {
  const threadId = "reasoning";
  await legacyTurn(threadId);
  const messages = present(await read(threadId));
  const reply = messages.find(({ role }) => role === "assistant");
  assert.deepEqual(reply?.parts.map(({ type }) => type), ["reasoning", "text"]);
  assert.deepEqual(sanitizeMessagesForMastra(messages).find(({ role }) => role === "assistant")
    ?.parts.map(({ type }) => type), ["text"]);
});

test("branch, edit and resend keeps the copied turn and edited turn in order", async () => {
  const source = "source";
  const destination = "edited";
  await legacyTurn(source);
  await memory!.saveMessages({
    messages: [record(source, "source-next", "user", "2026-11-12T02:00:10.000Z")],
  });
  const originals = await read(source);
  const branchIds = chatBranchMessageIds(present(originals), "source-next", "before");
  let nextId = 0;
  const copies = copyMessagesToBranch(originals, branchIds, destination, resourceId, () => `copy-${++nextId}`);
  await save(destination, copies);
  const nextPrompt = present(originals).find(({ id }) => id === "source-next");
  assert.ok(nextPrompt);
  const [editedText] = editableMessageParts(nextPrompt, "edited fixture prompt");
  assert.equal(editedText.type, "text");
  await memory!.saveMessages({ messages: [
    record(destination, "edited-user", "user", "2026-11-12T02:00:10.000Z", [{ type: "text", text: editedText.text }]),
    record(destination, "edited-reply", "assistant", "2026-11-12T02:00:11.000Z"),
  ] });
  const messages = present(await read(destination));
  assert.deepEqual(messages.map(({ id, role }) => [id, role]), [
    ["copy-1", "user"], ["copy-2", "assistant"], ["edited-user", "user"], ["edited-reply", "assistant"],
  ]);
  assert.deepEqual(messages[2].parts.map((part) => part.type === "text" && part.text), ["edited fixture prompt"]);
});

test("server turn IDs pair overlapping replies and the query filters by owner and thread", async () => {
  const threadId = "overlap";
  const first = { turnId: "003df2a1-c07c-4014-8fac-868c096c6240" };
  const second = { turnId: "13463da8-0cfc-4b62-89fa-c551fd3575a1" };
  await save(threadId, [
    record(threadId, "overlap-u1", "user", storageTime, undefined, first),
    record(threadId, "overlap-u2", "user", storageTime, undefined, second),
    record(threadId, "overlap-a2", "assistant", replyTime, undefined, second),
    record(threadId, "overlap-a1", "assistant", replyTime, undefined, first),
    { ...record(threadId, "other-owner", "assistant", replyTime, undefined, first), resourceId: "other-owner" },
  ]);
  await save("other-thread", [record("other-thread", "other-thread-u", "user", storageTime, undefined, first)]);
  assert.deepEqual(present(await read(threadId)).map(({ id }) => id), ["overlap-u1", "overlap-a1", "overlap-u2", "overlap-a2"]);
});
