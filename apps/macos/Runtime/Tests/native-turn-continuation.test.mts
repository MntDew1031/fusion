import assert from "node:assert/strict";
import { createServer, type ServerResponse } from "node:http";
import { test, type TestContext } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic, NativeDiagnosticError } from "../diagnostics";
import type { GenerateRequest } from "../protocol";

type Step = { text?: string; reasoning?: string; finish?: string; name?: string; args?: unknown; status?: number; hang?: boolean; trailingError?: boolean };
async function fixture(context: TestContext, steps: Step[]) {
  const bodies: Record<string, any>[] = [];
  const calls: string[] = [];
  const deltas: string[] = [];
  const cancellation = new AbortController();
  const frame = (delta: unknown, finish: string | null) => `data: ${JSON.stringify({
    id: "75b-loopback", object: "chat.completion.chunk", created: 1, model: "fixture",
    choices: [{ index: 0, delta, finish_reason: finish }],
  })}\n\n`;
  const server = createServer((incoming, response: ServerResponse) => {
    let body = "";
    incoming.setEncoding("utf8");
    incoming.on("data", chunk => { body += chunk; });
    incoming.on("end", () => {
      bodies.push(JSON.parse(body));
      const step = steps[bodies.length - 1];
      if (!step || step.status) { response.writeHead(step?.status ?? 500); response.end("fixture error"); return; }
      response.writeHead(200, { "content-type": "text/event-stream" });
      if (step.reasoning) response.write(frame({ reasoning_content: step.reasoning }, null));
      if (step.text) response.write(frame({ content: step.text }, null));
      if (step.name) response.write(frame({ tool_calls: [{ index: 0, id: `call-${bodies.length}`, type: "function",
        function: { name: step.name, arguments: typeof step.args === "string" ? step.args : JSON.stringify(step.args) } }] }, null));
      if (step.hang) { cancellation.abort(new Error("Fixture user Stop.")); return; }
      response.write(frame({}, step.finish ?? (step.name ? "tool_calls" : "stop")));
      if (step.trailingError) response.write(`data: ${JSON.stringify({ error: { type: "server_error", code: "server_error", message: "Synthetic trailing error." } })}\n\n`);
      response.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => { server.closeAllConnections(); server.close(); });
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "continuation-fixture", prompt: "Read the fixture and finish.", history: [],
    provider: { kind: "litellm", providerId: "fixture", modelId: "fixture", baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5000, maxOutputTokens: 128, maxTurnOutputTokens: 128,
    contextPolicy: { version: 1, capacityTokens: 65536, outputReserveTokens: 128,
      capacityProvenance: "manual", accountingPolicy: "estimated-openai-compatible-body-v1" },
    workspace: { version: 1, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["readFile"] } };
  const run = (followUp = false) => generateNativeLocalResponse(followUp ? { ...request, requestId: "follow-up-fixture" } : request,
    followUp ? AbortSignal.timeout(5000) : AbortSignal.any([cancellation.signal, AbortSignal.timeout(5000)]), async (text, kind) => { if (!kind) deltas.push(text); }, async call => {
      calls.push(call.arguments.path);
      return { success: true, output: JSON.stringify({ path: call.arguments.path, text: "fixture", byteCount: 7, sha256: "a".repeat(64) }) };
    });
  return { bodies, calls, deltas, request, run };
}

for (const invalid of ["schema", "json", "unknown-name"] as const) {
  test(`75B F1 one invalid ${invalid} call recovers without host execution`, async context => {
    const f = await fixture(context, [
      { name: invalid === "unknown-name" ? "inventedTool" : "readFile", args: invalid === "json" ? "{" : { path: 42 } },
      { name: "readFile", args: { path: "fixture.txt" } }, { text: "Done." },
    ]);
    assert.equal((await f.run()).text, "Done.");
    assert.deepEqual(f.calls, ["fixture.txt"]);
    assert.equal(f.bodies.length, 3);
    assert(f.bodies[1].messages.some((message: any) => message.role === "tool" && message.tool_call_id === "call-1"));
  });
}

test("75B F1 third consecutive invalid call stops with the exact fixed message", async context => {
  const f = await fixture(context, Array.from({ length: 4 }, () => ({ name: "readFile", args: { path: 42 } })));
  await assert.rejects(f.run(), error => nativeFailureDiagnostic(error).message === "Fusion stopped this turn after the model sent 3 invalid tool calls.");
  assert.equal(f.bodies.length, 3);
  assert.deepEqual(f.calls, []);
});

test("77A1 two corrections can succeed across separate tool steps", async context => {
  const bad = { name: "readFile", args: { path: 42 } };
  const f = await fixture(context, [bad, { name: "readFile", args: { path: "fixture.txt" } }, bad, { text: "Done." }]);
  assert.equal((await f.run()).text, "Done.");
  assert.deepEqual(f.calls, ["fixture.txt"]);
  assert.equal(f.bodies.length, 4);
});

test("75B F1 a text length continuation does not reset an invalid-call streak", async context => {
  const bad = { name: "readFile", args: { path: 42 } };
  const f = await fixture(context, [bad, bad, { text: "Still working. ", finish: "length" }, bad]);
  await assert.rejects(f.run(), error => nativeFailureDiagnostic(error).code === "provider-tool-invalid-streak");
  assert.equal(f.bodies.length, 4);
  assert.deepEqual(f.calls, []);
});

test("75B F2/F3 ten length continuations preserve one answer and accepted calls beyond the old output allowance", async context => {
  const parts = Array.from({ length: 10 }, (_, index) =>
    `Part ${index}: this unique synthetic continuation preserves the current answer and does not repeat the completed fixture read. `);
  const f = await fixture(context, [{ name: "readFile", args: { path: "fixture.txt" } },
    ...parts.map(text => ({ text, finish: "length" })), { text: "Finished." }]);
  const result = await f.run();
  assert.equal(result.finishReason, "stop");
  assert.equal(result.text, parts.join("") + "Finished.");
  assert.equal(f.deltas.join(""), result.text);
  assert(Buffer.byteLength(result.text, "utf8") > 128 * 4 * 2, "physical output exceeds twice the old turn allowance at four bytes per token");
  assert.equal(f.bodies.length, 12);
  assert.deepEqual(f.calls, ["fixture.txt"]);
  for (const body of f.bodies) assert.equal(Object.hasOwn(body, "max_tokens"), false);
  const lastMessages = JSON.stringify(f.bodies.at(-1).messages);
  for (const part of parts) assert.equal(lastMessages.split(part).length - 1, 1);
});

test("75B F2 Stop during a continuation cancels without another POST", async context => {
  const f = await fixture(context, [{ text: "Kept. ", finish: "length" }, { hang: true }, { text: "Must not run." }]);
  await assert.rejects(f.run());
  assert.deepEqual(f.deltas, ["Kept. "]);
  assert.equal(f.bodies.length, 2);
});

test("75B F2 a real HTTP error after length remains terminal and is never replayed", async context => {
  const f = await fixture(context, [{ text: "Kept. ", finish: "length" }, { status: 503 }, { text: "Must not run." }]);
  await assert.rejects(f.run(), error => nativeFailureDiagnostic(error).code === "provider-unavailable");
  assert.deepEqual(f.deltas, ["Kept. "]);
  assert.equal(f.bodies.length, 2);
});

test("75B F2 a reasoning-only length stop continues to the answer", async context => {
  const f = await fixture(context, [{ reasoning: "Considering the synthetic fixture.", finish: "length" }, { text: "Done." }]);
  assert.equal((await f.run()).text, "Done.");
  assert.deepEqual(f.deltas, ["Done."]);
  assert.equal(f.bodies.length, 2);
  assert.notDeepEqual(f.bodies[1].messages, f.bodies[0].messages, "continuation must not replay the original prompt");
});

test("75B F2 plain chat continues an empty length response to a normal stop", async context => {
  const f = await fixture(context, [{ finish: "length" }, { text: "Done." }]);
  delete f.request.workspace;
  assert.equal((await f.run()).text, "Done.");
  assert.equal(f.bodies.length, 2);
  assert.notDeepEqual(f.bodies[1].messages, f.bodies[0].messages, "empty length continuation must carry explicit continuation state");
});

test("75B F2 repeated reasoning continuations keep context markers and original prefixes intact", async context => {
  const f = await fixture(context, [{ reasoning: "First synthetic thought.", finish: "length" },
    { reasoning: "Second synthetic thought.", finish: "length" }, { text: "Beginning. ", finish: "length" }, { text: "Done." }]);
  assert.equal((await f.run()).text, "Beginning. Done.");
  for (let index = 1; index < f.bodies.length; index++) {
    const prior = f.bodies[index - 1].messages.filter((message: any) => message.role !== "system");
    assert.deepEqual(f.bodies[index].messages.filter((message: any) => message.role !== "system").slice(0, prior.length), prior);
  }
  assert.match(JSON.stringify(f.bodies.at(-1)!.messages), /Fusion continuation 2/);
  assert(f.bodies.at(-1)!.messages.filter((message: any) => message.content?.includes("Fusion continuation"))
    .every((message: any) => message.role === "system"));
});

test("75B F2 length interrupted inside invalid tool JSON continues without executing the invalid call", async context => {
  const f = await fixture(context, [{ name: "readFile", args: '{"path":', finish: "length" },
    { name: "readFile", args: { path: "fixture.txt" } }, { text: "Done." }]);
  assert.equal((await f.run()).text, "Done.");
  assert.deepEqual(f.calls, ["fixture.txt"]);
  assert.equal(f.bodies.length, 3);
});

for (const reasoning of [false, true]) {
  test(`75B F2 trailing server error after ${reasoning ? "reasoning" : "text"} length prevents continuation`, async context => {
    const f = await fixture(context, [{ ...(reasoning ? { reasoning: "Synthetic thought." } : { text: "Kept." }),
      finish: "length", trailingError: true }, { text: "Must not send." }]);
    await assert.rejects(f.run(), error => nativeFailureDiagnostic(error).code === "provider-unavailable");
    assert.equal(f.bodies.length, 1);
    assert.deepEqual(f.calls, []);
  });
}

test("75B F3 input context-fit rejection still prevents every provider POST", async context => {
  const f = await fixture(context, [{ text: "Must not send." }]);
  f.request.contextPolicy!.capacityTokens = 4096;
  f.request.prompt = "Too much synthetic input. ".repeat(2000);
  await assert.rejects(f.run(), error => error instanceof NativeDiagnosticError
    && error.code === "provider-newest-input-too-large"
    && nativeFailureDiagnostic(error).code === "provider-newest-input-too-large");
  assert.equal(f.bodies.length, 0);
});

for (const terminal of ["invalid-streak", "length", "old-budget", "stop"] as const) {
  test(`75B F5 one fresh runtime Send after ${terminal} produces exactly one new POST`, async context => {
    const before: Step[] = terminal === "invalid-streak"
      ? Array.from({ length: 3 }, () => ({ name: "readFile", args: { path: 42 } }))
      : terminal === "stop" ? [{ text: "Kept. ", finish: "length" }, { hang: true }]
      : terminal === "old-budget" ? [{ name: "readFile", args: { path: "fixture.txt" } }, { text: "Done." }]
      : [{ text: "Part. ", finish: "length" }, { text: "Done." }];
    const f = await fixture(context, [...before, { text: "Fresh answer." }]);
    if (terminal === "invalid-streak" || terminal === "stop") await assert.rejects(f.run());
    else await f.run();
    const posts = f.bodies.length;
    assert.equal((await f.run(true)).text, "Fresh answer.");
    assert.equal(f.bodies.length, posts + 1);
    assert.equal(f.bodies.at(-1)!.messages.filter((message: any) => message.role === "user").length, 1);
  });
}
