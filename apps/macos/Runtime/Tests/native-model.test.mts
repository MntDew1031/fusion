import { omitOllamaStatusRoute } from "./support/ollama-status-fixture.ts";
import assert from "node:assert/strict";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { test, type TestContext } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { validatePrivateModelBaseUrl } from "../protocol";
import type { GenerateRequest } from "../protocol";
import { createNativeProviderModel } from "../../../../src/mastra/native-model";
import { nativeFailureDiagnostic } from "../diagnostics";

test("75B continuation instruction is dispatch-only and final fit includes its overhead", async () => {
  const originals: string[] = [];
  const outbound: Record<string, any>[] = [];
  const policy = { version: 1 as const, capacityTokens: 4096, outputReserveTokens: 128,
    capacityProvenance: "manual" as const, accountingPolicy: "estimated-openai-compatible-body-v1" as const };
  const model = createNativeProviderModel({ kind: "custom", providerId: "fixture", modelId: "fixture",
    baseUrl: "http://127.0.0.1:1/v1" }, {
    omitResponseLimit: true, contextPolicy: policy,
    continuationInstruction: () => "Fusion continuation: finish the current request.",
    prepareMessages: async body => { originals.push(body); return JSON.parse(body).messages; },
    transport: async (_input, init) => {
      outbound.push(JSON.parse(String(init?.body)));
      return Response.json({ id: "fixture", object: "chat.completion", created: 1, model: "fixture",
        choices: [{ index: 0, message: { role: "assistant", content: "Done." }, finish_reason: "stop" }] });
    },
  });
  await model.doGenerate({ maxOutputTokens: 128, prompt: [
    { role: "system", content: "Original system." },
    { role: "user", content: [{ type: "text", text: "Original user request." }] },
  ] });
  assert.equal(originals.length, 1);
  assert(!originals[0].includes("Fusion continuation"), "context capture and summaries see only original messages");
  assert.equal(outbound[0].messages[0].role, "system");
  assert.match(outbound[0].messages[0].content, /^Original system\.\n\nFusion continuation/);
  assert.deepEqual(outbound[0].messages.slice(1), JSON.parse(originals[0]).messages.slice(1));
  assert.equal(Object.hasOwn(outbound[0], "max_tokens"), false);
});

