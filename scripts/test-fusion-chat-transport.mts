import assert from "node:assert/strict";
import type { UIMessage } from "ai";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { buildFusionChatRequestBody, createFusionChatTransport, fusionChatEndpoint, type FusionChatTransportOptions } from "../src/hooks/use-fusion-chat.ts";

const messages: UIMessage[] = Array.from({ length: 25 }, (_, index) => ({
  id: `message-${index + 1}`,
  role: index % 2 === 0 ? "user" : "assistant",
  parts: [{ type: "text", text: `turn ${index + 1}` }],
}));

const baseOptions: FusionChatTransportOptions = {
  threadId: "thread-primary",
  resourceId: "user-demo",
  providerPreference: {
    mode: "server",
    providerId: "deployment",
    modelId: "restricted-model",
    reasoningEffort: "medium",
    baseUrl: "",
    apiKey: "",
  },
  workspacePreference: { mode: "server", connectionId: "example-compute-5", workspaceRoot: "/srv/fusion" },
  agentMode: "build",
  agentAccessMode: "ask",
  getEditorState: () => ({ activePath: "src/app.ts", selection: null, files: [] }),
};

assert.equal(fusionChatEndpoint(), "/api/chat");
assert.equal(fusionChatEndpoint("codex-subscription"), "/api/subscriptions/chat");

const deploymentBody = buildFusionChatRequestBody(messages, baseOptions);
assert.deepEqual(deploymentBody.messages.map((message) => message.id), ["message-25"]);
assert.equal(deploymentBody.serverModelId, "restricted-model");
assert.equal(buildFusionChatRequestBody(messages, {
  ...baseOptions,
  providerPreference: { ...baseOptions.providerPreference, modelId: "" },
}).serverModelId, undefined, "A deployment fallback does not override the deployment model.");
assert.equal(deploymentBody.workspaceConnectionId, "example-compute-5");
assert.equal(deploymentBody.workspaceRoot, "/srv/fusion");
assert.equal(deploymentBody.agentMode, "build");

const subscriptionBody = buildFusionChatRequestBody(messages, {
  ...baseOptions,
  threadId: "thread-secondary",
  subscriptionRuntime: "codex-subscription",
  providerPreference: {
    ...baseOptions.providerPreference,
    mode: "codex-subscription",
    modelId: "codex-auto",
    reasoningEffort: "high",
  },
  workspacePreference: { mode: "browser" },
  getEditorState: () => ({
    activePath: "src/app.ts",
    selection: null,
    files: [],
    threadId: "thread-secondary",
  }),
});

assert.equal(subscriptionBody.messages.length, 20);
assert.equal(subscriptionBody.messages[0]?.id, "message-6");
assert.equal(subscriptionBody.messages.at(-1)?.id, "message-25");
assert.equal(subscriptionBody.serverModelId, undefined);
assert.equal(subscriptionBody.subscriptionRuntime, "codex-subscription");
assert.equal(subscriptionBody.subscriptionModelId, "codex-auto");
assert.equal(subscriptionBody.subscriptionReasoningEffort, "high");
assert.equal(subscriptionBody.workspaceConnectionId, "mounted");
assert.equal(subscriptionBody.workspaceRoot, ".");
assert.equal(subscriptionBody.editorState.threadId, "thread-secondary");

let reconnectUrl = "";
const reconnectTransport = createFusionChatTransport({
  ...baseOptions,
  fetcher: async (input) => {
    reconnectUrl = String(input);
    return new Response(null, { status: 204 });
  },
});
await reconnectTransport.reconnectToStream({
  chatId: baseOptions.threadId,
  body: {
    lastAssistantMessageId: "assistant / one",
    lastUserMessageId: "user / one",
    executionId: "execution / one",
  },
});
assert.equal(
  reconnectUrl,
  "/api/chat/stream?threadId=thread-primary&lastAssistantMessageId=assistant+%2F+one&lastUserMessageId=user+%2F+one&executionId=execution+%2F+one",
  "reconnect transport must identify the exact durable turn without sending provider state",
);

console.log("fusion chat transport tests passed");
