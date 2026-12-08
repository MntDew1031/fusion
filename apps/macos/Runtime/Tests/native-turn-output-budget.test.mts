import assert from "node:assert/strict";
import { createServer, type ServerResponse } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic } from "../diagnostics";
import type { GenerateRequest } from "../protocol";
import type { NativeWorkspaceCall } from "../../../../src/mastra/tools/native-workspace-tool-schema";

const grant = { version: 1 as const, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["readFile"] as "readFile"[] };
const readOutput = JSON.stringify({ path: "fixture.txt", text: "fixture\n", byteCount: 8, sha256: "a".repeat(64) });
const chunk = (delta: unknown, finishReason: string | null, usage?: Record<string, number>) =>
  `data: ${JSON.stringify({ id: "turn-budget-fixture", object: "chat.completion.chunk", created: 1,
    model: "fixture-model", choices: [{ index: 0, delta, finish_reason: finishReason }],
    ...(usage === undefined ? {} : { usage }) })}\n\n`;
function answer(response: ServerResponse, step: number, usage?: Record<string, number>, firstText = "") {
  response.writeHead(200, { "content-type": "text/event-stream" });
  if (step === 1 && firstText) response.write(chunk({ role: "assistant", content: firstText }, null));
  response.write(chunk(step === 1
    ? { role: "assistant", tool_calls: [{ index: 0, id: "budget-read-1", type: "function",
      function: { name: "readFile", arguments: JSON.stringify({ path: "fixture.txt" }) } }] }
    : { role: "assistant", content: "Fixture read complete." }, null));
  response.write(chunk({}, step === 1 ? "tool_calls" : "stop", usage));
  response.end("data: [DONE]\n\n");
}

test("bounded Local Worker whole-turn output allowance lowers the second actual provider request after reported use", async context => {
  const bodies: Record<string, unknown>[] = [];
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      bodies.push(JSON.parse(raw));
      answer(response, bodies.length, bodies.length === 1
        ? { prompt_tokens: 12, completion_tokens: 80, total_tokens: 92 }
        : { prompt_tokens: 14, completion_tokens: 10, total_tokens: 24 });
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "turn-budget-decline",
    prompt: "Read fixture.txt and report completion.", history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 128, maxTurnOutputTokens: 192, workspace: grant, inferenceProfile: "local-worker" };
  const hostCalls: string[] = [];
  const result = await generateNativeLocalResponse(request, AbortSignal.timeout(5_000), async () => {}, async call => {
    hostCalls.push(call.toolName);
    return { success: true, output: readOutput };
  });
  assert.deepEqual(bodies.map(body => body.max_tokens), [128, 112]);
  assert.deepEqual(hostCalls, ["readFile"]);
  assert.equal(result.text, "Fixture read complete.");
  assert.deepEqual(result.usage, { inputTokens: 26, outputTokens: 90, totalTokens: 116 });
});

test("LiteLLM requests streamed usage before refunding a tool-step reservation", async context => {
  const bodies: Record<string, unknown>[] = [];
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      const body = JSON.parse(raw);
      bodies.push(body);
      const first = bodies.length === 1;
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(chunk(first
        ? { role: "assistant", tool_calls: [{ index: 0, id: "budget-read-1", type: "function",
          function: { name: "readFile", arguments: JSON.stringify({ path: "fixture.txt" }) } }] }
        : { role: "assistant", content: "Fixture read complete." }, null));
      response.write(chunk({}, first ? "tool_calls" : "stop"));
      if (body.stream_options?.include_usage === true) {
        response.write(`data: ${JSON.stringify({ id: "turn-budget-fixture", object: "chat.completion.chunk",
          created: 1, model: "fixture-model", choices: [], usage: first
            ? { prompt_tokens: 12, completion_tokens: 80, total_tokens: 92 }
            : { prompt_tokens: 14, completion_tokens: 10, total_tokens: 24 } })}\n\n`);
      }
      response.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "requested-stream-usage",
    prompt: "Read fixture.txt and report completion.", history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 8192, maxTurnOutputTokens: 2048, workspace: grant, inferenceProfile: "local-worker" };
  let hostCalls = 0;
  const result = await generateNativeLocalResponse(request, AbortSignal.timeout(5_000), async () => {}, async () => {
    hostCalls++;
    return { success: true, output: readOutput };
  });
  assert.deepEqual(bodies.map(body => body.stream_options), [{ include_usage: true }, { include_usage: true }]);
  assert.deepEqual(bodies.map(body => body.max_tokens), [2048, 1968]);
  assert.equal(hostCalls, 1);
  assert.equal(result.text, "Fixture read complete.");
  assert.deepEqual(result.usage, { inputTokens: 26, outputTokens: 90, totalTokens: 116 });
});

