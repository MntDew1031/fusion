import assert from "node:assert/strict";
import type { UIMessage } from "ai";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { parseChatCitations, parseChatContent } from "../src/lib/chat-content.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectExecutionTimeline } from "../src/lib/chat-execution-timeline.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { chatTranscriptRowSnapshotEqual } from "../src/lib/chat-transcript-memo.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectChatMessageParts } from "../src/lib/chat-message-parts.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { chatMessageMetadataForStreamPart } from "../src/lib/chat-ui-types.ts";

const streamFrames = [
  "## Result\n\nStarting code:\n```ts\nconst fusion",
  "## Result\n\nStarting code:\n```ts\nconst fusion = true;\n",
  "## Result\n\nStarting code:\n```ts path=src/fusion.ts\nconst fusion = true;\n```\n\n| State | Value |\n| --- | --- |\n| Ready | yes |\n\n[Docs](https://example.com)",
] as const;

for (const frame of streamFrames.slice(0, -1)) {
  const projection = parseChatContent(frame);
  assert.equal(projection.length, 1, "an incomplete fence stays visible as text until its close arrives");
  assert.equal(projection[0]?.kind, "text");
  assert.equal(projection[0]?.content, frame, "partial Markdown must not lose streamed bytes");
}

const completedProjection = parseChatContent(streamFrames.at(-1)!);
assert.equal(completedProjection.length, 3);
assert.deepEqual(completedProjection[1], {
  kind: "code",
  language: "ts",
  filepath: "src/fusion.ts",
  content: "const fusion = true;",
});
assert.match(completedProjection[2]?.content ?? "", /\| State \| Value \|/);
assert.match(completedProjection[2]?.content ?? "", /https:\/\/example\.com/);

const progressiveGfmFrames = [
  "## Summary\n\n- first",
  "## Summary\n\n- first\n  - nested `value`",
  "## Summary\n\n- first\n  - nested `value`\n\n> quoted",
  "## Summary\n\n- first\n  - nested `value`\n\n> quoted\n\n| A | B |\n| - | - |",
  "## Summary\n\n- first\n  - nested `value`\n\n> quoted\n\n| A | B |\n| - | - |\n| 1 | 2 |\n\n[Docs](https://example.com)",
] as const;

for (const frame of progressiveGfmFrames) {
  assert.deepEqual(
    parseChatContent(frame),
    [{ kind: "text", content: frame }],
    "progressive GFM tables, lists, quotes, links, and inline code remain byte-stable",
  );
}

const malformedFence = "Before\n```tsx path=src/app.tsx\nexport const App = () => <main>Fusion</main>;\n``";
assert.deepEqual(
  parseChatContent(malformedFence),
  [{ kind: "text", content: malformedFence }],
  "a truncated closing fence must remain visible and byte-stable",
);

const citationId = "cite_abcdefghijklmnopqrstuv";
const fileSourceId = "file_abcdefghijk";
const partialCitation = `See [Memory: shared/preferences/editor.md] and [File: ${citationId}/${fileSourceId}|src/app.tsx#L1-L3`;
assert.deepEqual(parseChatCitations(partialCitation), [
  { kind: "text", content: "See " },
  { kind: "memory-citation", path: "shared/preferences/editor.md" },
  { kind: "text", content: ` and [File: ${citationId}/${fileSourceId}|src/app.tsx#L1-L3` },
]);
assert.deepEqual(parseChatCitations(`${partialCitation}].`), [
  { kind: "text", content: "See " },
  { kind: "memory-citation", path: "shared/preferences/editor.md" },
  { kind: "text", content: " and " },
  { kind: "artifact-citation", citationKind: "file", reference: `${citationId}/${fileSourceId}`, target: "src/app.tsx#L1-L3" },
  { kind: "text", content: "." },
]);

const toolStates = [
  ["input-streaming", "running"],
  ["approval-requested", "approval"],
  ["approval-responded", "running"],
  ["output-available", "complete"],
  ["output-error", "failed"],
] as const;

for (const [state, phase] of toolStates) {
  const part = state === "approval-requested"
    ? { type: "tool-applyCodeChange", toolCallId: "tool-edit-1", state, input: { path: "src/fusion.ts" }, approval: { id: "approval-1" } }
    : state === "output-available"
      ? { type: "tool-applyCodeChange", toolCallId: "tool-edit-1", state, input: { path: "src/fusion.ts" }, output: { applied: true } }
      : state === "output-error"
        ? { type: "tool-applyCodeChange", toolCallId: "tool-edit-1", state, input: { path: "src/fusion.ts" }, errorText: "cancelled" }
        : { type: "tool-applyCodeChange", toolCallId: "tool-edit-1", state, input: { path: "src/fusion.ts" } };
  const message = {
    id: `assistant-${state}`,
    role: "assistant",
    parts: [{ type: "step-start" }, { type: "reasoning", text: "Inspecting", state: "done" }, part],
  } as UIMessage;
  assert.equal(projectExecutionTimeline(message, state === "input-streaming").phase, phase, `${state} must retain one ordered lifecycle phase`);
}