async function serve(context: TestContext, listener: (request: IncomingMessage, response: ServerResponse) => void) {
  const server = createServer(listener);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>((resolve) => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  return `http://127.0.0.1:${address.port}`;
}

function request(baseUrl: string, kind: GenerateRequest["provider"]["kind"], apiKey?: string): GenerateRequest {
  return { type: "generate", requestId: "compatible_fixture", prompt: "Synthetic fixture prompt.", history: [],
    provider: { kind, providerId: kind, modelId: "team/exact-model:Q4", baseUrl, ...(apiKey === undefined ? {} : { apiKey }) },
    timeoutMs: 5000, maxOutputTokens: 128 };
}

test("native endpoints normalize root and proxy prefixes without ambiguous paths or numeric aliases", () => {
  for (const [input, expected] of [
    ["http://127.0.0.1:8080", "http://127.0.0.1:8080/v1"],
    ["http://127.0.0.1:8080/", "http://127.0.0.1:8080/v1"],
    ["http://127.0.0.1/proxy/", "http://127.0.0.1/proxy/v1"],
    ["http://127.0.0.1/proxy/v1/", "http://127.0.0.1/proxy/v1"],
    ["http://[0:0:0:0:0:0:0:1]/", "http://[::1]/v1"],
    ["HTTP://LOCALHOST:80/", "http://localhost/v1"],
    ["http://[fc00::1]", "http://[fc00::1]/v1"],
    ["http://[fe80::1]", "http://[fe80::1]/v1"],
  ]) assert.equal(validatePrivateModelBaseUrl(input), expected);
  for (const path of ["//proxy", "/a/../v1", "/./v1", "/%76%31", "/a\\v1", "/a b", "/v1?key=secret", "/v1#fragment", "/v1?", "/v1#"]) {
    assert.throws(() => validatePrivateModelBaseUrl(`http://127.0.0.1${path}`));
  }
  for (const host of ["127.1", "0x7f000001", "0177.0.0.1", "2130706433", "127.0.0.1\n",
    "[fc0::1]", "[fd::1]", "[fe8::1]", "[fec0::1]", "@a.localhost", "%61.localhost", "a..localhost", "-a.localhost"]) {
    assert.throws(() => validatePrivateModelBaseUrl(`http://${host}/v1`));
  }
});

test("hosted native providers pin their endpoint and reject network routes before transport", () => {
  let contacts = 0;
  const transport: typeof fetch = async () => { contacts++; throw new Error("unexpected contact"); };
  for (const [kind, endpoint] of [["openai", "https://api.openai.com/v1"],
    ["openrouter", "https://openrouter.ai/api/v1"]] as const) {
    const config = request(endpoint, kind, "fixture-key").provider;
    assert.equal(createNativeProviderModel(config, { transport }).modelId, config.modelId);
    for (const baseUrl of ["http://127.0.0.1:1/v1", `${endpoint}/`, endpoint.replace("https:", "http:"),
      `${endpoint}?key=fixture`, endpoint.replace("https://", "https://evil.")]) {
      assert.throws(() => createNativeProviderModel({ ...config, baseUrl }, { transport }));
    }
    assert.throws(() => createNativeProviderModel(config,
      { networkRoute: { path: "tailscale" }, transport }));
  }
  assert.equal(contacts, 0);
});

for (const [kind, endpoint] of [["openai", "https://api.openai.com/v1"],
  ["openrouter", "https://openrouter.ai/api/v1"]] as const) {
  test(kind + " submits a hosted POST once after HTTP 421", async context => {
    const wire = { started: 0, completeBodies: 0 };
    const loopback = await serve(context, async (incoming, response) => {
      wire.started += 1;
      assert.equal(incoming.method, "POST");
      const pieces: Buffer[] = [];
      try { for await (const piece of incoming) pieces.push(piece); }
      catch { return; } // A replay may send headers and then close without writing another body.
      const payload = Buffer.concat(pieces);
      if (/Ready é/.test(payload.toString("utf8")) && Number(incoming.headers["content-length"]) === payload.length) {
        wire.completeBodies += 1;
      }
      response.writeHead(421, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: { message: "Synthetic response" } }));
    });
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (input, init) => {
      assert.equal(String(input), endpoint + "/chat/completions");
      assert.equal(init?.redirect, "error");
      return originalFetch(loopback + "/v1/chat/completions", init);
    };
    context.after(() => { globalThis.fetch = originalFetch; });
    const model = createNativeProviderModel(request(endpoint, kind, "synthetic-fixture-key").provider);
    let failure: unknown;
    try {
      await model.doStream({ prompt: [{ role: "user", content: [{ type: "text", text: "Ready é" }] }],
        maxOutputTokens: 128, abortSignal: AbortSignal.timeout(2_500) });
    } catch (error) { failure = error; }
    await new Promise(resolve => setTimeout(resolve, 40));
    context.diagnostic(JSON.stringify(wire));
    assert.deepEqual(wire, { started: 1, completeBodies: 1 });
    assert.equal((failure as { statusCode?: number } | undefined)?.statusCode, 421);
  });
}

