import assert from "node:assert/strict";
import { LibSQLStore } from "@mastra/libsql";
import { Memory } from "@mastra/memory";
// @ts-expect-error Node's strip-types runner requires explicit TypeScript extensions.
import { chatThreadPresentation, withChatThreadPresentation } from "../src/lib/chat-threads.ts";

const store = new LibSQLStore({ id: "chat-presentation-test", url: ":memory:" });
await store.init();
const memory = new Memory({ storage: store });

try {
  const threadId = "presentation-contract-thread";
  const resourceId = "presentation-contract-owner";
  const originalMetadata = { fusionBranch: { rootThreadId: threadId, parentThreadId: null } };
  await memory.createThread({ threadId, resourceId, title: "Original title", metadata: originalMetadata });

  const initial = await memory.getThreadById({ threadId });
  assert.ok(initial);
  await memory.updateThread({
    id: initial.id,
    title: "Durable custom title",
    metadata: withChatThreadPresentation(initial.metadata, { pinned: true, archived: true, renamed: true }),
  });

  const reloaded = await memory.getThreadById({ threadId });
  assert.ok(reloaded);
  assert.equal(reloaded.title, "Durable custom title", "renames survive a fresh Mastra read");
  assert.deepEqual(chatThreadPresentation(reloaded.metadata), { pinned: true, archived: true, renamed: true });
  assert.deepEqual(reloaded.metadata?.fusionBranch, originalMetadata.fusionBranch, "branch lineage survives presentation updates");

  await memory.updateThread({
    id: reloaded.id,
    title: reloaded.title ?? "Fusion session",
    metadata: withChatThreadPresentation(reloaded.metadata, { pinned: false, archived: false }),
  });
  const restored = await memory.getThreadById({ threadId });
  assert.ok(restored);
  assert.equal(restored.title, "Durable custom title", "metadata-only updates cannot erase the title");
  assert.deepEqual(chatThreadPresentation(restored.metadata), { pinned: false, archived: false, renamed: true });

  console.log("Fusion chat presentation regression passed: rename, pin, archive, restore, and branch metadata are durable");
} finally {
  await store.close();
}
