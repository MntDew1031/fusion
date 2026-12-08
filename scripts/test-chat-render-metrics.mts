import assert from "node:assert/strict";
const {
  activeChatRenderMetric,
  beginChatRenderMetric,
  failChatRenderMetric,
  markChatDisplayableCommit,
  markChatFirstByte,
  markChatInputAcknowledged,
  markChatNextPaint,
  markChatResponseHeaders,
  recentChatRenderMetrics,
  resetChatRenderMetricsForTest,
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
} = await import("../src/lib/chat-render-metrics.ts");

resetChatRenderMetricsForTest();

const threadId = "fusion-metric-thread";
const metricId = beginChatRenderMetric(threadId);
markChatInputAcknowledged(threadId);
markChatResponseHeaders(threadId);
markChatFirstByte(threadId);
assert.equal(markChatDisplayableCommit(threadId), true);
assert.equal(markChatDisplayableCommit(threadId), false, "the first displayable commit must remain stable");
markChatNextPaint(threadId);

assert.equal(activeChatRenderMetric(threadId), null);
const painted = recentChatRenderMetrics().at(-1);
assert.ok(painted);
assert.equal(painted.id, metricId);
assert.equal(painted.threadId, threadId);
assert.equal(painted.outcome, "painted");
assert.ok(painted.acknowledgedAt !== null && painted.acknowledgedAt >= painted.submittedAt);
assert.ok(painted.responseHeadersAt !== null && painted.responseHeadersAt >= painted.submittedAt);
assert.ok(painted.firstByteAt !== null && painted.firstByteAt >= painted.responseHeadersAt);
assert.ok(painted.displayableCommitAt !== null && painted.displayableCommitAt >= painted.submittedAt);
assert.ok(painted.nextPaintAt !== null && painted.nextPaintAt >= painted.displayableCommitAt);
assert.deepEqual(
  Object.keys(painted).sort(),
  ["acknowledgedAt", "displayableCommitAt", "firstByteAt", "id", "nextPaintAt", "outcome", "responseHeadersAt", "submittedAt", "threadId"].sort(),
  "metrics must never capture prompt, file, model-output, or provider content",
);

beginChatRenderMetric("fusion-failed-thread");
failChatRenderMetric("fusion-failed-thread");
assert.equal(recentChatRenderMetrics().at(-1)?.outcome, "failed");

console.log("Fusion content-free chat render metrics regression passed.");
