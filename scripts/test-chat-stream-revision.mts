import assert from "node:assert/strict";
const {
  chatDisplayRevision,
  uiMessageEventIsDisplayable,
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
} = await import("../src/lib/chat-stream-revision.ts");

const reasoningA = chatDisplayRevision([{ type: "reasoning", state: "streaming", text: "one" }]);
const reasoningB = chatDisplayRevision([{ type: "reasoning", state: "streaming", text: "one two" }]);
assert.notEqual(reasoningA, reasoningB, "reasoning deltas must advance the visible revision");

const textA = chatDisplayRevision([{ type: "text", text: "alpha" }]);
const textB = chatDisplayRevision([{ type: "text", text: "bravo" }]);
assert.notEqual(textA, textB, "same-length visible text changes must advance the revision");

const toolA = chatDisplayRevision([{ type: "tool-shell", state: "input-streaming", toolCallId: "call-1", input: { command: "pwd" } }]);
const toolB = chatDisplayRevision([{ type: "tool-shell", state: "output-available", toolCallId: "call-1", input: { command: "pwd" }, output: "ok" }]);
assert.notEqual(toolA, toolB, "tool lifecycle changes must advance the revision");

assert.equal(uiMessageEventIsDisplayable({ type: "start", messageId: "message-1" }), false);
assert.equal(uiMessageEventIsDisplayable({ type: "message-metadata", messageMetadata: { model: "private" } }), false);
assert.equal(uiMessageEventIsDisplayable({ type: "finish" }), false);
assert.equal(uiMessageEventIsDisplayable({ type: "reasoning-delta", delta: "private" }), true);
assert.equal(uiMessageEventIsDisplayable({ type: "text-delta", delta: "private" }), true);
assert.equal(uiMessageEventIsDisplayable({ type: "tool-output-available", output: "private" }), true);

for (const revision of [reasoningA, reasoningB, textA, textB, toolA, toolB]) {
  assert.doesNotMatch(revision, /one|two|alpha|bravo|pwd|private/, "revision must not retain visible content");
}

console.log("Fusion displayable chat-stream revision regression passed.");
