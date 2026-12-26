import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic, NativeDiagnosticError } from "../diagnostics";
import type { GenerateRequest } from "../protocol";

for (const behavior of ["honors-sequential", "ignores-sequential", "plain-chat"] as const) {
  test(`native compatible transport ${behavior}`, async context => {
    const bodies: Record<string, unknown>[] = [];
    const hostPaths: unknown[] = [];
    const server = createServer((request, response) => {
      let input = "";
      request.setEncoding("utf8");
      request.on("data", chunk => { input += chunk; });
      request.on("end", () => {
        const body = JSON.parse(input); bodies.push(body);
        assert.equal(body.max_tokens, undefined, "ordinary chat leaves response length to the selected model");
        const step = bodies.length;
        const serial = behavior === "honors-sequential" && body.parallel_tool_calls === false;
        const paths = behavior === "plain-chat" || (serial && step > 2) ? []
          : serial ? [step === 1 ? "README.md" : "invoice.py"] : ["README.md", "invoice.py"];
        const delta = paths.length ? { tool_calls: paths.map((path, index) => ({ index,
          id: `call-${step}-${index}`, type: "function",
          function: { name: "readFile", arguments: JSON.stringify({ path }) } })) }
          : { content: "Read both project files." };
        const chunk = (delta: unknown, finish_reason: string | null) => `data: ${JSON.stringify({
          id: "sequential-fixture", object: "chat.completion.chunk", created: 1,
          model: "fixture-model", choices: [{ index: 0, delta, finish_reason }],
        })}\n\n`;
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.write(chunk(delta, null));
        response.write(chunk({}, paths.length ? "tool_calls" : "stop"));
        response.end("data: [DONE]\n\n");
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(() => { server.closeAllConnections(); server.close(); });
    const address = server.address(); assert(address && typeof address === "object");
    const request: GenerateRequest = { type: "generate", requestId: `serial-${behavior}`,
      prompt: "Read README.md and invoice.py, then summarize.", history: [],
      // A dotted provider id verifies that transport policy does not depend on
      // the adapter's truncated providerOptions namespace.
      provider: { kind: "litellm", providerId: "local.litellm", modelId: "fixture-model",
        baseUrl: `http://127.0.0.1:${address.port}/v1` },
      timeoutMs: 5000, maxOutputTokens: 8192,
      ...(behavior === "plain-chat" ? {} : { workspace: { version: 1 as const,
        grantId: "12345678-1234-1234-1234-123456789abc", tools: ["readFile" as const] } }),
    };
    const run = () => generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {}, async call => {
      hostPaths.push(call.arguments.path);
      return { success: true, output: JSON.stringify({ path: call.arguments.path, text: "fixture\n",
        byteCount: 8, sha256: "a".repeat(64) }) };
    });
    if (behavior === "ignores-sequential") {
      await assert.rejects(run(), error => error instanceof NativeDiagnosticError && error.code === "tool-call-invalid");
      assert.deepEqual(hostPaths, [], "the ignored serial request must not execute this overlapping batch");
      assert.equal(bodies[0].parallel_tool_calls, false);
    } else {
      const result = await run();
      assert.equal(result.text, "Read both project files.");
      assert.deepEqual(hostPaths, behavior === "plain-chat" ? [] : ["README.md", "invoice.py"]);
      assert.equal(bodies.length, behavior === "plain-chat" ? 1 : 3);
      for (const body of bodies) assert.equal(body.parallel_tool_calls, behavior === "plain-chat" ? undefined : false);
      if (behavior !== "plain-chat") {
        const second = bodies[1].messages as { role: string; content?: string }[];
        assert(second.some(message => message.role === "tool" && message.content?.includes("README.md")));
      }
    }
  });
}

test("example-legacy-qwen-compatible fusion_runCommand failure receipt continues with a new tool and preserves OpenAI tool IDs", async context => {
  const bodies: Record<string, unknown>[] = [];
  const hostCalls: { toolName: string; arguments: unknown }[] = [];
  const operations = [
    { id: "fusion_runCommand-1", name: "runCommand", arguments: { path: ".", command: "false", timeoutSeconds: 10 } },
    { id: "fusion_readFile-2", name: "readFile", arguments: { path: "README.md" } },
  ];
  const commandReceipt = JSON.stringify({ status: "completed", output: "", exitCode: 1,
    truncated: false, timedOut: false, cancelled: false, launched: true,
    cleanupIncomplete: false, workspaceChanged: false, message: "Command finished." });
  const server = createServer((request, response) => {
    let input = "";
    request.setEncoding("utf8");
    request.on("data", chunk => { input += chunk; });
    request.on("end", () => {
      const body = JSON.parse(input); bodies.push(body);
      const operation = operations[bodies.length - 1];
      const delta = operation
        ? { role: "assistant", tool_calls: [{ index: 0, id: operation.id, type: "function",
          function: { name: operation.name, arguments: JSON.stringify(operation.arguments) } }] }
        : { role: "assistant", content: "The command failed with exit code 1, then README.md was read." };
      const chunk = (value: unknown, finish_reason: string | null) => `data: ${JSON.stringify({
        id: "example-legacy-qwen-continuation-fixture", object: "chat.completion.chunk", created: 1,
        model: "example-legacy-qwen3.8:27b", choices: [{ index: 0, delta: value, finish_reason }],
      })}\n\n`;
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(chunk(delta, null));
      response.write(chunk({}, operation ? "tool_calls" : "stop"));
      response.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => { server.closeAllConnections(); server.close(); });
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "example-legacy-qwen-command-receipt",
    prompt: "Run the check and inspect README.md even if the check fails.", history: [],
    provider: { kind: "litellm", providerId: "local.litellm", modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5000, maxOutputTokens: 8192, workspace: { version: 1,
      grantId: "12345678-1234-1234-1234-123456789abc", tools: ["runCommand", "readFile"] },
  };
  const result = await generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {}, async call => {
    hostCalls.push({ toolName: call.toolName, arguments: call.arguments });
    return call.toolName === "runCommand"
      ? { success: false, output: commandReceipt }
      : { success: true, output: JSON.stringify({ path: "README.md", text: "fixture\n",
        byteCount: 8, sha256: "a".repeat(64) }) };
  });

  assert.equal(result.text, "The command failed with exit code 1, then README.md was read.");
  assert.deepEqual(hostCalls, [
    { toolName: "runCommand", arguments: operations[0].arguments },
    { toolName: "readFile", arguments: operations[1].arguments },
  ]);
  assert.equal(bodies.length, 3);
  for (const body of bodies) assert.equal(body.parallel_tool_calls, false);
  for (const body of bodies) {
    assert.equal(body.chat_template_kwargs, undefined);
  }

  const messages = (body: Record<string, unknown>) => body.messages as { role: string;
    content?: string; tool_call_id?: string; tool_calls?: { id: string; function: { name: string } }[] }[];
  for (const [body, operation] of [[bodies[1], operations[0]], [bodies[2], operations[1]]] as const) {
    const pair = messages(body);
    assert(pair.some(message => message.role === "assistant"
      && message.tool_calls?.some(call => call.id === operation.id && call.function.name === operation.name)));
    assert(pair.some(message => message.role === "tool" && message.tool_call_id === operation.id));
  }
  const commandResult = messages(bodies[1]).find(message => message.role === "tool"
    && message.tool_call_id === operations[0].id);
  assert.deepEqual(JSON.parse(commandResult?.content ?? ""), { success: false, output: commandReceipt });
});

test("streamed server error after a command receipt keeps the receipt singular and maps to a safe diagnostic", async context => {
  const bodies: Record<string, unknown>[] = [];
  let commandExecutions = 0;
  const providerDetail = "untrusted upstream stream detail";
  const server = createServer((request, response) => {
    let input = "";
    request.setEncoding("utf8");
    request.on("data", chunk => { input += chunk; });
    request.on("end", () => {
      bodies.push(JSON.parse(input));
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (bodies.length === 1) {
        response.write(`data: ${JSON.stringify({
          id: "example-legacy-qwen-error-fixture", object: "chat.completion.chunk", created: 1,
          model: "example-legacy-qwen3.8:27b", choices: [{ index: 0, delta: { role: "assistant",
            tool_calls: [{ index: 0, id: "fusion_runCommand-1", type: "function",
              function: { name: "runCommand", arguments: JSON.stringify({ path: ".", command: "false", timeoutSeconds: 10 }) } }] },
            finish_reason: null }],
        })}\n\n`);
        response.write(`data: ${JSON.stringify({ id: "example-legacy-qwen-error-fixture",
          object: "chat.completion.chunk", created: 1, model: "example-legacy-qwen3.8:27b",
          choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] })}\n\n`);
        response.end("data: [DONE]\n\n");
      } else {
        response.write(`data: ${JSON.stringify({ error: {
          message: providerDetail, type: "server_error", param: null, code: "server_error",
        } })}\n\n`);
        response.end("data: [DONE]\n\n");
      }
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => { server.closeAllConnections(); server.close(); });
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "example-legacy-qwen-stream-error",
    prompt: "Run the check.", history: [], provider: { kind: "litellm",
      providerId: "local.litellm", modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${address.port}/v1` }, timeoutMs: 5000,
    maxOutputTokens: 8192, workspace: { version: 1,
      grantId: "12345678-1234-1234-1234-123456789abc", tools: ["runCommand"] },
  };
  let caught: unknown;
  try {
    await generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {}, async () => {
      commandExecutions += 1;
      return { success: false, output: JSON.stringify({ status: "completed", output: "", exitCode: 1,
        truncated: false, timedOut: false, cancelled: false, launched: true,
        cleanupIncomplete: false, workspaceChanged: false, message: "Command finished." }) };
    });
  } catch (error) { caught = error; }

  assert.equal(commandExecutions, 1, "Fusion must not replay a command after an ambiguous streamed failure");
  assert.equal(bodies.length, 2);
  const secondMessages = bodies[1].messages as { role: string; tool_call_id?: string }[];
  assert(secondMessages.some(message => message.role === "tool" && message.tool_call_id === "fusion_runCommand-1"));
  const diagnostic = nativeFailureDiagnostic(caught);
  assert.equal(diagnostic.code, "provider-unavailable");
  assert.equal(JSON.stringify(diagnostic).includes(providerDetail), false);
});
