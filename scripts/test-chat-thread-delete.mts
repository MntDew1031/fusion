import assert from "node:assert/strict";
import { MessageList } from "@mastra/core/agent/message-list";
import { LibSQLStore } from "@mastra/libsql";
import { Memory } from "@mastra/memory";

const store = new LibSQLStore({ id: "chat-delete-test", url: ":memory:" });
await store.init();
const memory = new Memory({ storage: store });

try {
  const threadId = "delete-contract-thread";
  const resourceId = "delete-contract-owner";
  await memory.createThread({ threadId, resourceId, title: "Disposable chat" });
  const messages = new MessageList({ threadId, resourceId })
    .add([{ id: "delete-contract-message", role: "user", parts: [{ type: "text", text: "Delete this chat." }] }], "input")
    .get.all.db();
  await memory.saveMessages({ messages });

  assert.equal((await memory.recall({ threadId, resourceId, perPage: 100 })).messages.length, 1);
  await memory.deleteThread(threadId);
  assert.equal(await memory.getThreadById({ threadId }), null, "Mastra thread row is deleted");
  await assert.rejects(
    memory.recall({ threadId, resourceId, perPage: 100 }),
    /No thread found/,
    "deleted thread messages are no longer recallable",
  );
  assert.equal((await memory.listThreads({ filter: { resourceId }, page: 0, perPage: 20 })).threads.length, 0, "the server index cannot restore the deleted chat after refresh");
  console.log("Fusion chat deletion regression passed: thread and messages stay deleted after reload indexing");
} finally {
  await store.close();
}