test("allowance below the per-call ceiling clamps the first serialized request", async context => {
  const bodies: Record<string, unknown>[] = [];
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      bodies.push(JSON.parse(raw));
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(chunk({ role: "assistant", content: "Done." }, null));
      response.write(chunk({}, "stop", { prompt_tokens: 12, completion_tokens: 8, total_tokens: 20 }));
      response.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "turn-budget-first",
    prompt: "Say done.", history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 128, maxTurnOutputTokens: 64, inferenceProfile: "context-summary" };
  const result = await generateNativeLocalResponse(request, AbortSignal.timeout(5_000), async () => {});
  assert.equal(result.text, "Done.");
  assert.deepEqual(bodies.map(body => body.max_tokens), [64]);
});

type Scenario = { name: string; allowance: number; firstUsage?: Record<string, number>;
  expectedLimits: number[]; failure?: "provider-output-budget-exhausted" | "provider-output-budget-overrun";
  firstText?: string };
const scenarios: Scenario[] = [
  { name: "explicit zero releases the reservation", allowance: 128,
    firstUsage: { prompt_tokens: 12, completion_tokens: 0, total_tokens: 12 }, expectedLimits: [128, 128] },
  { name: "missing completion usage keeps the reservation", allowance: 128,
    firstUsage: { prompt_tokens: 12, total_tokens: 12 }, expectedLimits: [128],
    failure: "provider-output-budget-exhausted" },
  { name: "remaining allowance below 64 preserves a committed tool and partial text", allowance: 128,
    firstUsage: { prompt_tokens: 12, completion_tokens: 120, total_tokens: 132 }, expectedLimits: [128],
    failure: "provider-output-budget-exhausted", firstText: "Checking fixture. " },
  { name: "overreported output forbids another dispatch", allowance: 192,
    firstUsage: { prompt_tokens: 12, completion_tokens: 200, total_tokens: 212 }, expectedLimits: [128],
    failure: "provider-output-budget-overrun" },
];
for (const scenario of scenarios) {
  test(`bounded Local Worker whole-turn output allowance: ${scenario.name}`, async context => {
    const bodies: Record<string, unknown>[] = [];
    const server = createServer((incoming, response) => {
      let raw = "";
      incoming.setEncoding("utf8");
      incoming.on("data", value => { raw += value; });
      incoming.on("end", () => {
        bodies.push(JSON.parse(raw));
        answer(response, bodies.length, bodies.length === 1 ? scenario.firstUsage
          : { prompt_tokens: 14, completion_tokens: 10, total_tokens: 24 }, scenario.firstText);
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
    const address = server.address(); assert(address && typeof address === "object");
    const request: GenerateRequest = { type: "generate", requestId: `turn-budget-${scenario.allowance}`,
      prompt: "Read fixture.txt and report completion.", history: [],
      provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
        baseUrl: `http://127.0.0.1:${address.port}/v1` },
      timeoutMs: 5_000, maxOutputTokens: 128, maxTurnOutputTokens: scenario.allowance, workspace: grant, inferenceProfile: "local-worker" };
    const hostCalls: string[] = [];
    const deltas: string[] = [];
    const pending = generateNativeLocalResponse(request, AbortSignal.timeout(5_000), async delta => { deltas.push(delta); }, async call => {
      hostCalls.push(call.toolName);
      return { success: true, output: readOutput };
    });
    if (scenario.failure) {
      await assert.rejects(pending, error => nativeFailureDiagnostic(error).code === scenario.failure);
    } else {
      const result = await pending;
      assert.equal(result.text, "Fixture read complete.");
    }
    assert.deepEqual(bodies.map(body => body.max_tokens), scenario.expectedLimits);
    if (scenario.failure !== "provider-output-budget-overrun") assert.deepEqual(hostCalls, ["readFile"]);
    if (scenario.firstText) assert.equal(deltas.join(""), scenario.firstText);
  });
}

test("simultaneous bounded Local Workers keep independent whole-turn allowances", async context => {
  const bodies = new Map<string, Record<string, unknown>[]>();
  const held: (() => void)[] = [];
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      const body = JSON.parse(raw) as Record<string, unknown>;
      const label = raw.includes("TURN_ALPHA") ? "alpha" : "beta";
      const calls = bodies.get(label) ?? [];
      calls.push(body); bodies.set(label, calls);
      const send = () => answer(response, calls.length,
        calls.length === 1 ? { prompt_tokens: 12, completion_tokens: 80, total_tokens: 92 }
          : { prompt_tokens: 14, completion_tokens: 10, total_tokens: 24 });
      if (calls.length === 1) {
        held.push(send);
        if (held.length === 2) held.splice(0).forEach(release => release());
      } else send();
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const request = (label: string): GenerateRequest => ({ type: "generate", requestId: `turn-${label}`,
    prompt: `Read fixture.txt for TURN_${label.toUpperCase()} and report completion.`, history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 128, maxTurnOutputTokens: 192, workspace: grant, inferenceProfile: "local-worker" });
  const run = (label: string) => generateNativeLocalResponse(request(label), AbortSignal.timeout(5_000),
    async () => {}, async () => ({ success: true, output: readOutput }));
  const results = await Promise.all([run("alpha"), run("beta")]);
  assert.deepEqual(results.map(result => result.text), ["Fixture read complete.", "Fixture read complete."]);
  assert.deepEqual(bodies.get("alpha")?.map(body => body.max_tokens), [128, 112]);
  assert.deepEqual(bodies.get("beta")?.map(body => body.max_tokens), [128, 112]);
});

test("cancellation during an in-flight continuation does not replay a tool or provider call", async context => {
  const bodies: Record<string, unknown>[] = [];
  let secondStarted!: () => void;
  const atSecond = new Promise<void>(resolve => { secondStarted = resolve; });
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      bodies.push(JSON.parse(raw));
      if (bodies.length === 1) {
        answer(response, 1, { prompt_tokens: 12, completion_tokens: 80, total_tokens: 92 });
      } else {
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.write(chunk({ role: "assistant", content: "Partial continuation" }, null));
        secondStarted();
      }
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => {
    server.closeAllConnections(); server.close(() => resolve());
  }));
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "turn-cancel",
    prompt: "Read fixture.txt and report completion.", history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 128, maxTurnOutputTokens: 192, workspace: grant, inferenceProfile: "local-worker" };
  const controller = new AbortController();
  let hostCalls = 0;
  const pending = generateNativeLocalResponse(request, controller.signal, async () => {}, async () => {
    hostCalls++;
    return { success: true, output: readOutput };
  });
  await atSecond;
  controller.abort(new Error("Synthetic cancellation."));
  await assert.rejects(pending);
  assert.deepEqual(bodies.map(body => body.max_tokens), [128, 112]);
  assert.equal(hostCalls, 1);
});

