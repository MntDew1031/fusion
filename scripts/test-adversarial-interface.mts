import assert from "node:assert/strict";
import type { AgentRun } from "@mastra/core/agent";
import type { UIMessage } from "ai";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { BrowserFrameStreamDecoder, encodeBrowserFrameStreamPacket } from "../src/lib/browser-frame-stream-protocol.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { parseChatContent } from "../src/lib/chat-content.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectExecutionTimeline } from "../src/lib/chat-execution-timeline.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectChatMessageParts } from "../src/lib/chat-message-parts.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { extractModelPresentation } from "../src/lib/chat-message-safety.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { buildReviewPatch } from "../src/lib/review-patch.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectLineWindow } from "../src/lib/line-window.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { mergeSuspendedApprovals } from "../src/lib/suspended-approval.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { toolOutputPresentation } from "../src/lib/tool-output.ts";

const malformedMarkdown = "## Partial\n\n```ts path=src/app.ts\nconst fusion = true;\n\n| unfinished |";
assert.deepEqual(
  parseChatContent(malformedMarkdown),
  [{ kind: "text", content: malformedMarkdown }],
  "unfinished Markdown must remain byte-for-byte visible instead of disappearing",
);

const giantCodeLines = Array.from({ length: 12_000 }, (_, index) => `export const value${index} = ${index};`);
const giantCode = giantCodeLines.join("\n");
const giantCodeProjection = parseChatContent(`\`\`\`ts path=src/generated.ts\n${giantCode}\n\`\`\``);
assert.equal(giantCodeProjection.length, 1);
assert.deepEqual(giantCodeProjection[0], {
  kind: "code",
  language: "ts",
  filepath: "src/generated.ts",
  content: giantCode,
}, "large code blocks must keep every byte while remaining a single bounded projection");

const beforeDiff = Array.from({ length: 2_000 }, (_, index) => `before-${index}`).join("\n");
const afterDiff = Array.from({ length: 2_000 }, (_, index) => `after-${index}`).join("\n");
const giantDiff = buildReviewPatch("src/giant.ts", beforeDiff, afterDiff, "overwrite");
assert.ok(giantDiff.hunks.length > 0, "an oversized replacement still produces a review decision");
assert.ok(
  giantDiff.hunks.some((hunk) => hunk.lines.length > 160),
  "oversized review data must preserve every line for paging, copy, and the final hunk decision",
);
assert.ok(
  giantDiff.hunks.every((hunk) => projectLineWindow(hunk.lines).items.length <= 160),
  "oversized diff DOM projections must stay within the 160-line window boundary",
);

const giantOutput = toolOutputPresentation({
  exitCode: 1,
  stdout: "o".repeat(80_000),
  stderr: "e".repeat(80_000),
});
assert.equal(giantOutput.channels.length, 2);
for (const channel of giantOutput.channels) {
  assert.equal(channel.truncated, true);
  assert.ok(channel.content.length < 33_000, "tool output channels stay within their UI render budget");
  assert.match(channel.content, /output truncated by Fusion$/);
}

const duplicateToolParts = [
  { type: "tool-readEditor", toolCallId: "duplicate-tool-1", state: "input-available", input: { path: "src/app.ts" } },
  { type: "text", text: "Checking the file.", state: "done" },
  { type: "tool-readEditor", toolCallId: "duplicate-tool-1", state: "output-available", input: { path: "src/app.ts" }, output: "source" },
] as UIMessage["parts"];
const duplicateProjection = projectChatMessageParts(duplicateToolParts);
assert.equal(
  duplicateProjection.filter(({ part }) => "toolCallId" in part && part.toolCallId === "duplicate-tool-1").length,
  1,
  "replayed tool IDs render exactly one authoritative lifecycle card",
);
assert.equal(duplicateProjection.at(-1)?.part.type, "tool-readEditor");
const latestDuplicatePart = duplicateProjection.at(-1)?.part;
assert.equal(latestDuplicatePart && "state" in latestDuplicatePart ? latestDuplicatePart.state : null, "output-available");