test("OpenAI and OpenRouter use the pinned compatible stream over injected loopback transport", async context => {
  const received: { path: string | undefined; authorization: string | undefined; body: Record<string, unknown> }[] = [];
  const loopback = await serve(context, (incoming, response) => {
    let body = ""; incoming.setEncoding("utf8"); incoming.on("data", chunk => { body += chunk; });
    incoming.on("end", () => {
      received.push({ path: incoming.url, authorization: incoming.headers.authorization, body: JSON.parse(body) });
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
        model: "team/exact-model:Q4", choices: [{ index: 0, delta: { content: "Ready" }, finish_reason: null }] })}\n\n`);
      response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
        model: "team/exact-model:Q4", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
      response.end("data: [DONE]\n\n");
    });
  });
  for (const [index, [kind, endpoint]] of [["openai", "https://api.openai.com/v1"],
    ["openrouter", "https://openrouter.ai/api/v1"]].entries()) {
    const transport: typeof fetch = (input, init) => {
      assert.equal(String(input), `${endpoint}/chat/completions`);
      assert.equal(init?.redirect, "error");
      return fetch(`${loopback}/v1/chat/completions`, init);
    };
    const model = createNativeProviderModel(request(endpoint, kind as "openai" | "openrouter", "fixture-key").provider,
      { transport });
    const result = await model.doStream({ prompt: [{ role: "user", content: [{ type: "text", text: "Synthetic fixture prompt." }] }],
      maxOutputTokens: 128 });
    const parts: Array<{ type: string; delta?: string }> = [];
    const reader = result.stream.getReader();
    for (;;) { const next = await reader.read(); if (next.done) break; parts.push(next.value); }
    assert.deepEqual(parts.filter(part => part.type === "text-delta").map(part => part.delta), ["Ready"]);
    assert.equal(parts.find(part => part.type === "finish")?.type, "finish");
    assert.equal(received[index].path, "/v1/chat/completions");
    assert.equal(received[index].authorization, "Bearer fixture-key");
    assert.equal(received[index].body.model, "team/exact-model:Q4");
    assert.equal(received[index].body.stream, true);
  }
  assert.equal(received.length, 2);
});

test("hosted fixture failures retain fixed diagnostics and refuse redirects", async context => {
  const marker = "PRIVATE_HOSTED_FIXTURE_BODY_325";
  let destinationContacts = 0;
  const destination = await serve(context, (_incoming, response) => { destinationContacts++; response.end("unexpected"); });
  let contacts = 0;
  const loopback = await serve(context, (incoming, response) => {
    const index = contacts++;
    incoming.resume(); incoming.on("end", () => {
      if (index === 2) { response.writeHead(302, { location: `${destination}/v1/chat/completions` }); response.end(); return; }
      response.writeHead(index === 0 ? 401 : 429, { "content-type": "application/json",
        ...(index === 1 ? { "retry-after": "120" } : {}) });
      response.end(JSON.stringify({ error: { code: index === 0 ? "authentication_error" : "rate_limit_exceeded",
        message: marker } }));
    });
  });
  for (const [index, [kind, endpoint]] of [["openai", "https://api.openai.com/v1"],
    ["openrouter", "https://openrouter.ai/api/v1"],
    ["openai", "https://api.openai.com/v1"]].entries()) {
    const transport: typeof fetch = (input, init) => {
      assert.equal(String(input), `${endpoint}/chat/completions`);
      assert.equal(init?.redirect, "error");
      return fetch(`${loopback}/v1/chat/completions`, init);
    };
    const model = createNativeProviderModel(request(endpoint, kind as "openai" | "openrouter", "fixture-key").provider,
      { transport });
    await assert.rejects(async () => model.doStream({ prompt: [{ role: "user", content: [{ type: "text", text: "Synthetic fixture prompt." }] }] }), (error: unknown) => {
      const diagnostic = nativeFailureDiagnostic(error);
      if (index < 2) {
        assert.equal(diagnostic.code, index === 0 ? "provider-authentication" : "provider-rate-limited");
        assert.deepEqual(diagnostic.provider, index === 0
          ? { httpStatus: 401, providerCode: "authentication_error", errorBodyType: "json" }
          : { httpStatus: 429, providerCode: "rate_limit_exceeded", retryAfterSeconds: 120, errorBodyType: "json" });
      }
      assert.equal(JSON.stringify(diagnostic).includes(marker), false);
      assert.equal(JSON.stringify(diagnostic).includes("fixture-key"), false);
      return true;
    });
  }
  assert.equal(contacts, 3);
  assert.equal(destinationContacts, 0);
});

test("all four native provider kinds forward exact models and optional auth to the selected proxy endpoint", async (context) => {
  const received: { path: string | undefined; authorization: string | undefined; body: Record<string, unknown> }[] = [];
  const baseURL = await serve(context, (incoming, response) => {
    if (omitOllamaStatusRoute(incoming, response, "/proxy/api/ps")) return;
    let body = ""; incoming.setEncoding("utf8"); incoming.on("data", (chunk) => { body += chunk; });
    incoming.on("end", () => {
      received.push({ path: incoming.url, authorization: incoming.headers.authorization, body: JSON.parse(body) });
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
        model: "team/exact-model:Q4", choices: [{ index: 0, delta: { content: "Ready" }, finish_reason: null }] })}\n\n`);
      response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
        model: "team/exact-model:Q4", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
      response.end("data: [DONE]\n\n");
    });
  });
  const kinds = ["ollama", "llamacpp", "litellm", "custom"] as const;
  for (const [index, kind] of kinds.entries()) {
    const apiKey = index % 2 ? "fixture-key" : undefined;
    const deltas: string[] = [];
    const result = await generateNativeLocalResponse(request(`${baseURL}/proxy`, kind, apiKey), AbortSignal.timeout(5000), async (delta) => { deltas.push(delta); });
    assert.equal(result.text, "Ready"); assert.equal(result.finishReason, "stop"); assert.deepEqual(deltas, ["Ready"]);
    assert.equal(received[index].path, kind === "ollama" ? "/proxy/api/chat" : "/proxy/v1/chat/completions");
    assert.equal(received[index].authorization, apiKey ? `Bearer ${apiKey}` : undefined);
    assert.equal(received[index].body.model, "team/exact-model:Q4");
    assert.equal(received[index].body.stream, true);
    assert.deepEqual(received[index].body.stream_options,
      kind === "litellm" || kind === "llamacpp" ? { include_usage: true } : undefined);
    assert.equal(received[index].body.tools, undefined);
    assert.equal(Object.hasOwn(received[index].body, "max_tokens"), false, "ordinary chat omits the per-response cap");
    assert.equal(received[index].body.max_completion_tokens, undefined, "no competing output limit");
    assert.equal(received.length, index + 1, "one request per explicit generation");
  }
});

