import assert from "node:assert/strict";
import type { UIMessage } from "ai";
// @ts-expect-error Node's strip-types runner requires explicit TypeScript extensions.
import { chatThreadPresentation, threadBelongsToResource, threadCanBeDeletedByResource, titleForPersistedThread, withChatThreadPresentation } from "../src/lib/chat-threads.ts";

const messages: UIMessage[] = [{
  id: "user-message",
  role: "user",
  parts: [{ type: "text", text: "  Build   an nginx deployment for the demo workspace  " }],
}];

assert.equal(
  titleForPersistedThread(messages, "New Thread"),
  "Build an nginx deployment for the demo work…",
  "persisted chat titles come from the first user request",
);
assert.equal(
  titleForPersistedThread(messages, "My durable rename", true),
  "My durable rename",
  "a user rename remains authoritative when the chat is reloaded",
);
assert.equal(threadBelongsToResource(null, "demo"), true);
assert.equal(threadBelongsToResource({ resourceId: "demo" }, "demo"), true);
assert.equal(threadBelongsToResource({ resourceId: "owner" }, "demo"), false);
assert.equal(threadCanBeDeletedByResource(null, "demo"), false);
assert.equal(threadCanBeDeletedByResource({ resourceId: "demo" }, "demo"), true);
assert.equal(threadCanBeDeletedByResource({ resourceId: "owner" }, "demo"), false);

const metadata: Record<string, unknown> = withChatThreadPresentation(
  { fusionBranch: { rootThreadId: "root-thread", parentThreadId: null } },
  { pinned: true, archived: true, renamed: true },
);
assert.deepEqual(chatThreadPresentation(metadata), { pinned: true, archived: true, renamed: true });
assert.deepEqual(
  metadata.fusionBranch,
  { rootThreadId: "root-thread", parentThreadId: null },
  "presentation updates preserve unrelated Mastra thread metadata",
);
assert.deepEqual(
  chatThreadPresentation(withChatThreadPresentation(metadata, { pinned: false })),
  { pinned: false, archived: true, renamed: true },
  "partial presentation updates preserve the other durable settings",
);

console.log("Fusion chat thread regression passed: ownership, durable titles, and presentation metadata");
