import assert from "node:assert/strict";
import { createServer, type ServerResponse } from "node:http";
import { test, type TestContext } from "node:test";
import { createNativeProviderModel } from "../../../../src/mastra/native-model";
import { nativeFailureDiagnostic } from "../diagnostics";
import { generateNativeLocalResponse } from "../mastra-engine";
import type { GenerateRequest } from "../protocol";

type Mode = "validated-flag" | "litellm-flag" | "vllm-disabled" | "no-tools" | "other-bad-request" | "context-overflow";
type WireBody = {
  tools?: { type: string; function: { name: string; strict?: boolean;
    parameters: { type: string; properties: { path: { type: string } }; required: string[] } } }[];
  tool_choice?: unknown;
  parallel_tool_calls?: unknown;
  messages: { role: string; content?: string; tool_call_id?: string }[];
};

function reject(response: ServerResponse, error: { type: string; message: string; param?: string; code?: string | number }) {
  response.writeHead(400, { "content-type": "application/json" });
  response.end(JSON.stringify({ error }));
}

function answer(response: ServerResponse, callTool: boolean) {
  const tool = { index: 0, id: "fixture-read-1", type: "function",
    function: { name: "readFile", arguments: JSON.stringify({ path: "fixture.txt" }) } };
  const chunk = (delta: object, finish: string | null) => "data: " + JSON.stringify({
    id: "compatibility-fixture", object: "chat.completion.chunk", created: 1, model: "fixture-model",
    choices: [{ index: 0, delta, finish_reason: finish }],
  }) + "\n\n";
  response.writeHead(200, { "content-type": "text/event-stream" });
  response.write(chunk(callTool ? { tool_calls: [tool] } : { content: "Fixture response." }, null));
  response.write(chunk({}, callTool ? "tool_calls" : "stop"));
  response.end("data: [DONE]\n\n");
}

async function fixture(context: TestContext, mode: Mode) {
  const bodies: WireBody[] = [];
  const calls: unknown[] = [];
  const server = createServer(async (incoming, response) => {
    let bodyText = "";
    incoming.setEncoding("utf8");
    for await (const chunk of incoming) bodyText += chunk;
    assert.equal(incoming.url, "/v1/chat/completions");
    const body: WireBody = JSON.parse(bodyText);
    bodies.push(body);
    if (!body.tools?.length) { answer(response, false); return; }
    const [tool] = body.tools;
    if (body.tools.length !== 1 || tool?.type !== "function" || tool.function.name !== "readFile"
      || tool.function.strict !== undefined || tool.function.parameters.type !== "object"
      || tool.function.parameters.properties.path.type !== "string"
      || !tool.function.parameters.required.includes("path") || body.tool_choice !== "auto") {
      reject(response, { type: "invalid_request_error", param: "tools", message: "Invalid fixture function declaration." });
      return;
    }
    if (mode === "vllm-disabled") {
      reject(response, { type: "BadRequestError", code: 400,
        message: '"auto" tool choice requires --enable-auto-tool-choice and --tool-call-parser to be set' });
    } else if (mode === "no-tools") {
      reject(response, { type: "invalid_request_error", code: "tools_not_supported", param: "tools",
        message: "Untrusted fixture provider wording." });
    } else if (mode === "other-bad-request") {
      reject(response, { type: "invalid_request_error", message: "Unrelated fixture rejection." });
    } else if (mode === "context-overflow") {
      reject(response, { type: "invalid_request_error", code: "context_length_exceeded",
        param: "parallel_tool_calls", message: "Fixture context limit." });
    } else if (Object.hasOwn(body, "parallel_tool_calls")) {
      context.diagnostic(`Wire body rejected: parallel_tool_calls=${body.parallel_tool_calls}, tool_choice=auto, tool=readFile, strict absent`);
      reject(response, mode === "validated-flag"
        ? { type: "invalid_request_error", code: "unsupported_parameter", param: "parallel_tool_calls",
          message: "This parameter is unsupported by the fixture backend." }
        : { type: "invalid_request_error", code: "400",
          message: "litellm.UnsupportedParamsError: fixture does not support parameters: ['parallel_tool_calls'], for model=fixture-model." });
    } else {
      answer(response, !body.messages.some(message => message.role === "tool"));
    }
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => { server.closeAllConnections(); server.close(); });
  const address = server.address();
  assert(address && typeof address === "object");
  const run = (withProject: boolean) => {
    const request: GenerateRequest = { type: "generate", requestId: "compatible-tool-fixture",
      prompt: "Read the synthetic fixture.", history: [], timeoutMs: 5000, maxOutputTokens: 128,
      provider: { kind: mode === "litellm-flag" ? "litellm" : "custom", providerId: "fixture",
        modelId: "fixture-model", baseUrl: `http://127.0.0.1:${address.port}/v1` },
      ...(withProject ? { workspace: { version: 1, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["readFile"] } } : {}),
    };
    return generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {}, async call => {
      calls.push(call.arguments.path);
      return { success: true, output: JSON.stringify({
        path: "fixture.txt", text: "fixture\n", byteCount: 8, sha256: "a".repeat(64),
      }) };
    });
  };
  return { run, bodies, calls };
}

