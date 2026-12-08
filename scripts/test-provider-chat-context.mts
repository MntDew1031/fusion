import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import * as nodeModule from "node:module";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { installLocalTestNetworkGuard, stopOnTestNetworkViolation } from "./local-test-network.mjs";

const { registerHooks } = nodeModule as typeof nodeModule & {
  registerHooks(hooks: { resolve: nodeModule.ResolveHook }): { deregister(): void };
};

test("selected catalog models set the outbound context budget and tool capability", async () => {
  const root = await mkdtemp(path.join(tmpdir(), "fusion-provider-chat-"));
  const received: Array<{ model: string; messages: Array<{ role: string; content: string }>; max_tokens?: number; tools?: unknown[] }> = [];
  const large = "fixture-large";
  const compact = "fixture-compact";
  const server = createServer(async (request, response) => {
    if (request.method === "GET" && request.url === "/v1/models") {
      response.setHeader("Content-Type", "application/json");
      return response.end(JSON.stringify({ data: [{ id: large }, { id: compact }] }));
    }
    if (request.method === "GET" && request.url === "/v1/model/info") {
      response.setHeader("Content-Type", "application/json");
      return response.end(JSON.stringify({ data: [
        { model_name: large, model_info: { max_input_tokens: 32000, max_output_tokens: 4096 } },
        { model_name: compact, model_info: { max_input_tokens: 3200, max_output_tokens: 400, supports_function_calling: false, supports_reasoning: false } },
      ] }));
    }
    if (request.method === "POST" && request.url === "/v1/chat/completions") {
      let data = "";
      for await (const chunk of request) data += chunk;
      const body = JSON.parse(data) as typeof received[number];
      received.push(body);
      response.writeHead(200, { "Content-Type": "text/event-stream" });
      const event = (delta: object, finish_reason?: string) => {
        response.write("data: " + JSON.stringify({
          id: "fixture-reply", model: body.model, choices: [{ index: 0, delta, finish_reason }],
        }) + "\n\n");
      };
      event({ role: "assistant", reasoning_content: "Synthetic reasoning." });
      event({ content: "Fixture reply." });
      event({}, "stop");
      return response.end("data: [DONE]\n\n");
    }
    stopOnTestNetworkViolation("Unexpected request in provider chat fixture.");
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as { port: number };
  const restoreNetwork = installLocalTestNetworkGuard([port]);
  const resolveNext = registerHooks({
    resolve(specifier, context, next) {
      if (specifier === "next/server") {
        return { url: "data:text/javascript,export%20const%20NextResponse%20%3D%20Response%3B", shortCircuit: true };
      }
      if (specifier === "@/lib/server-identity") {
        return { url: "data:text/javascript," + encodeURIComponent(`export const getServerResourceId = async () => "fusion-local-owner"; export const serverWorkspaceAccessAllowed = async () => false;`), shortCircuit: true };
      }
      if (specifier === "@/mastra") return next("@/mastra/index.ts", context);
      return next(specifier, context);
    },
  });
  const environment = {
    ...Object.fromEntries(["POLICY", "CONNECTION", "MEMORY", "SKILLS", "WORKFLOWS", "MCP", "GIT_REMOTE", "AUDIT", "BROWSER_AUDIT", "CITATION", "CHAT_SHARE", "MODEL_BUDGET", "EXTENSION_GOVERNANCE", "SHARED_PROJECT", "MEMBERSHIP", "TELEMETRY", "NATIVE_AUTH", "SUBSCRIPTION", "PROVIDER_CONTEXT"].map((name) => [`FUSION_${name}_DATA_ROOT`, path.join(root, name)])),
    AI_BASE_URL: `http://127.0.0.1:${port}/v1`,
    AI_PROVIDER_KIND: "litellm",
    AI_PROVIDER_ID: "litellm",
    AI_API_KEY: "fixture-only",
    AI_MODEL: large,
    FUSION_WEB_CODE_WORKSPACE: "true",
    FUSION_OBSERVATIONAL_MEMORY_ENABLED: "false",
    FUSION_CONNECTION_SECRET: "fixture-only-0123456789abcdefghijklmnop",
    FUSION_ENCRYPTION_PREVIOUS_KEYS: "",
    FUSION_WORKSPACE_ROOT: root,
    FUSION_BROWSER_MCP_URL: "",
    FUSION_BROWSER_BROKER_URL: "",
    FUSION_PROVIDER_HOST_ALLOWLIST: "",
    WORKOS_CLIENT_ID: "",
    WORKOS_API_KEY: "",
    WORKOS_COOKIE_PASSWORD: "",
    MASTRA_DB_AUTH_TOKEN: "",
    MASTRA_DB_URL: pathToFileURL(path.join(root, "mastra.db")).href,
  };
  Object.assign(process.env, environment);
  try {
    const { POST } = await import("../src/app/api/chat/route");
    const { GET: recover } = await import("../src/app/api/chat/stream/route");
    const { mastra } = await import("../src/mastra/index");
    const send = async (model: string, id: string, text: string, protocol?: string) => {
      const response = await POST(new Request("http://127.0.0.1/api/chat", {
        method: "POST",
        headers: { "content-type": "application/json", ...(protocol ? { "X-Fusion-Hosted-Protocol": protocol } : {}) },
        body: JSON.stringify({
          messages: [{ id, role: "user", parts: [{ type: "text", text }] }],
          editorState: { activePath: "", files: [], selection: null },
          threadId: "fixture-provider-context",
          serverModelId: model,
          workspaceMode: "browser",
        }),
      }));
      const body = await response.text();
      assert.equal(response.status, 200, body);
      assert.match(body, /Fixture reply/);
      return body;
    };
    const marker = "historical context boundary";
    await send(large, "old-prompt", marker + " old history".repeat(1900));
    const largeStream = await send(large, "large-prompt", "large model can use earlier history");
    const compactStream = await send(compact, "compact-prompt", "latest prompt for the selected compact model");
    assert.match(largeStream, /reasoning-delta/);
    assert.doesNotMatch(compactStream, /reasoning-delta/);
    assert.equal(received.length, 3);
    const [, largeRequest, compactRequest] = received;
    assert.equal(largeRequest.model, large);
    assert.match(JSON.stringify(largeRequest.messages), new RegExp(marker));
    assert.equal(largeRequest.max_tokens, 4096);
    assert.ok(largeRequest.tools?.length, "unknown function calling should preserve existing tools");
    assert.equal(compactRequest.model, compact);
    assert.equal(compactRequest.max_tokens, 400);
    assert.doesNotMatch(JSON.stringify(compactRequest.messages), new RegExp(marker));
    assert.match(JSON.stringify(compactRequest.messages), /latest prompt for the selected compact model/);
    assert.equal(compactRequest.tools, undefined, "the no-tools model should receive no definitions");
    assert.doesNotMatch(JSON.stringify(compactRequest.messages), /Synthetic reasoning/);

    const response = await POST(new Request("http://127.0.0.1/api/chat", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        messages: [{ id: "over-budget-prompt", role: "user", parts: [{ type: "text", text: "current prompt".repeat(2000) }] }],
        editorState: { activePath: "", files: [], selection: null },
        threadId: "fixture-provider-context",
        serverModelId: compact,
        workspaceMode: "browser",
      }),
    }));
    const error = await response.text();
    assert.match(error, /current prompt and instructions exceed the selected model/);
    assert.equal(received.length, 3, "an oversize latest prompt must not be dropped or sent");
    const memory = await mastra.getAgentById("coding-agent").getMemory();
    const saved = await memory?.recall({ threadId: "fixture-provider-context", resourceId: "fusion-local-owner" });
    assert.ok(saved?.messages.some(({ id }) => id === "old-prompt"), "trimming must not remove stored history");
    assert.ok(saved?.messages.some(({ id }) => id === "compact-prompt"), "the selected model turn must be stored");

    const refused = await POST(new Request("http://127.0.0.1/api/chat", {
      method: "POST",
      headers: { "X-Fusion-Hosted-Protocol": "2" },
      body: "not a chat body",
    }));
    assert.equal(refused.status, 426);
    assert.equal((await refused.json()).error.code, "unsupported_protocol");
    assert.equal(received.length, 3, "version refusal must occur before provider work");
    const typedStream = await send(compact, "hosted-v1-prompt", "Check the typed transport against the loopback fixture.", "1");
    const frames = typedStream.trim().split("\n\n").map((frame) => JSON.parse(frame.slice(6)));
    assert.ok(frames.some(({ type, payload }) => type === "text-delta" && payload.delta.includes("Fixture reply")));
    assert.equal(frames.at(-1).type, "finish");
    assert.ok(frames.every(({ protocol, seq, id }, index) => protocol === 1 && seq === index + 1 && id.endsWith(`:${seq}`)));
    assert.equal(received.length, 4);
    const unsupportedRecovery = await recover(new Request("http://127.0.0.1/api/chat/stream", {
      headers: { "X-Fusion-Hosted-Protocol": "0" },
    }));
    assert.equal(unsupportedRecovery.status, 426);
    const executionId = frames.at(-1).payload.messageMetadata.executionId;
    assert.ok(executionId);
    const replayUrl = new URL("http://127.0.0.1/api/chat/stream");
    replayUrl.searchParams.set("threadId", "fixture-provider-context");
    replayUrl.searchParams.set("lastUserMessageId", "hosted-v1-prompt");
    replayUrl.searchParams.set("executionId", executionId);
    const replay = await recover(new Request(replayUrl, { headers: { "X-Fusion-Hosted-Protocol": "1" } }));
    assert.equal(replay.status, 200);
    const replayFrames = (await replay.text()).trim().split("\n\n").map((frame) => JSON.parse(frame.slice(6)));
    assert.ok(replayFrames.some(({ type, payload }) => type === "text-delta" && payload.delta.includes("Fixture reply")));
    assert.equal(replayFrames.at(-1).payload.messageMetadata.executionId, executionId);
    assert.notEqual(replayFrames[0].id, frames[0].id, "recovery owns a new response sequence");
    assert.equal(received.length, 4, "recovery must replay persisted data without another provider request");
  } finally {
    resolveNext.deregister();
    restoreNetwork();
    server.closeAllConnections();
    await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
    await rm(root, { recursive: true, force: true });
  }
});
