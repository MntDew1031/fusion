import assert from "node:assert/strict";
const {
  chatMessageMetadataForStreamPart,
  chatMessageMetadataLabels,
  hydratePersistedChatMessages,
  normalizeChatMessageMetadata,
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
} = await import("../src/lib/chat-ui-types.ts");

assert.deepEqual(
  normalizeChatMessageMetadata({
    createdAt: "2026-08-18T12:00:00.000Z",
    completedAt: "not-a-date",
    modelId: "  fusion-coder  ",
    providerKind: "litellm",
    status: "complete",
    finishReason: "stop",
    executionId: "execution-1",
    recoveredApprovalCount: 2.8,
    tokenMetrics: {
      inputTokens: 11.9,
      outputTokens: 7,
      totalTokens: 18.9,
      prompt: "secret",
    },
    providerPayload: { prompt: "must be dropped" },
  }),
  {
    createdAt: "2026-08-18T12:00:00.000Z",
    completedAt: undefined,
    modelId: "fusion-coder",
    providerKind: "litellm",
    status: "complete",
    finishReason: "stop",
    executionId: "execution-1",
    recoveredApprovalCount: 2,
    tokenMetrics: { inputTokens: 11, outputTokens: 7, totalTokens: 18 },
  },
  "only bounded presentation metadata may cross the chat boundary",
);
assert.equal(
  normalizeChatMessageMetadata({ status: "invented", modelId: "x" })?.status,
  undefined,
);
assert.equal(
  normalizeChatMessageMetadata({ tokenMetrics: { totalTokens: -1 } }),
  undefined,
);

const startedAt = "2026-08-18T12:00:00.000Z";
const completedAt = new Date("2026-08-18T12:00:01.250Z");
const context = {
  startedAt,
  modelId: "fusion-coder",
  providerKind: "litellm",
  executionId: "execution-1",
  now: () => completedAt,
};
assert.deepEqual(chatMessageMetadataForStreamPart({ type: "start" }, context), {
  createdAt: startedAt,
  completedAt: undefined,
  modelId: "fusion-coder",
  providerKind: "litellm",
  status: "streaming",
  finishReason: undefined,
  executionId: "execution-1",
  recoveredApprovalCount: undefined,
  tokenMetrics: undefined,
});
assert.deepEqual(
  chatMessageMetadataForStreamPart(
    {
      type: "finish",
      finishReason: "stop",
    },
    { ...context, tokenMetrics: { inputTokens: 12, outputTokens: 8, totalTokens: 20 } },
  ),
  {
    createdAt: startedAt,
    completedAt: completedAt.toISOString(),
    modelId: "fusion-coder",
    providerKind: "litellm",
    status: "complete",
    finishReason: "stop",
    executionId: "execution-1",
    recoveredApprovalCount: undefined,
    tokenMetrics: { inputTokens: 12, outputTokens: 8, totalTokens: 20 },
  },
);
assert.equal(
  chatMessageMetadataForStreamPart({ type: "text-delta" }, context),
  undefined,
);

const hydrated = hydratePersistedChatMessages(
  [
    {
      id: "assistant-1",
      role: "assistant",
      parts: [{ type: "text", text: "Ready" }],
    },
  ],
  [
    {
      id: "assistant-1",
      createdAt: "2026-08-18T13:02:00.000Z",
      content: {
        metadata: {
          modelId: "persisted-model",
          status: "complete",
          arbitrary: "drop me",
        },
      },
    },
  ],
);
assert.deepEqual(hydrated[0]?.metadata, {
  createdAt: "2026-08-18T13:02:00.000Z",
  completedAt: undefined,
  modelId: "persisted-model",
  providerKind: undefined,
  status: "complete",
  finishReason: undefined,
  executionId: undefined,
  recoveredApprovalCount: undefined,
  tokenMetrics: undefined,
});
assert.deepEqual(
  chatMessageMetadataLabels({
    createdAt: "2026-08-18T13:02:00.000Z",
    modelId: "persisted-model",
    status: "error",
    tokenMetrics: { totalTokens: 1234 },
  }),
  {
    timestamp: "13:02 UTC",
    model: "persisted-model",
    tokens: "1,234 tokens",
    status: "Failed",
  },
);

console.log("Fusion typed chat message metadata regression passed.");