for (const mode of ["validated-flag", "litellm-flag"] as const) {
  test(`77G ${mode} rejection omits only the serial hint and completes a project tool round trip`, async context => {
    const { run, bodies, calls } = await fixture(context, mode);
    assert.equal((await run(false)).text, "Fixture response.");
    assert.equal(bodies[0].tools, undefined);
    assert.equal((await run(true)).text, "Fixture response.");
    assert.equal(bodies.length, 4, "plain chat, one rejection, one shaped request, one tool-result continuation");
    const [, { parallel_tool_calls: flag, ...sameBody }, corrected, continuation] = bodies;
    assert.equal(flag, false);
    assert.deepEqual(corrected, sameBody);
    assert.equal(Object.hasOwn(continuation, "parallel_tool_calls"), false);
    assert(continuation.messages.some(message => message.role === "tool" && message.tool_call_id === "fixture-read-1"
      && message.content?.includes("fixture.txt")));
    assert.deepEqual(calls, ["fixture.txt"]);
  });
}

for (const [mode, expectedCode] of [
  ["vllm-disabled", "provider-tools-unsupported"],
  ["no-tools", "provider-tools-unsupported"],
  ["other-bad-request", "provider-request-rejected"],
  ["context-overflow", "provider-context-exceeded"],
] as const) {
  test(`77G ${mode} stops after one tool request and presents a fixed diagnostic`, async context => {
    const { run, bodies, calls } = await fixture(context, mode);
    await assert.rejects(run(true), error => {
      const diagnostic = nativeFailureDiagnostic(error);
      assert.equal(diagnostic.code, expectedCode);
      if (expectedCode === "provider-tools-unsupported") {
        assert.equal(diagnostic.message, "This server doesn't support tools. Turn on tool calling or use chat only.");
      }
      return true;
    });
    assert.equal(bodies.length, 1);
    assert.deepEqual(calls, []);
  });
}

test("77G api.openai.com keeps the serial hint and its original rejection", async () => {
  const bodies: WireBody[] = [];
  const model = createNativeProviderModel({ kind: "openai", providerId: "fixture",
    modelId: "fixture-model", baseUrl: "https://api.openai.com/v1" }, {
    transport: async (input, init) => {
      assert.equal(input, "https://api.openai.com/v1/chat/completions");
      bodies.push(JSON.parse(String(init?.body)));
      return Response.json({ error: { type: "invalid_request_error", code: "unsupported_parameter",
        param: "parallel_tool_calls", message: "Synthetic OpenAI rejection." } }, { status: 400 });
    },
  });
  await assert.rejects(model.doStream({ prompt: [{ role: "user", content: [{ type: "text", text: "Fixture." }] }],
    toolChoice: { type: "auto" }, tools: [{ type: "function", name: "readFile",
      inputSchema: { type: "object", properties: { path: { type: "string" } }, required: ["path"] } }] }),
  error => nativeFailureDiagnostic(error).code === "provider-tool-choice-rejected");
  assert.equal(bodies.length, 1);
  assert.equal(bodies[0].parallel_tool_calls, false);
  assert.equal(bodies[0].tool_choice, "auto");
});
