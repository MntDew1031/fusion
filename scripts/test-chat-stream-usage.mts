import assert from "node:assert/strict";
import { createServer } from "node:http";
import { Agent } from "@mastra/core/agent";
import { Mastra } from "@mastra/core";
import { handleChatStream } from "@mastra/ai-sdk";
import {
  chatMessageMetadataForStreamPart,
  chatMessageMetadataLabels,
  type ChatMessage,
  type ChatTokenMetrics,
} from "../src/lib/chat-ui-types";
import { providerConfigToModel, reportedProviderTokenUsage } from "../src/mastra/model";
import { installLocalTestNetworkGuard } from "./local-test-network.mjs";

const recordedRequests: boolean[] = [];
const fixture = createServer(async (request, response) => {
  assert.equal(request.method, "POST");
  assert.equal(request.url, "/v1/chat/completions");
  let body = "";
  for await (const chunk of request) body += chunk;
  const { stream, stream_options, model } = JSON.parse(body);
  assert.equal(stream, true);
  const requestedUsage = stream_options?.include_usage === true;
  recordedRequests.push(requestedUsage);

  response.writeHead(200, { "Content-Type": "text/event-stream" });
  const chunk = (data: object) => response.write(`data: ${JSON.stringify({ id: "fixture", model, ...data })}\n\n`);
  chunk({ choices: [{ index: 0, delta: { role: "assistant", content: "The fixture reply." }, finish_reason: null }] });
  chunk({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
  if (requestedUsage && model !== "fixture-without-usage") {
    const usage = model === "fixture-with-zero"
      ? { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0 }
      : { prompt_tokens: 11, completion_tokens: 6, total_tokens: 17 };
    chunk({ choices: [], usage });
  }
  response.end("data: [DONE]\n\n");
});
await new Promise<void>((resolve) => fixture.listen(0, "127.0.0.1", resolve));
const address = fixture.address();
assert.ok(address && typeof address === "object");
const baseUrl = `http://127.0.0.1:${address.port}/v1`;
const restoreNetwork = installLocalTestNetworkGuard([address.port]);

async function run(modelId: string) {
  const agent = new Agent({
    id: "fixture-agent",
    name: "Fixture agent",
    instructions: "Reply to the fixture request.",
    model: providerConfigToModel({
      kind: "litellm",
      providerId: "litellm",
      modelId,
      baseUrl,
      apiKey: "fixture-only",
    }),
  });
  const mastra = new Mastra({ agents: { fixtureAgent: agent }, logger: false });
  let tokenMetrics: ChatTokenMetrics | undefined;
  const stream = await handleChatStream<ChatMessage>({
    mastra,
    agentId: agent.id,
    version: "v6",
    params: {
      messages: [{ id: "user", role: "user", parts: [{ type: "text", text: "Reply to the fixture." }] }],
      maxSteps: 1,
      onFinish: (event) => {
        tokenMetrics = reportedProviderTokenUsage(event.steps);
      },
    },
    messageMetadata: ({ part }) => {
      const context = { startedAt: "2026-11-11T00:00:00Z", tokenMetrics };
      return chatMessageMetadataForStreamPart(part, context);
    },
  });
  let text = "";
  let replyTokens: string | undefined;
  const reader = stream.getReader();
  for (;;) {
    const { done, value: part } = await reader.read();
    if (done) break;
    if (part.type === "text-delta") text += part.delta;
    if (part.type === "finish") {
      replyTokens = chatMessageMetadataLabels(part.messageMetadata).tokens;
    }
  }
  assert.equal(text, "The fixture reply.");
  return { replyTokens, persistedTokens: tokenMetrics?.totalTokens };
}

try {
  const withUsage = await run("fixture-with-usage");
  const withoutUsage = await run("fixture-without-usage");
  const withZero = await run("fixture-with-zero");
  assert.deepEqual(
    { recordedRequests, withUsage, withoutUsage, withZero },
    {
      recordedRequests: [true, true, true],
      withUsage: { replyTokens: "17 tokens", persistedTokens: 17 },
      withoutUsage: { replyTokens: undefined, persistedTokens: undefined },
      withZero: { replyTokens: "0 tokens", persistedTokens: 0 },
    },
  );
  console.log("Guarded LiteLLM stream requests and displays reported usage, and hides missing usage.");
} finally {
  await new Promise<void>((resolve) => {
    fixture.close(() => resolve());
    fixture.closeAllConnections();
  });
  restoreNetwork();
}