const reconnectReplayParts = [
  { type: "step-start" },
  { type: "tool-readEditor", toolCallId: "tool-replayed-1", state: "input-available", input: { path: "src/app.tsx" } },
  { type: "step-start" },
  { type: "tool-readEditor", toolCallId: "tool-replayed-1", state: "output-available", input: { path: "src/app.tsx" }, output: "source" },
  { type: "text", text: "The file is ready.", state: "done" },
] as UIMessage["parts"];
const reconnectProjection = projectChatMessageParts(reconnectReplayParts);
assert.equal(reconnectProjection.filter(({ part }) => part.type === "tool-readEditor").length, 1, "a replayed tool call renders once");
assert.equal(reconnectProjection.at(-1)?.part.type, "text", "non-tool parts retain their order");
const reconnectTimeline = projectExecutionTimeline({ id: "assistant-replay", role: "assistant", parts: reconnectReplayParts });
assert.equal(reconnectTimeline.toolCount, 1, "a replayed tool call is counted once");
assert.equal(reconnectTimeline.phase, "complete", "the newest tool lifecycle state is authoritative");

const reasoningToolBoundaryParts = [
  { type: "step-start" },
  { type: "reasoning", text: "Inspect", state: "streaming" },
  { type: "tool-readEditor", toolCallId: "tool-boundary-1", state: "input-available", input: { path: "src/app.tsx" } },
  { type: "reasoning", text: "Inspecting the active file", state: "done" },
  { type: "tool-readEditor", toolCallId: "tool-boundary-1", state: "output-available", input: { path: "src/app.tsx" }, output: "source" },
  { type: "text", text: "Ready.", state: "done" },
] as UIMessage["parts"];
const reasoningToolProjection = projectChatMessageParts(reasoningToolBoundaryParts);
assert.deepEqual(
  reasoningToolProjection.map(({ part }) => part.type),
  ["step-start", "reasoning", "reasoning", "tool-readEditor", "text"],
  "reasoning and response order must survive a replayed tool boundary",
);

const stoppedTimeline = projectExecutionTimeline(
  { id: "assistant-stopped", role: "assistant", parts: [{ type: "text", text: "Partial", state: "streaming" }] },
  { stopped: true },
);
assert.equal(stoppedTimeline.phase, "stopped");
assert.equal(stoppedTimeline.events.at(-1)?.kind, "stopped");
assert.deepEqual(
  chatMessageMetadataForStreamPart(
    { type: "abort" },
    {
      startedAt: "2026-08-18T12:00:00.000Z",
      modelId: "fusion-coder",
      executionId: "execution-stopped-1",
      now: () => new Date("2026-08-18T12:00:00.500Z"),
    },
  ),
  {
    createdAt: "2026-08-18T12:00:00.000Z",
    completedAt: "2026-08-18T12:00:00.500Z",
    modelId: "fusion-coder",
    providerKind: undefined,
    status: "cancelled",
    finishReason: undefined,
    executionId: "execution-stopped-1",
    recoveredApprovalCount: undefined,
    tokenMetrics: undefined,
  },
  "cancellation must produce durable presentation metadata rather than a faux completed response",
);

const completedHistory = Array.from({ length: 100 }, (_, index) => ({
  message: { id: `history-${index}` },
  messageIndex: index,
  streaming: false,
  showStreamCursor: true,
  renderDependencies: ["ready"],
}));
const nextHistory = completedHistory.map((row) => ({ ...row, renderDependencies: ["ready"] }));
const changedHead = {
  message: { id: "stream-head", revision: 2 },
  messageIndex: 100,
  streaming: true,
  showStreamCursor: true,
  renderDependencies: ["streaming"],
};
const previousHead = { ...changedHead, message: { id: "stream-head", revision: 1 } };

const completedRowsThatRender = completedHistory.filter((row, index) => !chatTranscriptRowSnapshotEqual(row, nextHistory[index]!)).length;
assert.equal(completedRowsThatRender, 0, "a stream-head delta must rerender zero completed transcript rows");
assert.equal(chatTranscriptRowSnapshotEqual(previousHead, changedHead), false, "the changing stream head remains live");

console.log("Fusion partial-Markdown, tool-transition, cancel, and render-isolation torture fixture passed.");
