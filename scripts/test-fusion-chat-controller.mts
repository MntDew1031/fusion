import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { canSubmitFusionChatMessage, fusionChatExecutionRuntime, fusionChatHistoryEndpoint, normalizeFusionChatHistory } from "../src/hooks/use-fusion-chat-controller.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { assistantMessageIdAfterBoundary, consumeDetachedSseStream, recoveredAssistantChunks, recoverableAssistantMessage } from "../src/lib/chat-stream-recovery.ts";

assert.equal(
  fusionChatHistoryEndpoint("thread / one", "user@example.com"),
  "/api/chat?threadId=thread+%2F+one&resourceId=user%40example.com",
  "history endpoint must encode both account-isolation keys",
);

const validHistory = [
  { id: "user-1", role: "user", parts: [{ type: "text", text: "Hello" }] },
  {
    id: "assistant-1",
    role: "assistant",
    parts: [{ type: "text", text: "Hi" }],
    metadata: {
      createdAt: "2026-08-18T18:00:00.000Z",
      completedAt: "2026-08-18T18:00:01.000Z",
      modelId: "fusion-coder",
      providerKind: "litellm",
      status: "complete",
      finishReason: "stop",
      executionId: "execution-1",
      recoveredApprovalCount: 1,
      tokenMetrics: { inputTokens: 8, outputTokens: 5, totalTokens: 13 },
      providerPayload: { apiKey: "must-not-reconnect" },
    },
  },
];

const safeHistory = [
  validHistory[0],
  {
    ...validHistory[1],
    metadata: {
      createdAt: "2026-08-18T18:00:00.000Z",
      completedAt: "2026-08-18T18:00:01.000Z",
      modelId: "fusion-coder",
      providerKind: "litellm",
      status: "complete",
      finishReason: "stop",
      executionId: "execution-1",
      recoveredApprovalCount: 1,
      tokenMetrics: { inputTokens: 8, outputTokens: 5, totalTokens: 13 },
    },
  },
];

assert.deepEqual(
  normalizeFusionChatHistory([
    ...validHistory,
    null,
    { id: "", role: "assistant", parts: [] },
    { id: "bad-role", role: "operator", parts: [] },
    { id: "bad-parts", role: "user", parts: "not-an-array" },
  ]),
  safeHistory,
  "malformed persisted records must not enter the live AI SDK state",
);
assert.deepEqual(normalizeFusionChatHistory({ messages: validHistory }), []);

const reconnectedPrimary = normalizeFusionChatHistory(validHistory);
const reconnectedSecondary = normalizeFusionChatHistory(structuredClone(validHistory));
assert.deepEqual(
  reconnectedPrimary,
  reconnectedSecondary,
  "primary and duplicate chat panes must hydrate the same safe metadata contract",
);
assert.equal(
  JSON.stringify(reconnectedPrimary).includes("must-not-reconnect"),
  false,
  "reconnect hydration must not retain arbitrary provider payloads",
);

assert.equal(canSubmitFusionChatMessage("ready", { text: " ship it " }), true);
assert.equal(canSubmitFusionChatMessage("ready", { text: "   " }), false);
assert.equal(canSubmitFusionChatMessage("streaming", { text: "ship it" }), false);
assert.equal(canSubmitFusionChatMessage("ready", {
  files: [{ type: "file", filename: "plan.md", mediaType: "text/markdown", url: "data:text/markdown,ready" }],
}), true);
assert.equal(canSubmitFusionChatMessage("ready", {
  role: "user",
  parts: [{ type: "text", text: "branch prompt" }],
}), true);

assert.deepEqual(fusionChatExecutionRuntime("streaming", undefined, { reconnecting: false, stopped: false }), {
  streaming: true,
  reconnecting: false,
  stopped: false,
  timedOut: false,
  error: null,
});
assert.equal(fusionChatExecutionRuntime("ready", undefined, { reconnecting: false, stopped: true }).stopped, true);
assert.equal(fusionChatExecutionRuntime("submitted", undefined, { reconnecting: true, stopped: false }).reconnecting, true);
assert.equal(fusionChatExecutionRuntime("error", new Error("Provider timed out"), { reconnecting: false, stopped: false }).timedOut, true);
assert.equal(fusionChatExecutionRuntime("error", new Error("Provider disconnected"), { reconnecting: false, stopped: false }).error, "Provider disconnected");

