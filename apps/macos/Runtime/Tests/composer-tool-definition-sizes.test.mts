import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { test, type TestContext } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { NATIVE_WORKSPACE_TOOL_NAMES } from "../../../../src/mastra/tools/native-workspace-tool-schema";

const capture = async (context: TestContext, scope: "standard" | "fullAccess" | "outsideEdit") => {
  let tools: { function: { name: string } }[] | undefined;
  const server = createServer(async (incoming, response) => {
    assert.equal(incoming.url, "/v1/chat/completions");
    let body = "";
    for await (const chunk of incoming) body += chunk;
    tools = JSON.parse(body).tools;
    const chunk = (delta: unknown, finish_reason: string | null) =>
      `data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", model: "fixture", created: 1,
        choices: [{ index: 0, delta, finish_reason }] })}\n\n`;
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(chunk({ content: "Done" }, null) + chunk({}, "stop") + "data: [DONE]\n\n");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address();
  assert(address && typeof address === "object");
  await generateNativeLocalResponse({
    type: "generate", requestId: "73n-tool-definition-fixture", prompt: "Reply Done", history: [],
    provider: { kind: "custom", modelId: "fixture", providerId: "fixture", baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5000, maxOutputTokens: 256,
    workspace: { version: 1, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      tools: [...NATIVE_WORKSPACE_TOOL_NAMES],
      ...(scope === "fullAccess" ? { allowsOutsidePaths: true } : {}),
      ...(scope === "outsideEdit" ? { allowsOutsideEdits: true } : {}) },
  }, AbortSignal.timeout(5000), async () => {}, async () => { throw new Error("Unexpected tool call"); });
  assert(tools);
  assert.deepEqual(tools.map(t => t.function.name).sort(), [...NATIVE_WORKSPACE_TOOL_NAMES].sort());
  return Object.fromEntries(tools.map(t => [t.function.name, Buffer.byteLength(JSON.stringify(t))]));
};

test("composer measurements match the native provider's emitted workspace tools", async context => {
  const swift = readFileSync(new URL(
    "../../Sources/FusionMac/Stores/Chat/NativeComposerToolDefinitions.swift", import.meta.url), "utf8");
  const read = (name: string) => {
    const row = swift.split(`private static let ${name} = [`)[1]?.split("]")[0];
    assert(row, `Missing ${name} tool measurements`);
    return Object.fromEntries([...row.matchAll(/"([a-zA-Z]+)": (\d+)/g)]
      .map(([, key, value]) => [key, Number(value)]));
  };
  const standard = read("standard");
  for (const [scope, measurements] of [["standard", standard], ["fullAccess", read("fullAccess")],
    ["outsideEdit", { ...standard, ...read("outsideEdit") }]] as const) {
    assert.deepEqual(await capture(context, scope), measurements);
  }
});