const stoppedTimeline = projectExecutionTimeline(
  { id: "stopped", role: "assistant", parts: [{ type: "text", text: "Partial", state: "streaming" }] },
  { stopped: true },
);
const retryTimeline = projectExecutionTimeline(
  { id: "retry", role: "assistant", parts: [{ type: "text", text: "Retrying", state: "streaming" }] },
  { reconnecting: true, streaming: true },
);
assert.equal(stoppedTimeline.phase, "stopped", "rapid cancellation never masquerades as completion");
assert.equal(stoppedTimeline.events.at(-1)?.kind, "stopped");
assert.equal(retryTimeline.phase, "reconnecting", "a retry remains visibly reconnecting until a new terminal event arrives");
assert.equal(retryTimeline.events.at(-1)?.kind, "reconnect");

const suspendedRun: AgentRun = {
  runId: "33333333-3333-4333-8333-333333333333",
  status: "suspended",
  threadId: "thread-adversarial",
  resourceId: "resource-adversarial",
  suspendedAt: new Date("2026-08-18T12:00:00Z"),
  toolCalls: [{
    toolCallId: "stale-approval-1",
    toolName: "apply-code-change",
    args: { path: "src/app.ts", content: "updated", mode: "overwrite" },
    requiresApproval: true,
  }],
};
const completedApprovalHistory: UIMessage[] = [{
  id: "terminal-tool-result",
  role: "assistant",
  parts: [{
    type: "tool-applyCodeChange",
    toolCallId: "stale-approval-1",
    state: "output-denied",
    input: suspendedRun.toolCalls[0]!.args,
    approval: { id: "33333333-3333-4333-8333-333333333333::stale-approval-1", approved: false },
  }],
}];
assert.deepEqual(
  mergeSuspendedApprovals(completedApprovalHistory, [suspendedRun]),
  completedApprovalHistory,
  "a denied terminal result must beat a stale suspended approval after reconnect",
);

const frameHeader = {
  version: 1 as const,
  revision: 9,
  mimeType: "image/webp",
  width: 1280,
  height: 720,
  source: "screencast" as const,
  capturedAt: 1_786_000_000_000,
  durationMs: 12,
};
const framePayload = new Uint8Array([1, 2, 3, 4, 5, 6]);
const framePacket = encodeBrowserFrameStreamPacket(frameHeader, framePayload);
const interruptedDecoder = new BrowserFrameStreamDecoder();
assert.deepEqual(interruptedDecoder.push(framePacket.slice(0, 11)), [], "an interrupted browser frame remains pending");
interruptedDecoder.reset();
assert.deepEqual(
  interruptedDecoder.push(framePacket),
  [{ header: frameHeader, data: framePayload }],
  "after disconnect/reset the next complete browser frame decodes without stale bytes",
);
const hostileFrame = new Uint8Array([0xff, 0xff, 0xff, 0xff]);
assert.throws(
  () => new BrowserFrameStreamDecoder().push(hostileFrame),
  /Invalid browser frame header length/,
  "hostile frame lengths are rejected before allocation",
);

const protocolLeak = extractModelPresentation(`I will inspect it.\n<tool_call>\n{"name":"mcp_browser_browser_snapshot","arguments":{}}\n</tool_call>\nVisible answer.`);
assert.equal(protocolLeak.visibleText, "I will inspect it.\n\nVisible answer.");
assert.equal(protocolLeak.protocolRequests.length, 1);
assert.equal(protocolLeak.protocolRequests[0]?.toolName, "mcp_browser_browser_snapshot");
const documentationExample = `\`\`\`xml\n<tool_call>{"name":"exampleOnly","arguments":{}}</tool_call>\n\`\`\``;
assert.equal(
  extractModelPresentation(documentationExample).visibleText,
  documentationExample,
  "unknown protocol examples in documentation stay visible and cannot execute",
);

console.log("Fusion adversarial interface fixture passed: malformed/giant content, stop-retry, stale approval, replay, disconnect, and protocol safety.");
