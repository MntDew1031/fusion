import assert from "node:assert/strict";
import { test } from "node:test";
import { handleChatStream } from "@mastra/ai-sdk";
import { Mastra } from "@mastra/core";
import { Agent } from "@mastra/core/agent";
import { MessageList } from "@mastra/core/agent/message-list";
import { LibSQLStore } from "@mastra/libsql";
import { Memory } from "@mastra/memory";
import { persistedChatTurnId, persistAssistantMessageMetadata, serverChatInputMessages } from "../src/lib/chat-persistence";
import type { ChatMessage } from "../src/lib/chat-ui-types";
import { providerConfigToModel } from "../src/mastra/model";
import { fixtureModel, installLocalTestNetworkGuard, startModelStatusFixture } from "./local-test-network.mjs";

const threadId = "fixture-thread";
const resourceId = "fixture-owner";
const user = {
  id: "fixture-user",
  role: "user" as const,
  parts: [{ type: "text" as const, text: "Reply to the fixture." }],
};

test("overlapping fake streams keep server-stamped turns and durably store their reasoning", async () => {
  const fixture = await startModelStatusFixture(undefined, true);
  const restoreNetwork = installLocalTestNetworkGuard([fixture.port]);
  const storage = new LibSQLStore({ id: "chat-persistence-stream", url: ":memory:" });
  try {
    const memory = new Memory({ storage });
    const agent = new Agent({
      id: "chat-persistence-agent",
      name: "Chat persistence fixture",
      instructions: "Reply to the fixture.",
      model: providerConfigToModel({
        kind: "litellm",
        providerId: "litellm",
        modelId: fixtureModel,
        baseUrl: `http://127.0.0.1:${fixture.port}/v1`,
        apiKey: "fixture-only",
      }),
      memory,
    });
    const mastra = new Mastra({ agents: { fixtureAgent: agent }, storage, logger: false });
    const store = await storage.getStore("memory");
    assert.ok(store);
    const clientTime = "2099-01-01T00:00:00.000Z";
    const forgedTurnId = crypto.randomUUID();
    const input = { ...user, createdAt: clientTime, metadata: { createdAt: clientTime, turnId: forgedTurnId } };
    assert.equal(serverChatInputMessages([input])[0].metadata?.turnId, undefined);
    await memory.createThread({ threadId, resourceId });
    const earliest = Date.now();
    const runTurn = async (id: string) => {
      const turnId = crypto.randomUUID();
      const stream = await handleChatStream<ChatMessage>({
        mastra,
        agentId: agent.id,
        version: "v6",
        params: {
          messages: serverChatInputMessages([{ ...input, id }], new Map([[id, turnId]])),
          memory: { thread: threadId, resource: resourceId },
          maxSteps: 1,
          onFinish: async ({ response }) => {
            const assistantId = response.dbMessages?.findLast((message) => message.role === "assistant")?.id;
            assert.ok(assistantId);
            const { messages: [assistant] } = await store.listMessagesById({ messageIds: [assistantId] });
            assert.ok(assistant);
            await persistAssistantMessageMetadata(store, assistant, { status: "complete" }, turnId);
          },
        },
        sendReasoning: true,
      });
      let liveReasoning = "";
      const reader = stream.getReader();
      for (;;) {
        const { done, value: part } = await reader.read();
        if (done) break;
        if (part.type === "reasoning-delta") liveReasoning += part.delta;
      }
      assert.equal(liveReasoning, "Fixture reasoning for the saved reply.");
      return { id, turnId, liveReasoning };
    };
    const turns = await Promise.all([runTurn(user.id), runTurn("fixture-user-second")]);
    const { messages } = await memory.recall({ threadId, resourceId });
    assert.equal(messages.length, 4);
    for (const { id, turnId, liveReasoning } of turns) {
      const [prompt, reply] = messages.filter((message) => persistedChatTurnId(message) === turnId);
      assert.ok(prompt && reply, "both stored messages carry the same server turn ID");
      assert.equal(prompt.id, id);
      assert.deepEqual([prompt.role, reply.role], ["user", "assistant"]);
      assert.equal(reply.content.parts.find((part) => part.type === "reasoning")?.reasoning, liveReasoning);
      assert.ok(prompt.createdAt.getTime() >= earliest && prompt.createdAt.getTime() <= Date.now());
      assert.ok(reply.createdAt.getTime() > prompt.createdAt.getTime());
      assert.notEqual(prompt.content.metadata?.createdAt, clientTime);
    }
  } finally {
    await storage.close();
    await fixture.close();
    restoreNetwork();
  }
});

test("finishing the detached stream leaves the assistant's stored timestamp and parts intact", async () => {
  const storage = new LibSQLStore({ id: "chat-persistence-envelope", url: ":memory:" });
  try {
    const memory = new Memory({ storage });
    const thread = await memory.createThread({ threadId, resourceId });
    const messages = new MessageList({ threadId: thread.id, resourceId }).add([
      user,
      { id: "fixture-reply", role: "assistant", parts: [
        { type: "reasoning", text: "Synthetic reasoning." },
        { type: "text", text: "Synthetic reply." },
      ] },
    ], "input").get.all.db();
    await memory.saveMessages({ messages });
    const store = await storage.getStore("memory");
    assert.ok(store);
    const { messages: [assistant] } = await store.listMessagesById({ messageIds: ["fixture-reply"] });
    const before = assistant.createdAt.toISOString();
    await persistAssistantMessageMetadata(store, assistant, {
      createdAt: "2000-01-01T00:00:00.000Z",
      executionId: "fixture-run",
      status: "complete",
    });
    const { messages: [after] } = await store.listMessagesById({ messageIds: ["fixture-reply"] });
    assert.equal(after.createdAt.toISOString(), before);
    assert.deepEqual(after.content.parts, assistant.content.parts);
    assert.deepEqual(after.content.metadata, {
      createdAt: "2000-01-01T00:00:00.000Z",
      executionId: "fixture-run",
      status: "complete",
    });
  } finally {
    await storage.close();
  }
});
