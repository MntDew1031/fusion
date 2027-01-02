import { omitOllamaStatusRoute } from "./support/ollama-status-fixture.ts";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import test from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine.ts";
import { NATIVE_BROWSER_TOOL_NAMES } from "../../../../src/mastra/tools/native-browser-tool-schema.ts";
import { NATIVE_WORKSPACE_TOOL_NAMES } from "../../../../src/mastra/tools/native-workspace-tool-schema.ts";

const TEST_MODEL = "local-test-9b";
const TEST_PROMPT =
  'Create a small script that asks my local model "What is a Kanban board?" and prints the result, then summarize how the request ran.';

function makeTwentyListedSkills() {
  return {
    version: 1 as const,
    grantId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
    skills: Array.from({ length: 20 }, (_, i) => {
      const idx = String(i + 1).padStart(2, "0");
      return {
        id: `00000000-0000-4000-8000-0000000000${idx}`,
        name: `sample-skill-${idx}`,
        description: `Sample listed skill ${idx} used to verify local tool and skill catalog sizing in offline tests.`,
        instructions: `Follow sample skill ${idx} checklist when asked.`,
      };
    }),
    tools: [],
  };
}

function makeLocalRequest(options: {
  requestId: string;
  baseUrl: string;
  kind: "ollama" | "llamacpp" | "litellm" | "custom" | "anthropic";
  namedAdapter?: "ollama" | "openai-compatible" | "anthropic-compatible";
  capacityTokens: number;
  capacityProvenance: "fallback" | "manual" | "advertised";
  outputReserveTokens: number;
  includeBrowser: boolean;
  includeSkills: boolean;
}) {
  return {
    type: "generate" as const,
    requestId: options.requestId,
    prompt: TEST_PROMPT,
    history: [],
    provider: {
      kind: options.kind,
      providerId: options.namedAdapter ? "12345678-1234-4234-8234-123456789abc" : options.kind,
      modelId: TEST_MODEL,
      ...(options.namedAdapter ? { namedAdapter: options.namedAdapter } : {}),
      baseUrl: options.baseUrl,
    },
    timeoutMs: 8_000,
    maxOutputTokens: options.outputReserveTokens,
    contextPolicy: {
      version: 1 as const,
      capacityTokens: options.capacityTokens,
      capacityProvenance: options.capacityProvenance,
      outputReserveTokens: options.outputReserveTokens,
      accountingPolicy: "estimated-openai-compatible-body-v1" as const,
    },
    workspace: {
      version: 1 as const,
      grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      tools: [...NATIVE_WORKSPACE_TOOL_NAMES],
    },
    ...(options.includeBrowser
      ? {
          browser: {
            version: 1 as const,
            grantId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            origin: "https://example.com",
            tabScoped: true as const,
            tools: [...NATIVE_BROWSER_TOOL_NAMES],
          },
        }
      : {}),
    ...(options.includeSkills ? { extensions: makeTwentyListedSkills() } : {}),
  };
}

function startFakeServer(format: "openai" | "anthropic") {
  let hits = 0;
  let statusReads = 0;
  let lastMaxTokens: number | undefined;
  const server = createServer(async (req, res) => {
    if (omitOllamaStatusRoute(req, res)) {
      statusReads++;
      return;
    }
    assert.equal(req.method, "POST");
    let body = "";
    for await (const chunk of req) body += chunk;
    hits++;
    try {
      const parsed = JSON.parse(body);
      lastMaxTokens = parsed.max_tokens;
    } catch {
      lastMaxTokens = undefined;
    }
    if (format === "anthropic") {
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.end(
        [
          'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[],"model":"local-test-9b","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":10,"output_tokens":1}}}\n\n',
          'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
          'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Done"}}\n\n',
          'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
          'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":2}}\n\n',
          'event: message_stop\ndata: {"type":"message_stop"}\n\n',
        ].join(""),
      );
      return;
    }
    const chunk = (delta: unknown, finishReason: string | null) =>
      "data: " +
      JSON.stringify({
        id: "f",
        object: "chat.completion.chunk",
        model: TEST_MODEL,
        created: 1,
        choices: [{ index: 0, delta, finish_reason: finishReason }],
      }) +
      "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.end(chunk({ content: "Done" }, null) + chunk({}, "stop") + "data: [DONE]\n\n");
  });
  return {
    server,
    get hits() {
      return hits;
    },
    get statusReads() {
      return statusReads;
    },
    get lastMaxTokens() {
      return lastMaxTokens;
    },
  };
}