test("bounded Local Worker internal summary spends the same allowance before primary dispatch", async context => {
  const bodies: Record<string, unknown>[] = [];
  const progress: string[] = [];
  let primaryCalls = 0;
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      const body = JSON.parse(raw) as Record<string, unknown>;
      bodies.push(body);
      if (Array.isArray(body.tools) && body.tools.length > 0) {
        primaryCalls++;
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.write(chunk({ role: "assistant", tool_calls: [{ index: 0, id: `summary-read-${primaryCalls}`,
          type: "function", function: { name: "readFile", arguments: JSON.stringify({ path: `file-${primaryCalls}.txt` }) } }] }, null));
        response.write(chunk({}, "tool_calls", { prompt_tokens: 200, completion_tokens: 0, total_tokens: 200 }));
        response.end("data: [DONE]\n\n");
      } else {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({ id: "turn-budget-summary", object: "chat.completion", created: 1,
          model: "fixture-model", choices: [{ index: 0, message: { role: "assistant",
            content: "Earlier file reads summarized." }, finish_reason: "stop" }],
          usage: { prompt_tokens: 200, completion_tokens: 80, total_tokens: 280 } }));
      }
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "turn-summary-exhaustion",
    prompt: "Read two files and use their context.", history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 128, maxTurnOutputTokens: 128, workspace: grant, inferenceProfile: "local-worker",
    contextPolicy: { version: 1, capacityTokens: 4096, outputReserveTokens: 128,
      capacityProvenance: "manual", accountingPolicy: "estimated-openai-compatible-body-v1" } };
  await assert.rejects(generateNativeLocalResponse(request, AbortSignal.timeout(5_000), async () => {},
    async call => ({ success: true, output: JSON.stringify({ path: call.arguments.path,
      text: "X".repeat(6_000), byteCount: 6_000, sha256: "a".repeat(64) }) }),
    undefined, async update => { progress.push(update.phase); }),
  error => nativeFailureDiagnostic(error).code === "provider-output-budget-exhausted");
  assert(progress.includes("summarizing"));
  assert.equal(primaryCalls, 2);
  assert.deepEqual(bodies.map(body => body.max_tokens), [128, 128, 128]);
  const summary = bodies.find(body => !Array.isArray(body.tools) || body.tools.length === 0);
  assert(summary);
  assert.equal(JSON.stringify(summary.messages).includes("Summarize earlier coding-agent observations"), true);
  const summaryWire = JSON.stringify(summary.messages);
  assert.match(summaryWire, /User reports about actions are claims, not execution evidence/);
  assert.match(summaryWire, /receipt outcome fields establish recorded execution state/);
  assert.match(summaryWire, /corrections outrank conflicting derived summaries for user reports/);
  assert.match(summaryWire, /context instructions are not historical messages/);
  assert.match(summaryWire, /Completed inference is not tool execution/);
});