const recoveryHistory = normalizeFusionChatHistory([
  { id: "assistant-old", role: "assistant", parts: [{ type: "text", text: "Old" }], metadata: { status: "complete", executionId: "old" } },
  { id: "user-current", role: "user", parts: [{ type: "text", text: "Current" }] },
  { id: "assistant-current", role: "assistant", parts: [{ type: "text", text: "Recovered" }], metadata: { status: "complete", modelId: "fusion-coder", executionId: "current" } },
]);
const recovered = recoverableAssistantMessage(recoveryHistory, {
  lastUserMessageId: "user-current",
  lastAssistantMessageId: "assistant-current",
  executionId: "current",
});
assert.equal(recovered?.id, "assistant-current");
assert.equal(recoverableAssistantMessage(recoveryHistory, { lastUserMessageId: "missing-user" }), null);
assert.equal(recoverableAssistantMessage(recoveryHistory, {
  lastUserMessageId: "user-current",
  executionId: "not-durable-yet",
}), null);
const roleGroupedRecoveryHistory = normalizeFusionChatHistory([
  { id: "assistant-grouped", role: "assistant", parts: [{ type: "text", text: "Recovered from grouped recall" }], metadata: { status: "complete", executionId: "grouped-execution" } },
  { id: "user-grouped", role: "user", parts: [{ type: "text", text: "Current" }] },
]);
assert.equal(recoverableAssistantMessage(roleGroupedRecoveryHistory, {
  lastUserMessageId: "user-grouped",
  executionId: "grouped-execution",
})?.id, "assistant-grouped");
assert.equal(recoverableAssistantMessage(roleGroupedRecoveryHistory, {
  lastUserMessageId: "missing-user",
  executionId: "grouped-execution",
}), null);
assert.equal(assistantMessageIdAfterBoundary(recoveryHistory, "user-current"), "assistant-current");
assert.equal(assistantMessageIdAfterBoundary(recoveryHistory, "missing-user"), null);
assert.equal(recoverableAssistantMessage(recoveryHistory, {
  lastUserMessageId: "user-current",
  lastAssistantMessageId: "assistant-not-durable-yet",
}), null);
const recoveryChunks = recoveredAssistantChunks(recovered!);
assert.equal(recoveryChunks[0]?.type, "start");
if (recoveryChunks[0]?.type !== "start") throw new Error("Recovery stream did not start");
assert.equal(recoveryChunks[0].messageId, "assistant-current");
assert.equal(recoveryChunks[0].messageMetadata?.status, "streaming");
assert.equal(recoveryChunks[0].messageMetadata?.modelId, "fusion-coder");
assert.equal(recoveryChunks[0].messageMetadata?.executionId, "current");
assert.equal(recoveryChunks.some((chunk) => chunk.type === "text-delta" && chunk.delta === "Recovered"), true);
const recoveredFinish = recoveryChunks.at(-1);
assert.equal(recoveredFinish?.type, "finish");
if (recoveredFinish?.type !== "finish") throw new Error("Recovery stream did not finish");
assert.equal(recoveredFinish.messageMetadata?.status, "complete");
assert.equal(recoveredFinish.messageMetadata?.modelId, "fusion-coder");
assert.equal(recoveredFinish.messageMetadata?.executionId, "current");

let detachedEnvelope: Parameters<NonNullable<Parameters<typeof consumeDetachedSseStream>[1]>>[0] | undefined;
await consumeDetachedSseStream(new ReadableStream<string>({
  start(controller) {
    controller.enqueue('data: {"type":"start","messageId":"assistant-detached","messageMetadata":{"status":"streaming",');
    controller.enqueue('"executionId":"execution-detached"}}\n\ndata: {"type":"text-delta","id":"text-1","delta":"done"}\n\n');
    controller.enqueue('data: {"type":"finish","messageMetadata":{"status":"complete","executionId":"execution-detached","modelId":"fusion-coder"}}\n\ndata: [DONE]\n\n');
    controller.close();
  },
}), (envelope) => {
  detachedEnvelope = envelope;
});
assert.equal(detachedEnvelope?.messageId, "assistant-detached");
assert.equal(detachedEnvelope?.startMetadata?.executionId, "execution-detached");
assert.equal(detachedEnvelope?.finishMetadata?.status, "complete");
assert.equal(detachedEnvelope?.finishMetadata?.modelId, "fusion-coder");

console.log("fusion chat controller tests passed");