test("M82: unknown fallback 16384 with reserve 8192 and project + browser tools reaches the server", async context => {
  const fake = startFakeServer("openai");
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");

  let reply = "";
  await generateNativeLocalResponse(
    makeLocalRequest({
      requestId: "m82-ollama-fallback-project-browser",
      baseUrl: `http://127.0.0.1:${address.port}/v1`,
      kind: "ollama",
      capacityTokens: 16_384,
      capacityProvenance: "fallback",
      outputReserveTokens: 8_192,
      includeBrowser: true,
      includeSkills: false,
    }) as any,
    AbortSignal.timeout(8_000),
    async delta => {
      reply += delta;
    },
    async () => {
      throw new Error("no tool");
    },
    async () => {
      throw new Error("no tool");
    },
  );
  assert.equal(fake.hits, 1, "Fallback guess must not refuse before contacting the server");
  assert.equal(reply, "Done");
});

test("M82: every local provider type with project + browser + 20 listed skills reaches the server under fallback 16384 / 8192", async context => {
  const cases: Array<{
    label: string;
    kind: "ollama" | "llamacpp" | "litellm" | "custom" | "anthropic";
    namedAdapter?: "ollama" | "openai-compatible" | "anthropic-compatible";
    format: "openai" | "anthropic";
  }> = [
    { label: "ollama", kind: "ollama", format: "openai" },
    { label: "llamacpp", kind: "llamacpp", format: "openai" },
    { label: "litellm", kind: "litellm", format: "openai" },
    { label: "openai-compatible", kind: "custom", namedAdapter: "openai-compatible", format: "openai" },
    { label: "anthropic-compatible", kind: "anthropic", namedAdapter: "anthropic-compatible", format: "anthropic" },
  ];

  for (const entry of cases) {
    const fake = startFakeServer(entry.format);
    await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
    context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
    const address = fake.server.address();
    assert(address && typeof address === "object");

    let reply = "";
    await generateNativeLocalResponse(
      makeLocalRequest({
        requestId: `m82-fallback-all-${entry.label}`,
        baseUrl: `http://127.0.0.1:${address.port}/v1`,
        kind: entry.kind,
        namedAdapter: entry.namedAdapter,
        capacityTokens: 16_384,
        capacityProvenance: "fallback",
        outputReserveTokens: 8_192,
        includeBrowser: true,
        includeSkills: true,
      }) as any,
      AbortSignal.timeout(8_000),
      async delta => {
        reply += delta;
      },
      async () => {
        throw new Error("no tool");
      },
      async () => {
        throw new Error("no tool");
      },
    );
    assert.equal(fake.hits, 1, `${entry.label} must reach the server under fallback guess`);
    assert.equal(reply, "Done", `${entry.label} must stream the server reply`);
  }
});

test("M82: user-set manual or server-advertised limit that is too small still refuses before sending the prompt", async context => {
  for (const provenance of ["manual", "advertised"] as const) {
    const fake = startFakeServer("openai");
    await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
    context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
    const address = fake.server.address();
    assert(address && typeof address === "object");

    await assert.rejects(
      generateNativeLocalResponse(
        makeLocalRequest({
          requestId: `m82-known-${provenance}-too-small`,
          baseUrl: `http://127.0.0.1:${address.port}/v1`,
          kind: "ollama",
          capacityTokens: 16_384,
          capacityProvenance: provenance,
          outputReserveTokens: 8_192,
          includeBrowser: true,
          includeSkills: false,
        }) as any,
        AbortSignal.timeout(8_000),
        async () => {},
        async () => {
          throw new Error("no tool");
        },
        async () => {
          throw new Error("no tool");
        },
      ),
    );
    assert.equal(fake.hits, 0, `${provenance} limit must still refuse before sending a chat request`);
    assert.equal(fake.statusReads, provenance === "manual" ? 0 : 1);
  }
});
