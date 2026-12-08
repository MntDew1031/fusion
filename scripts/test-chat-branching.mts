import assert from "node:assert/strict";
import { MessageList } from "@mastra/core/agent/message-list";
import { LibSQLStore } from "@mastra/libsql";
import { Memory } from "@mastra/memory";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { branchThreadTitle, chatBranchMessageIds, chatBranchTopology, copyMessagesToBranch, editableMessageParts, previousUserMessage } from "../src/lib/chat-branching.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { shouldDispatchPendingBranchPrompt } from "../src/hooks/use-chat-branch-controller.ts";

const messages = [
  { id: "u1", role: "user" as const },
  { id: "a1", role: "assistant" as const },
  { id: "u2", role: "user" as const },
  { id: "a2", role: "assistant" as const },
];

assert.deepEqual(chatBranchMessageIds(messages, "u2", "before"), ["u1", "a1"]);
assert.deepEqual(chatBranchMessageIds(messages, "u2", "through"), ["u1", "a1", "u2"]);
assert.throws(() => chatBranchMessageIds(messages, "missing", "before"), /no longer available/);
assert.equal(branchThreadTitle("A very useful coding discussion"), "Branch · A very useful coding discussion");
assert.equal(chatBranchTopology(messages), "user:u1\u001fassistant:a1\u001fuser:u2\u001fassistant:a2");
assert.equal(
  chatBranchTopology(messages),
  chatBranchTopology(messages.map((message) => ({ ...message, ignoredStreamText: "changed" }))),
  "streamed content must not invalidate completed transcript rows",
);
assert.notEqual(
  chatBranchTopology(messages),
  chatBranchTopology([messages[0], messages[2], messages[1], messages[3]]),
  "message reordering must invalidate branch-action visibility",
);

const userMessage = {
  id: "u2",
  role: "user" as const,
  parts: [
    { type: "text" as const, text: "Old prompt" },
    { type: "data-fusion-attachment" as const, data: { name: "app.ts", mediaType: "text/plain", bytes: 10, kind: "text" } },
    { type: "text" as const, text: "[Fusion attachment: app.ts]" },
  ],
};
const assistantMessage = { id: "a2", role: "assistant" as const, parts: [{ type: "text" as const, text: "Answer" }] };
const edited = editableMessageParts(userMessage, "New prompt");
assert.equal(edited[0].type, "text");
assert.equal(edited[0].type === "text" ? edited[0].text : "", "New prompt");
assert.equal(edited.length, 3, "attachments and hidden model context remain attached after editing");
assert.equal(previousUserMessage([userMessage, assistantMessage], "a2")?.id, "u2");
assert.equal(shouldDispatchPendingBranchPrompt({
  pendingPrompt: { threadId: "branch-thread", parts: [{ type: "text", text: "Continue" }] },
  threadId: "branch-thread",
  loadingThreadId: null,
  loadState: "empty",
  status: "ready",
}), true, "a newly activated empty branch must dispatch its continuation prompt");
assert.equal(shouldDispatchPendingBranchPrompt({
  pendingPrompt: { threadId: "branch-thread", parts: [{ type: "text", text: "Continue" }] },
  threadId: "source-thread",
  loadingThreadId: null,
  loadState: "ready",
  status: "ready",
}), false, "a continuation prompt must never leak into another thread");

const store = new LibSQLStore({ id: "chat-branch-test", url: ":memory:" });
await store.init();
const memory = new Memory({ storage: store });
try {
  const sourceThreadId = "source-thread";
  const resourceId = "owner";
  await memory.createThread({ threadId: sourceThreadId, resourceId, title: "Source" });
  const stored = new MessageList({ threadId: sourceThreadId, resourceId })
    .add([
      { id: "stored-u1", role: "user", parts: [{ type: "text", text: "First" }] },
      {
        id: "stored-a1",
        role: "assistant",
        parts: [{ type: "text", text: "Second" }],
        metadata: {
          modelId: "fusion-coder",
          providerKind: "litellm",
          status: "complete",
          tokenMetrics: { totalTokens: 42 },
        },
      },
      { id: "stored-u2", role: "user", parts: [{ type: "text", text: "Third" }] },
    ], "input")
    .get.all.db();
  await memory.saveMessages({ messages: stored });
  const branch = await memory.createThread({ threadId: "branch-thread", resourceId, title: "Branch" });
  const recalledSource = await memory.recall({ threadId: sourceThreadId, resourceId, perPage: 100 });
  let index = 0;
  const copied = copyMessagesToBranch(
    recalledSource.messages,
    ["stored-u1", "stored-a1"],
    branch.id,
    resourceId,
    () => `branch-message-${++index}`,
  );
  await memory.saveMessages({ messages: copied });
  assert.equal(branch.resourceId, resourceId);
  assert.equal(copied.length, 2);
  assert.deepEqual(
    (await memory.recall({ threadId: "branch-thread", resourceId, perPage: 100 })).messages.map((message) =>
      message.content.parts.filter((part) => part.type === "text").map((part) => part.text).join("\n"),
    ),
    ["First", "Second"],
  );
  const recalledBranch = await memory.recall({ threadId: "branch-thread", resourceId, perPage: 100 });
  assert.deepEqual(
    recalledBranch.messages[1]?.content.metadata,
    {
      modelId: "fusion-coder",
      providerKind: "litellm",
      status: "complete",
      tokenMetrics: { totalTokens: 42 },
    },
    "branching must retain safe presentation metadata",
  );
  console.log("Fusion durable chat branching regression passed");
} finally {
  await store.close();
}