test("native generations refuse redirects without forwarding prompt or credentials to another endpoint", async (context) => {
  let destinationRequests = 0;
  const destination = await serve(context, (_request, response) => { destinationRequests += 1; response.end("unexpected"); });
  for (const status of [301, 302, 303, 307, 308]) {
    let sourceRequests = 0;
    const source = await serve(context, (_request, response) => {
      sourceRequests += 1; response.writeHead(status, { location: `${destination}/v1/chat/completions` }); response.end();
    });
    await assert.rejects(generateNativeLocalResponse(request(source, "litellm", "fixture-key"), AbortSignal.timeout(5000), async () => {}));
    assert.equal(sourceRequests, 1, "no automatic retry");
  }
  assert.equal(destinationRequests, 0);
});

test("native direct adapter validates configuration before any provider request", async (context) => {
  let requests = 0;
  const baseURL = await serve(context, (_request, response) => { requests += 1; response.end(); });
  for (const patch of [{ apiKey: "secret\r\nInjected: value" }, { apiKey: "" }, { apiKey: " secret" },
    { apiKey: "key with spaces" }, { apiKey: "秘密" }, { apiKey: "é" }, { apiKey: "x".repeat(1001) },
    { modelId: "model\u202E" }, { baseUrl: `${baseURL}/a/../v1` }]) {
    const value = request(baseURL, "custom"); value.provider = { ...value.provider, ...patch };
    await assert.rejects(generateNativeLocalResponse(value, AbortSignal.timeout(5000), async () => {}));
  }
  assert.equal(requests, 0);
});


test("74X a cold 503 reports its HTTP category without replaying the written POST", async context => {
  const bodies: string[] = [];
  const base = await serve(context, (incoming, response) => {
    let body = "";
    incoming.setEncoding("utf8"); incoming.on("data", chunk => body += chunk);
    incoming.on("end", () => {
      bodies.push(body);
      response.writeHead(503, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: { code: 503, type: "unavailable_error", message: "Loading model" } }));
    });
  });
  for (const modelId of ["fixture-before-relaunch", "fixture-after-model-switch"]) {
    const value = request(base, "litellm");
    value.provider.modelId = modelId;
    await assert.rejects(generateNativeLocalResponse(value, new AbortController().signal, async () => {},
      async () => { throw new Error("no tool"); }, async () => { throw new Error("no browser"); }, async () => {}, async () => {}),
    error => {
      const provider = nativeFailureDiagnostic(error).provider;
      return provider !== undefined && "httpStatus" in provider && provider.httpStatus === 503;
    });
  }
  assert.deepEqual(bodies.map(body => JSON.parse(body).model), ["fixture-before-relaunch", "fixture-after-model-switch"]);
});

test("74X ambiguous HTTP failures deliver just one POST", async context => {
  for (const fixture of [
    { error: { code: 503, type: "unavailable_error", message: "A request may have completed" } },
    { error: { code: 503, type: "server_error", message: "Loading model" } },
  ]) {
    let posts = 0;
    const base = await serve(context, (incoming, response) => {
      posts++; incoming.resume(); incoming.on("end", () => {
        response.writeHead(503, { "content-type": "application/json" });
        response.end(JSON.stringify({ error: fixture.error }));
      });
    });
    await assert.rejects(generateNativeLocalResponse(request(base, "litellm"), new AbortController().signal,
      async () => {}, async () => { throw new Error("no tool"); }, async () => { throw new Error("no browser"); }, async () => {}, async () => {}));
    assert.equal(posts, 1);
  }
});

test("74X HTTP 421 returns without an implicit transport replay", async context => {
  let posts = 0;
  const base = await serve(context, (request, response) => {
    posts++;
    request.resume();
    request.on("end", () => {
      response.writeHead(421, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: { message: "Synthetic misdirected request" } }));
    });
  });
  await assert.rejects(generateNativeLocalResponse(request(base, "litellm"), AbortSignal.timeout(5000),
    async () => {}, async () => { throw new Error("no tool"); }, async () => { throw new Error("no browser"); }, async () => {}, async () => {}),
  error => {
    const provider = nativeFailureDiagnostic(error).provider;
    return provider !== undefined && "httpStatus" in provider && provider.httpStatus === 421;
  });
  assert.equal(posts, 1);
});