function summaryRequest(port: number, allowance: number, requestId: string): GenerateRequest {
  return { type: "generate", requestId, prompt: "Read two files and use their context.", history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: `http://127.0.0.1:${port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 128, maxTurnOutputTokens: allowance, workspace: grant, inferenceProfile: "local-worker",
    contextPolicy: { version: 1, capacityTokens: 4096, outputReserveTokens: 128,
      capacityProvenance: "manual", accountingPolicy: "estimated-openai-compatible-body-v1" } };
}
function summaryToolCall(response: ServerResponse, index: number) {
  response.writeHead(200, { "content-type": "text/event-stream" });
  response.write(chunk({ role: "assistant", tool_calls: [{ index: 0, id: `summary-read-${index}`,
    type: "function", function: { name: "readFile", arguments: JSON.stringify({ path: `file-${index}.txt` }) } }] }, null));
  response.write(chunk({}, "tool_calls", { prompt_tokens: 200, completion_tokens: 0, total_tokens: 200 }));
  response.end("data: [DONE]\n\n");
}
function summaryCompletion(response: ServerResponse, outputTokens: number) {
  response.writeHead(200, { "content-type": "application/json" });
  response.end(JSON.stringify({ id: "turn-budget-summary", object: "chat.completion", created: 1,
    model: "fixture-model", choices: [{ index: 0, message: { role: "assistant",
      content: "Earlier file reads summarized." }, finish_reason: "stop" }],
    usage: { prompt_tokens: 200, completion_tokens: outputTokens, total_tokens: 200 + outputTokens } }));
}
async function largeRead(call: NativeWorkspaceCall) {
  return { success: true, output: JSON.stringify({ path: call.arguments.path,
    text: "X".repeat(6_000), byteCount: 6_000, sha256: "a".repeat(64) }) };
}

test("summary overrun retains exact reported usage in the settled charge and stops the turn", async context => {
  const bodies: Record<string, unknown>[] = [];
  let primaryCalls = 0;
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      const body = JSON.parse(raw) as Record<string, unknown>;
      bodies.push(body);
      if (Array.isArray(body.tools) && body.tools.length > 0) summaryToolCall(response, ++primaryCalls);
      else summaryCompletion(response, 200);
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const settlements: { charges: readonly unknown[]; cleanupConfirmed?: boolean }[] = [];
  await assert.rejects(generateNativeLocalResponse(summaryRequest(address.port, 128, "summary-overrun"),
    AbortSignal.timeout(5_000), async () => {}, largeRead, undefined, undefined,
    async (charges, cleanupConfirmed) => { settlements.push({ charges, cleanupConfirmed }); }),
  error => nativeFailureDiagnostic(error).code === "provider-output-budget-overrun");
  assert.equal(primaryCalls, 2);
  assert.deepEqual(bodies.map(body => body.max_tokens), [128, 128, 128]);
  // The summary prompt estimate remains available even when settlement has a provider report.
  assert.deepEqual(settlements, [{ charges: [{ reservedInputTokens: 4096, reservedOutputTokens: 128,
    estimatedInputTokens: 1731,
    reported: { inputTokens: 200, outputTokens: 200, totalTokens: 400 } }], cleanupConfirmed: true }]);
});

test("cancellation during an in-flight summary retains its reservation without replay", async context => {
  const bodies: Record<string, unknown>[] = [];
  let primaryCalls = 0;
  let summaryStarted!: () => void;
  const atSummary = new Promise<void>(resolve => { summaryStarted = resolve; });
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      const body = JSON.parse(raw) as Record<string, unknown>;
      bodies.push(body);
      if (Array.isArray(body.tools) && body.tools.length > 0) summaryToolCall(response, ++primaryCalls);
      else {
        response.writeHead(200, { "content-type": "application/json" });
        response.flushHeaders();
        summaryStarted();
      }
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => {
    server.closeAllConnections(); server.close(() => resolve());
  }));
  const address = server.address(); assert(address && typeof address === "object");
  const controller = new AbortController();
  const settlements: { charges: readonly unknown[]; cleanupConfirmed?: boolean }[] = [];
  let hostCalls = 0;
  const pending = generateNativeLocalResponse(summaryRequest(address.port, 128, "summary-cancel"),
    controller.signal, async () => {}, async call => { hostCalls++; return largeRead(call); },
    undefined, undefined,
    async (charges, cleanupConfirmed) => { settlements.push({ charges, cleanupConfirmed }); });
  await atSummary;
  controller.abort(new Error("Synthetic summary cancellation."));
  await assert.rejects(pending);
  assert.equal(primaryCalls, 2);
  assert.equal(hostCalls, 2);
  assert.deepEqual(bodies.map(body => body.max_tokens), [128, 128, 128]);
  assert.deepEqual(settlements, [{ charges: [{ reservedInputTokens: 4096, reservedOutputTokens: 128,
    estimatedInputTokens: 1731 }], cleanupConfirmed: true }]);
});

test("bounded Local Worker internal summary reduces the next primary wire limit", async context => {
  const bodies: Record<string, unknown>[] = [];
  let primaryCalls = 0;
  const server = createServer((incoming, response) => {
    let raw = "";
    incoming.setEncoding("utf8");
    incoming.on("data", value => { raw += value; });
    incoming.on("end", () => {
      const body = JSON.parse(raw) as Record<string, unknown>;
      bodies.push(body);
      if (Array.isArray(body.tools) && body.tools.length > 0) {
        primaryCalls++;
        if (primaryCalls <= 2) summaryToolCall(response, primaryCalls);
        else {
          response.writeHead(200, { "content-type": "text/event-stream" });
          response.write(chunk({ role: "assistant", content: "Used summarized reads." }, null));
          response.write(chunk({}, "stop", { prompt_tokens: 200, completion_tokens: 10, total_tokens: 210 }));
          response.end("data: [DONE]\n\n");
        }
      } else summaryCompletion(response, 80);
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  let hostCalls = 0;
  const result = await generateNativeLocalResponse(summaryRequest(address.port, 192, "summary-then-primary"),
    AbortSignal.timeout(5_000), async () => {}, async call => { hostCalls++; return largeRead(call); });
  assert.equal(result.text, "Used summarized reads.");
  assert.equal(result.usage?.outputTokens, 90);
  assert.equal(primaryCalls, 3);
  assert.equal(hostCalls, 2);
  assert.deepEqual(bodies.map(body => body.max_tokens), [128, 128, 128, 112]);
});
