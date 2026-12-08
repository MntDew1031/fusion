import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Agent } from "@mastra/core/agent";
import { Mastra } from "@mastra/core/mastra";
import { RequestContext } from "@mastra/core/request-context";
import { createTool } from "@mastra/core/tools";
import { LibSQLStore } from "@mastra/libsql";
import { Memory } from "@mastra/memory";
import { simulateReadableStream } from "ai";
import { MockLanguageModelV3 } from "ai/test";
import { z } from "zod";

const emptyUsage = {
  inputTokens: { total: 1, noCache: 1, cacheRead: 0, cacheWrite: 0 },
  outputTokens: { total: 1, text: 1, reasoning: 0 },
};

type MockStreamChunk =
  | { type: "stream-start"; warnings: [] }
  | { type: "tool-call"; toolCallId: string; toolName: string; input: string }
  | { type: "text-start"; id: string }
  | { type: "text-delta"; id: string; delta: string }
  | { type: "text-end"; id: string }
  | { type: "finish"; usage: typeof emptyUsage; finishReason: { unified: "tool-calls" | "stop"; raw: undefined } };

function modelResponse(kind: "tool" | "done") {
  const chunks: MockStreamChunk[] = kind === "tool" ? [{
    type: "stream-start",
    warnings: [],
  }, {
    type: "tool-call",
    toolCallId: "restart-tool-call",
    toolName: "restartSafeMutation",
    input: JSON.stringify({ value: "persisted" }),
  }, {
    type: "finish",
    usage: emptyUsage,
    finishReason: { unified: "tool-calls", raw: undefined },
  }] : [{
    type: "stream-start",
    warnings: [],
  }, {
    type: "text-start",
    id: "response-text",
  }, {
    type: "text-delta",
    id: "response-text",
    delta: "The restored mutation completed.",
  }, {
    type: "text-end",
    id: "response-text",
  }, {
    type: "finish",
    usage: emptyUsage,
    finishReason: { unified: "stop", raw: undefined },
  }];
  return {
    stream: simulateReadableStream({
      chunks,
      chunkDelayInMs: null,
    }),
  };
}

let executedValue: string | null = null;
const restartSafeMutation = createTool({
  id: "restart-safe-mutation",
  description: "A deterministic approval-gated mutation used only by the restart regression.",
  requireApproval: true,
  inputSchema: z.object({ value: z.string() }),
  outputSchema: z.object({ applied: z.boolean(), value: z.string() }),
  execute: async ({ value }) => {
    executedValue = value;
    return { applied: true, value };
  },
});

function createTestAgent(model: MockLanguageModelV3) {
  return new Agent({
    id: "restart-approval-agent",
    name: "Restart Approval Agent",
    instructions: "Always use the restartSafeMutation tool exactly once.",
    model,
    tools: { restartSafeMutation },
    memory: new Memory({ options: { lastMessages: 10 } }),
  });
}

async function checkRestart(workspace: string) {
  const stores: LibSQLStore[] = [];
  try {
    const databaseUrl = `file:${path.join(workspace, "approval.db")}`;
    const firstAgent = createTestAgent(new MockLanguageModelV3({ doStream: modelResponse("tool") }));
    const firstStore = new LibSQLStore({ id: "approval-restart-first", url: databaseUrl });
    stores.push(firstStore);
    const firstMastra = new Mastra({
      agents: { firstAgent },
      storage: firstStore,
    });
    const firstRegisteredAgent = firstMastra.getAgent("firstAgent");
    const requestContext = new RequestContext();
    requestContext.set("memory-vault", { workspaceKey: "server-fixture-origin" });
    const initial = await firstRegisteredAgent.stream("Apply the deterministic value.", {
      memory: { thread: "restart-thread", resource: "restart-resource" },
      requestContext,
    });
    await initial.consumeStream();
    assert.equal(executedValue, null, "the mutation stays parked before approval");

    const beforeRestart = await firstRegisteredAgent.listSuspendedRuns({
      threadId: "restart-thread",
      resourceId: "restart-resource",
    });
    assert.equal(beforeRestart.runs.length, 1);
    assert.equal(beforeRestart.runs[0].toolCalls[0].toolCallId, "restart-tool-call");

    // A new Mastra + Agent instance over the same LibSQL file simulates a pod
    // restart: no in-memory stream handle is shared with the first process.
    const restartedAgent = createTestAgent(new MockLanguageModelV3({ doStream: modelResponse("done") }));
    const restartedStore = new LibSQLStore({ id: "approval-restart-second", url: databaseUrl });
    stores.push(restartedStore);
    const restartedMastra = new Mastra({
      agents: { restartedAgent },
      storage: restartedStore,
    });
    const restartedRegisteredAgent = restartedMastra.getAgent("restartedAgent");
    const afterRestart = await restartedRegisteredAgent.listSuspendedRuns({
      threadId: "restart-thread",
      resourceId: "restart-resource",
    });
    assert.equal(afterRestart.runs.length, 1, "the new process discovers the stored suspension");
    const workflows = await restartedMastra.getStorage()?.getStore("workflows");
    const snapshot = await workflows?.loadWorkflowSnapshot({ workflowName: "agentic-loop", runId: afterRestart.runs[0].runId });
    assert.equal(snapshot?.status, "suspended");
    assert.equal(snapshot?.requestContext?.["memory-vault"]?.workspaceKey, "server-fixture-origin",
      "Mastra durably retains the server-supplied workspace for origin validation");

    const resumed = await restartedRegisteredAgent.approveToolCall({
      runId: afterRestart.runs[0].runId,
      toolCallId: "restart-tool-call",
      memory: { thread: "restart-thread", resource: "restart-resource" },
    });
    await resumed.consumeStream();
    assert.equal(executedValue, "persisted", "the exact stored tool executes after restart approval");

    const completed = await restartedRegisteredAgent.listSuspendedRuns({
      threadId: "restart-thread",
      resourceId: "restart-resource",
    });
    assert.equal(completed.runs.length, 0, "the terminal run removes its approval snapshot");
  } finally {
    await Promise.all(stores.map((store) => store.close()));
  }
  console.log("Mastra approval restart regression passed: stored suspension discovery, exact tool resume, and snapshot cleanup across agent instances");
}

if (process.argv[2]) {
  await checkRestart(process.argv[2]);
} else {
  const workspace = await mkdtemp(path.join(os.tmpdir(), "fusion-mastra-approval-restart-"));
  assert.equal(path.dirname(path.resolve(workspace)), path.resolve(os.tmpdir()));
  try {
    // Windows keeps LibSQL's WAL handles open until the test process exits.
    execFileSync(process.execPath, [...process.execArgv, fileURLToPath(import.meta.url), workspace], { stdio: "inherit", timeout: 30_000 });
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
}
