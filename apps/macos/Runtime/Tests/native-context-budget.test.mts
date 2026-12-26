import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import { test, type TestContext } from "node:test";

import {
  accountSerializedProviderBody,
  nativeWireEstimateRatio,
  validateContextBudgetPolicy,
  BodyAccountingError,
  MAX_BODY_BYTES,
  ESTIMATE_EXPLANATION,
  type ContextBudgetPolicy,
  type BodyAccountingResult,
} from "../../../../src/mastra/native-context-budget";

import {
  createNativeProviderModel,
  type NativeProviderMessagePreparation,
} from "../../../../src/mastra/native-model";
import type { ProviderConfig } from "../../../../src/lib/provider-config";

// Derive call options and tool types directly from installed LanguageModel factory
type LanguageModelV3CallOptions = Parameters<ReturnType<typeof createNativeProviderModel>["doStream"]>[0];
type LanguageModelV3FunctionTool = Extract<NonNullable<LanguageModelV3CallOptions["tools"]>[number], { type: "function" }>;

function makeValidPolicy(overrides: Record<string, unknown> = {}): ContextBudgetPolicy {
  return {
    version: 1,
    capacityTokens: 32_768,
    capacityProvenance: "advertised",
    outputReserveTokens: 8_192,
    accountingPolicy: "estimated-openai-compatible-body-v1",
    ...overrides,
  } as ContextBudgetPolicy;
}

function makeValidBody(overrides: Record<string, unknown> = {}): string {
  return JSON.stringify({
    model: "example-legacy-qwen3.8:27b",
    messages: [
      { role: "system", content: "You are a helpful assistant." },
      { role: "user", content: "Hello, world!" },
    ],
    max_tokens: 8_192,
    ...overrides,
  });
}

test("pinned memory instructions count toward the full provider budget on every round", () => {
  const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 64 });
  const memory = "MEMORY VAULT (portable per-user files)\nPinned context:\n--- shared/note.md ---\n" + "x".repeat(5_000);
  for (const extra of [[], [{ role: "tool", tool_call_id: "read-1", content: "read receipt" }]]) {
    const body = makeValidBody({ max_tokens: 64, messages: [
      { role: "system", content: "You are Fusion. " + memory },
      { role: "user", content: "Use the pinned note." },
      ...extra,
    ] });
    assert.equal(accountSerializedProviderBody(body, policy).isAdmitted, false);
  }
});

test("74N verified window accepts a repartition while rejecting oversized complete requests", () => {
  const policy = makeValidPolicy({ capacityTokens: 130_541, outputReserveTokens: 32_768 });
  const ratio = nativeWireEstimateRatio({ kind: "litellm", modelId: "example-legacy-qwen4:35b" });
  assert.equal(ratio, 3);
  const accepted = accountSerializedProviderBody(makeValidBody({ max_tokens: 32_768 }), policy, ratio);
  assert.equal(accepted.isAdmitted, true);
  const large = accountSerializedProviderBody(makeValidBody({ max_tokens: 32_768,
    messages: [{ role: "user", content: "x".repeat(300_000) }] }), policy, ratio);
  assert.equal(large.isAdmitted, false);
  assert.throws(() => validateContextBudgetPolicy(makeValidPolicy({ capacityTokens: 34_000, outputReserveTokens: 32_768 })));
});

test("vision parts count independently of base64 length while text and wire limits still apply", () => {
  const policy = makeValidPolicy({ capacityTokens: 16_384, outputReserveTokens: 128 });
  const asDataURL = "data:image/png;base64," + Buffer.alloc(719_024, 0x61).toString("base64");
  const message = (content: unknown) => makeValidBody({ max_tokens: 128, messages: [{ role: "user", content }] });
  const asImage = message([{ type: "image_url", image_url: { url: asDataURL } }]);
  const admitted = accountSerializedProviderBody(asImage, policy, 3);
  assert.equal(admitted.isAdmitted, true);
  assert.equal(admitted.inputByteLength, Buffer.byteLength(asImage));
  assert(admitted.estimatedInputTokens > 0 && admitted.estimatedInputTokens < 5_000);

  const asText = message([{ type: "text", text: asDataURL }]);
  assert.equal(accountSerializedProviderBody(asText, policy, 3).isAdmitted, false);

  const oversizedURL = "data:image/png;base64," + "a".repeat(MAX_BODY_BYTES);
  assert.throws(() => accountSerializedProviderBody(message([{ type: "image_url", image_url: { url: oversizedURL } }]), policy, 3),
    (error: unknown) => error instanceof BodyAccountingError && error.code === "BODY_TOO_LARGE");
});

interface RecordedRequest {
  url: string;
  method: string;
  headers: Record<string, string | string[] | undefined>;
  rawBody: string;
  jsonBody: Record<string, unknown>;
}

interface MockLoopbackServer {
  server: Server;
  port: number;
  baseUrl: string;
  recordedRequests: RecordedRequest[];
  close: () => Promise<void>;
}

async function startLoopbackServer(context?: TestContext): Promise<MockLoopbackServer> {
  const recordedRequests: RecordedRequest[] = [];

  const server = createServer((req, res) => {
    let body = "";
    req.setEncoding("utf8");
    req.on("data", (chunk) => { body += chunk; });
    req.on("end", () => {
      let jsonBody: Record<string, unknown> = {};
      try { jsonBody = JSON.parse(body); } catch { /* non-json */ }
      recordedRequests.push({
        url: req.url ?? "",
        method: req.method ?? "",
        headers: req.headers,
        rawBody: body,
        jsonBody,
      });

      if (jsonBody.stream) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.write(`data: ${JSON.stringify({
          id: "mock-stream-loopback",
          object: "chat.completion.chunk",
          created: Date.now(),
          model: "synthetic-model:v1",
          choices: [{ index: 0, delta: { content: "Loopback stream chunk" }, finish_reason: null }],
        })}\n\n`);
        res.write(`data: ${JSON.stringify({
          id: "mock-stream-loopback",
          object: "chat.completion.chunk",
          created: Date.now(),
          model: "synthetic-model:v1",
          choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
        })}\n\n`);
        res.end("data: [DONE]\n\n");
      } else {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({
          id: "mock-gen-loopback",
          object: "chat.completion",
          created: Date.now(),
          model: "synthetic-model:v1",
          choices: [{
            index: 0,
            message: { role: "assistant", content: "Loopback test response" },
            finish_reason: "stop",
          }],
          usage: { prompt_tokens: 12, completion_tokens: 6, total_tokens: 18 },
        }));
      }
    });
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address === "object");
  const port = address.port;
  const baseUrl = `http://127.0.0.1:${port}/v1`;

  const close = async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  };

  if (context) {
    context.after(close);
  }

  return {
    server,
    port,
    baseUrl,
    recordedRequests,
    close,
  };
}

// =============================================================================
// 1. V4 Composed Seam Verification: Pre-Dispatch Streaming & Tool inputSchema
// =============================================================================
test("1. Composed Seam Verification: Pre-Dispatch doStream & Tool inputSchema with prepareMessages", async (t) => {
  // EXPLICIT LABEL: Proves composed callback/seam behavior using createNativeProviderModel
  // and prepareMessages with actual LanguageModelV3 doStream and tool inputSchema.
  // Note: Production compactor / coordinator is still NOT wired in this worker task.

  await t.test(
    "1.1 Valid doStream with tool inputSchema: prepareMessages callback accounts serialized body, preserves non-message fields",
    async (context) => {
      const mock = await startLoopbackServer(context);
      const policy: ContextBudgetPolicy = {
        version: 1,
        capacityTokens: 32_768,
        capacityProvenance: "advertised",
        outputReserveTokens: 2_048,
        accountingPolicy: "estimated-openai-compatible-body-v1",
      };

      let callbackInvocations = 0;
      let capturedOriginalBody = "";

      const prepareMessages: NativeProviderMessagePreparation = async (originalBody) => {
        callbackInvocations++;
        capturedOriginalBody = originalBody;

        // Account exact serialized body
        const accounting = accountSerializedProviderBody(originalBody, policy);

        // Assert accounting measurements and fields
        assert.equal(accounting.isAdmitted, true);
        assert.equal(accounting.outputReserveTokens, 2_048);
        assert.equal(accounting.inputByteLength, Buffer.byteLength(originalBody, "utf8"));
        assert.equal(accounting.estimatedInputTokens, Math.ceil(accounting.inputByteLength / 4));
        assert(accounting.remainingAllowanceTokens > 0);
        assert.equal(accounting.isEstimate, true);
        assert.equal(accounting.isTokenizerBound, false);
        assert.equal(accounting.accountingPolicy, "estimated-openai-compatible-body-v1");

        // Verify tools were accounted for in serialized bytes
        const parsed = JSON.parse(originalBody);
        assert(Array.isArray(parsed.tools) && parsed.tools.length === 1);
        assert.equal(parsed.tools[0].function.name, "inspect_repository");

        // Valid case returns original parsed messages unchanged
        return parsed.messages;
      };

      const config: ProviderConfig = {
        kind: "litellm",
        providerId: "test-litellm",
        modelId: "synthetic-model:v1",
        baseUrl: mock.baseUrl,
      };

      const model = createNativeProviderModel(config, { prepareMessages });
      assert.equal(model.specificationVersion, "v3");

      const tool: LanguageModelV3FunctionTool = {
        type: "function",
        name: "inspect_repository",
        description: "Inspects git repository status and file contents",
        inputSchema: {
          type: "object",
          properties: {
            repoPath: { type: "string", description: "Absolute path to repo" },
            includeStashes: { type: "boolean", description: "Include git stash entries" },
            filterPatterns: {
              type: "array",
              items: { type: "string" },
            },
          },
          required: ["repoPath"],
        },
      };

      const callOptions: LanguageModelV3CallOptions = {
        prompt: [{ role: "user", content: [{ type: "text", text: "Stream with tool schema inspection" }] }],
        maxOutputTokens: 2_048,
        tools: [tool],
        toolChoice: { type: "auto" },
      };

      // Execute streaming call
      const streamResult = await model.doStream(callOptions);

      // Consume stream to completion
      const reader = streamResult.stream.getReader();
      const chunks = [];
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          chunks.push(value);
        }
      } finally {
        reader.releaseLock();
      }
      assert.deepEqual(chunks.filter(chunk => chunk.type === "error"), []);
      assert.equal(chunks.filter(chunk => chunk.type === "text-delta")
        .map(chunk => chunk.delta).join(""), "Loopback stream chunk");
      const finishes = chunks.filter(chunk => chunk.type === "finish");
      assert.equal(finishes.length, 1);
      assert.equal(finishes[0].finishReason.unified, "stop");

      // Assertions on callback and loopback transmission
      assert.equal(callbackInvocations, 1, "prepareMessages must be invoked once before dispatch");
      assert.equal(mock.recordedRequests.length, 1, "Mock server must receive exactly one stream request");

      const orig = JSON.parse(capturedOriginalBody);
      const outbound = mock.recordedRequests[0].jsonBody;

      // Inspect loopback body equality for every non-message field
      const origNonMessages = { ...orig }; delete origNonMessages.messages;
      const outNonMessages = { ...outbound }; delete outNonMessages.messages;

      assert.deepEqual(
        outNonMessages,
        origNonMessages,
        "Every non-message field (model, max_tokens, stream, tools, parallel_tool_calls) must match exactly",
      );

      // Verify tool inputSchema survived wire serialization intact
      assert(Array.isArray(outbound.tools));
      assert.deepEqual(
        outbound.tools[0].function.parameters,
        tool.inputSchema,
        "Tool inputSchema must survive wire serialization and match original definition",
      );
      assert.equal(outbound.stream, true);
      assert.equal(outbound.max_tokens, 2_048);
      assert.equal(outbound.parallel_tool_calls, false);
    },
  );

  await t.test(
    "1.2 Oversize-tools/tiny-message pre-dispatch refusal: callback measures over budget, throws typed refusal, ZERO network requests received",
    async (context) => {
      const mock = await startLoopbackServer(context);

      // Pinned policy with tight capacity (8,192 tokens) and 2,048 reserve
      const policy: ContextBudgetPolicy = {
        version: 1,
        capacityTokens: 8_192,
        capacityProvenance: "advertised",
        outputReserveTokens: 2_048,
        accountingPolicy: "estimated-openai-compatible-body-v1",
      };

      // Create a typed error class for pre-dispatch refusal
      class PreDispatchContextExceededError extends Error {
        readonly code = "PRE_DISPATCH_CONTEXT_EXCEEDED";
        constructor(message: string) {
          super(message);
          this.name = "PreDispatchContextExceededError";
        }
      }

      let callbackInvocations = 0;

      const prepareMessages: NativeProviderMessagePreparation = async (originalBody) => {
        callbackInvocations++;

        // Measure serialized body input tokens
        const accounting = accountSerializedProviderBody(originalBody, policy);

        // Assert accounting measures payload as over-budget
        assert.equal(accounting.isAdmitted, false, "Oversized payload must be evaluated as isAdmitted: false");
        assert(accounting.remainingAllowanceTokens < 0, "Remaining allowance must be negative");
        assert(
          accounting.estimatedInputTokens > 8_192,
          `Input tokens (${accounting.estimatedInputTokens}) must exceed total capacity (8,192)`,
        );

        // Pre-dispatch refusal: throw typed refusal to abort request before wire dispatch
        throw new PreDispatchContextExceededError("Context budget exceeded by tool schemas before dispatch.");
      };

      const config: ProviderConfig = {
        kind: "litellm",
        providerId: "test-litellm",
        modelId: "synthetic-model:v1",
        baseUrl: mock.baseUrl,
      };

      const model = createNativeProviderModel(config, { prepareMessages });

      // Generate a massive tool schema array (60 detailed function tools ~50 KB payload)
      const massiveTools: LanguageModelV3FunctionTool[] = [];
      for (let i = 0; i < 60; i++) {
        massiveTools.push({
          type: "function",
          name: `massive_inspection_tool_${i}`,
          description: `Extensive schema definition for tool number ${i} illustrating wire byte inclusion`,
          inputSchema: {
            type: "object",
            properties: {
              queryParamA: { type: "string", description: "Primary query parameter" },
              queryParamB: { type: "integer", description: "Secondary integer limit" },
              nestedPayload: {
                type: "object",
                properties: {
                  field1: { type: "string" },
                  field2: { type: "number" },
                  field3: { type: "array", items: { type: "string" } },
                },
                required: ["field1", "field2"],
              },
            },
            required: ["queryParamA", "nestedPayload"],
          },
        });
      }

      const callOptions: LanguageModelV3CallOptions = {
        prompt: [{ role: "user", content: [{ type: "text", text: "ping" }] }],
        maxOutputTokens: 2_048,
        tools: massiveTools,
        toolChoice: { type: "auto" },
      };

      // Await original doStream rejection
      await assert.rejects(
        async () => { await model.doStream(callOptions); },
        (err: Error) => {
          assert(err instanceof PreDispatchContextExceededError);
          assert.equal(err.code, "PRE_DISPATCH_CONTEXT_EXCEEDED");
          assert.equal(err.message, "Context budget exceeded by tool schemas before dispatch.");
          return true;
        },
      );

      // Crucial invariant: callback executed, and server received ZERO network requests
      assert.equal(callbackInvocations, 1, "prepareMessages must have executed before dispatch");
      assert.equal(
        mock.recordedRequests.length,
        0,
        "Mock loopback server must have received ZERO requests because pre-dispatch refusal halted fetch",
      );
    },
  );
});

// =============================================================================
// 2. Sol Review Hardening: Adapter Parity Rejection, Own Property Authority & Pollution
// =============================================================================
test("2. Sol Review Hardening: Adapter Parity Rejection, Own Property Authority, Prototype Pollution & Hostile Outputs", async (t) => {
  const validPolicy = makeValidPolicy({ outputReserveTokens: 2_048 });

  await t.test("requires an OWN max_tokens data property equal to policy reserve", () => {
    const body = JSON.stringify({
      messages: [{ role: "user", content: "test" }],
      max_tokens: 2_048,
    });
    const res = accountSerializedProviderBody(body, validPolicy);
    assert.equal(res.outputReserveTokens, 2_048);
  });

  await t.test("rejects any max_completion_tokens field (do not invent parity with an unused adapter)", () => {
    // 1. Only max_completion_tokens present
    const bodyOnlyMaxComp = JSON.stringify({
      messages: [{ role: "user", content: "test" }],
      max_completion_tokens: 2_048,
    });
    assert.throws(
      () => accountSerializedProviderBody(bodyOnlyMaxComp, validPolicy),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "OUTPUT_RESERVE_INCONSISTENT");
        return true;
      },
    );

    // 2. Both max_tokens and max_completion_tokens present
    const bodyBoth = JSON.stringify({
      messages: [{ role: "user", content: "test" }],
      max_tokens: 2_048,
      max_completion_tokens: 2_048,
    });
    assert.throws(
      () => accountSerializedProviderBody(bodyBoth, validPolicy),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "OUTPUT_RESERVE_INCONSISTENT");
        return true;
      },
    );
  });

  await t.test("requires OWN messages array (missing or inherited messages rejects)", () => {
    const bodyMissingMessages = JSON.stringify({
      max_tokens: 2_048,
    });
    assert.throws(
      () => accountSerializedProviderBody(bodyMissingMessages, validPolicy),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_MESSAGES");
        return true;
      },
    );
  });

  await t.test("prototype pollution fixture: inherited Object.prototype properties never satisfy accounting authority", () => {
    const origMaxTokensDesc = Object.getOwnPropertyDescriptor(Object.prototype, "max_tokens");
    const origMessagesDesc = Object.getOwnPropertyDescriptor(Object.prototype, "messages");
    const origMaxCompDesc = Object.getOwnPropertyDescriptor(Object.prototype, "max_completion_tokens");

    try {
      Object.defineProperty(Object.prototype, "max_tokens", {
        value: 2_048,
        writable: true,
        configurable: true,
        enumerable: true,
      });
      Object.defineProperty(Object.prototype, "messages", {
        value: [{ role: "user", content: "polluted authority messages" }],
        writable: true,
        configurable: true,
        enumerable: true,
      });

      // 1. Body lacking own max_tokens MUST NOT pass by inheriting Object.prototype.max_tokens
      const bodyWithoutOwnMaxTokens = JSON.stringify({
        messages: [{ role: "user", content: "hello" }],
      });
      assert.throws(
        () => accountSerializedProviderBody(bodyWithoutOwnMaxTokens, validPolicy),
        (err: Error) => {
          assert(err instanceof BodyAccountingError);
          assert.equal(err.code, "OUTPUT_RESERVE_MISSING");
          return true;
        },
      );

      // 2. Body lacking own messages MUST NOT pass by inheriting Object.prototype.messages
      const bodyWithoutOwnMessages = JSON.stringify({
        max_tokens: 2_048,
      });
      assert.throws(
        () => accountSerializedProviderBody(bodyWithoutOwnMessages, validPolicy),
        (err: Error) => {
          assert(err instanceof BodyAccountingError);
          assert.equal(err.code, "INVALID_MESSAGES");
          return true;
        },
      );
    } finally {
      if (origMaxTokensDesc) {
        Object.defineProperty(Object.prototype, "max_tokens", origMaxTokensDesc);
      } else {
        Reflect.deleteProperty(Object.prototype, "max_tokens");
      }

      if (origMessagesDesc) {
        Object.defineProperty(Object.prototype, "messages", origMessagesDesc);
      } else {
        Reflect.deleteProperty(Object.prototype, "messages");
      }

      if (origMaxCompDesc) {
        Object.defineProperty(Object.prototype, "max_completion_tokens", origMaxCompDesc);
      } else {
        Reflect.deleteProperty(Object.prototype, "max_completion_tokens");
      }
    }
  });

  await t.test("hostile parsed output like { toString: null, valueOf: null } causes typed OUTPUT_RESERVE_INCONSISTENT error without TypeError", () => {
    const hostileBody = '{"messages":[{"role":"user","content":"hi"}],"max_tokens":{"toString":null,"valueOf":null}}';

    assert.throws(
      () => accountSerializedProviderBody(hostileBody, validPolicy),
      (err: Error) => {
        assert(err instanceof BodyAccountingError, `Expected BodyAccountingError, received ${String(err)}`);
        assert.equal(err.code, "OUTPUT_RESERVE_INCONSISTENT");
        assert.equal(err.message, "Provider body output limit is inconsistent with policy output reserve.");
        return true;
      },
    );
  });
});

// =============================================================================
// 3. End-to-End Real SDK Loopback Request Accounting (doGenerate)
// =============================================================================
test("3. End-to-End Real SDK Loopback Request Accounting (doGenerate)", async (context) => {
  const mock = await startLoopbackServer(context);
  const config: ProviderConfig = {
    kind: "litellm",
    providerId: "test-litellm",
    modelId: "synthetic-model:v1",
    baseUrl: mock.baseUrl,
  };

  const model = createNativeProviderModel(config);
  assert.equal(model.specificationVersion, "v3");

  const targetOutputReserve = 2_048;
  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Execute real SDK body accounting" }] }],
    maxOutputTokens: targetOutputReserve,
    temperature: 0.7,
  };

  const result = await model.doGenerate(callOptions);
  assert.equal(result.finishReason.raw, "stop");

  assert.equal(mock.recordedRequests.length, 1);
  const req = mock.recordedRequests[0];
  assert.equal(req.method, "POST");
  assert.equal(req.url, "/v1/chat/completions");

  assert.equal(req.jsonBody.max_tokens, targetOutputReserve);
  assert.equal(req.jsonBody.max_completion_tokens, undefined);
  assert.deepEqual(req.jsonBody.messages, [{ role: "user", content: "Execute real SDK body accounting" }]);

  const policy = makeValidPolicy({
    capacityTokens: 32_768,
    outputReserveTokens: targetOutputReserve,
  });

  const accounting = accountSerializedProviderBody(req.rawBody, policy);

  assert.equal(accounting.isAdmitted, true);
  assert.equal(accounting.outputReserveTokens, targetOutputReserve);
  assert.equal(accounting.inputByteLength, Buffer.byteLength(req.rawBody, "utf8"));
  assert.equal(accounting.estimatedInputTokens, Math.ceil(accounting.inputByteLength / 4));
  assert.equal(accounting.isEstimate, true);
  assert.equal(accounting.isTokenizerBound, false);
  assert.equal(accounting.accountingPolicy, "estimated-openai-compatible-body-v1");
});

// =============================================================================
// 4. V2 Security Defenses: Proxy, Accessor, Prototype & Diagnostic Leak Guards
// =============================================================================
test("4. V2 Security Defenses: Proxy, Accessor, Prototype & Diagnostic Leak Guards", async (t) => {
  const validPolicy = makeValidPolicy();
  const validBody = makeValidBody();

  await t.test("rejects Proxy policy with zero trap invocations", () => {
    let trapInvocations = 0;
    const proxyPolicy = new Proxy(validPolicy, {
      get(target, prop, receiver) {
        trapInvocations++;
        return Reflect.get(target, prop, receiver);
      },
      has(target, prop) {
        trapInvocations++;
        return Reflect.has(target, prop);
      },
      getOwnPropertyDescriptor(target, prop) {
        trapInvocations++;
        return Reflect.getOwnPropertyDescriptor(target, prop);
      },
      ownKeys(target) {
        trapInvocations++;
        return Reflect.ownKeys(target);
      },
      getPrototypeOf(target) {
        trapInvocations++;
        return Reflect.getPrototypeOf(target);
      },
    });

    assert.throws(
      () => accountSerializedProviderBody(validBody, proxyPolicy as never),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      },
    );

    assert.equal(
      trapInvocations,
      0,
      "node:util.types.isProxy must reject Proxy before triggering any handler traps",
    );
  });

  await t.test("rejects accessor property (getter) with zero getter invocations", () => {
    let getterCalled = 0;
    const policyWithGetter = {
      version: 1,
      capacityTokens: 32_768,
      capacityProvenance: "advertised",
      get outputReserveTokens() {
        getterCalled++;
        return 8_192;
      },
      accountingPolicy: "estimated-openai-compatible-body-v1",
    };

    assert.throws(
      () => accountSerializedProviderBody(validBody, policyWithGetter as never),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      },
    );

    assert.equal(getterCalled, 0, "Accessor descriptor must be rejected without invoking getter");
  });

  await t.test("rejects unknown extra keys on policy", () => {
    const policyWithExtra = makeValidPolicy({ extraField: "unauthorized_extra_field" });
    assert.throws(
      () => accountSerializedProviderBody(validBody, policyWithExtra as never),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      },
    );
  });

  await t.test("rejects missing keys on policy", () => {
    const policyMissingField = {
      version: 1,
      capacityTokens: 32_768,
      capacityProvenance: "advertised",
      outputReserveTokens: 8_192,
    };
    assert.throws(
      () => accountSerializedProviderBody(validBody, policyMissingField as never),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      },
    );
  });

  await t.test("rejects Symbol properties on policy", () => {
    const symbolKey = Symbol("hiddenMetadata");
    const policyWithSymbol = {
      ...validPolicy,
      [symbolKey]: "secret",
    };
    assert.throws(
      () => accountSerializedProviderBody(validBody, policyWithSymbol as never),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      },
    );
  });

  await t.test("rejects non-plain prototypes on policy", () => {
    class CustomPolicy {
      version = 1 as const;
      capacityTokens = 32_768;
      capacityProvenance = "advertised" as const;
      outputReserveTokens = 8_192;
      accountingPolicy = "estimated-openai-compatible-body-v1" as const;
    }

    assert.throws(
      () => accountSerializedProviderBody(validBody, new CustomPolicy() as never),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      },
    );

    const protoObj = Object.create({ inheritedProp: 123 });
    Object.assign(protoObj, validPolicy);
    assert.throws(
      () => accountSerializedProviderBody(validBody, protoObj as never),
      (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      },
    );
  });

  await t.test("badJSON containing unique synthetic secret marker NEVER leaks into error text", () => {
    const secretMarker = "TOP_SECRET_SESSION_TOKEN_XYZ_987654321";
    const badJSON = `{"messages":[{"role":"user","content":"${secretMarker}"}],"max_tokens":`;

    let caughtError: Error | undefined;
    try {
      accountSerializedProviderBody(badJSON, validPolicy);
    } catch (err) {
      caughtError = err as Error;
    }

    assert(caughtError !== undefined, "Expected error to be thrown for malformed JSON");
    assert(caughtError instanceof BodyAccountingError);
    assert.equal(caughtError.code, "INVALID_JSON");
    assert.doesNotMatch(caughtError.message, new RegExp(secretMarker));
    assert.doesNotMatch(String(caughtError), new RegExp(secretMarker));
    assert.equal(caughtError.message, "Failed to parse serialized provider body as JSON.");
  });

  await t.test("diagnostics never echo untrusted policy strings or raw body values", () => {
    const secretProvenance = "SECRET_PROVENANCE_VALUE_999";
    const policyBadProv = makeValidPolicy({ capacityProvenance: secretProvenance });

    let caughtPolicyErr: Error | undefined;
    try {
      accountSerializedProviderBody(validBody, policyBadProv as never);
    } catch (err) {
      caughtPolicyErr = err as Error;
    }

    assert(caughtPolicyErr !== undefined);
    assert.doesNotMatch(caughtPolicyErr.message, new RegExp(secretProvenance));
    assert.doesNotMatch(String(caughtPolicyErr), new RegExp(secretProvenance));

    const secretTokens = 7777;
    const bodyMismatchedTokens = makeValidBody({ max_tokens: secretTokens });
    let caughtMismatchErr: Error | undefined;
    try {
      accountSerializedProviderBody(bodyMismatchedTokens, validPolicy);
    } catch (err) {
      caughtMismatchErr = err as Error;
    }

    assert(caughtMismatchErr !== undefined);
    assert.doesNotMatch(caughtMismatchErr.message, new RegExp(String(secretTokens)));
    assert.doesNotMatch(caughtMismatchErr.message, new RegExp(String(validPolicy.outputReserveTokens)));
    assert.equal(
      caughtMismatchErr.message,
      "Provider body output limit is inconsistent with policy output reserve.",
    );
  });
});

// =============================================================================
// 5. Exact Policy Boundaries & Validation
// =============================================================================
test("5. Exact Policy Boundaries & Validation", async (t) => {
  await t.test("accepts minimum valid capacityTokens (1,000)", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 256 });
    assert.doesNotThrow(() => validateContextBudgetPolicy(policy));
  });

  await t.test("accepts maximum valid capacityTokens (2,000,000)", () => {
    const policy = makeValidPolicy({ capacityTokens: 2_000_000, outputReserveTokens: 4_096 });
    assert.doesNotThrow(() => validateContextBudgetPolicy(policy));
  });

  await t.test("rejects capacityTokens below 1,000 (999)", () => {
    const policy = makeValidPolicy({ capacityTokens: 999, outputReserveTokens: 256 });
    assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_POLICY");
      return true;
    });
  });

  await t.test("rejects capacityTokens above 2,000,000 (2,000,001)", () => {
    const policy = makeValidPolicy({ capacityTokens: 2_000_001, outputReserveTokens: 4_096 });
    assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_POLICY");
      return true;
    });
  });

  await t.test("rejects non-integer capacityTokens (1,500.5)", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_500.5, outputReserveTokens: 256 });
    assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_POLICY");
      return true;
    });
  });

  await t.test("accepts minimum valid outputReserveTokens (64)", () => {
    const policy = makeValidPolicy({ outputReserveTokens: 64 });
    assert.doesNotThrow(() => validateContextBudgetPolicy(policy));
  });

  await t.test("accepts maximum contextual outputReserveTokens (32,768)", () => {
    const policy = makeValidPolicy({ capacityTokens: 131_072, outputReserveTokens: 32_768 });
    assert.doesNotThrow(() => validateContextBudgetPolicy(policy));
  });

  await t.test("rejects outputReserveTokens below 64 (63)", () => {
    const policy = makeValidPolicy({ outputReserveTokens: 63 });
    assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_POLICY");
      return true;
    });
  });

  await t.test("rejects output reserves above the contextual and fallback limits", () => {
    for (const policy of [
      makeValidPolicy({ capacityTokens: 131_072, outputReserveTokens: 32_769 }),
      makeValidPolicy({ capacityProvenance: "fallback", outputReserveTokens: 8_193 }),
    ]) {
      assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      });
    }
  });

  await t.test("rejects non-integer outputReserveTokens (512.25)", () => {
    const policy = makeValidPolicy({ outputReserveTokens: 512.25 });
    assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_POLICY");
      return true;
    });
  });

  await t.test("rejects outputReserveTokens equal to capacityTokens (1,000 === 1,000)", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 1_000 });
    assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_POLICY");
      return true;
    });
  });

  await t.test("rejects outputReserveTokens greater than capacityTokens (1,001 > 1,000)", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 1_001 });
    assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_POLICY");
      return true;
    });
  });

  await t.test("accepts outputReserveTokens strictly less than capacityTokens (999 < 1,000)", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 999 });
    assert.doesNotThrow(() => validateContextBudgetPolicy(policy));
  });

  await t.test("accepts all valid capacityProvenances: manual, advertised, fallback", () => {
    for (const prov of ["manual", "advertised", "fallback"] as const) {
      const policy = makeValidPolicy({ capacityProvenance: prov });
      assert.doesNotThrow(() => validateContextBudgetPolicy(policy));
    }
  });

  await t.test("rejects invalid capacityProvenance (auto, empty, unknown)", () => {
    for (const bad of ["auto", "", "heuristic", "unknown", null, undefined]) {
      const policy = makeValidPolicy({ capacityProvenance: bad as never });
      assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      });
    }
  });

  await t.test("rejects invalid version (not 1)", () => {
    for (const bad of [0, 2, -1, "1", null, undefined]) {
      const policy = makeValidPolicy({ version: bad as never });
      assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      });
    }
  });

  await t.test("rejects invalid accountingPolicy (not estimated-openai-compatible-body-v1)", () => {
    for (const bad of ["exact-tokenizer-v1", "v1", "", null, undefined]) {
      const policy = makeValidPolicy({ accountingPolicy: bad as never });
      assert.throws(() => validateContextBudgetPolicy(policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      });
    }
  });

  await t.test("rejects non-object policy (null, string, array, number)", () => {
    for (const bad of [null, undefined, "policy", [1, 2, 3], 42]) {
      assert.throws(() => validateContextBudgetPolicy(bad as never), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_POLICY");
        return true;
      });
    }
  });
});

// =============================================================================
// 6. Safety Margin Calculation Rules
// =============================================================================
test("6. Safety Margin Calculation Rules", async (t) => {
  await t.test("residual safety margin = max(128, ceil(capacityTokens * 0.05))", () => {
    const body1000 = makeValidBody({ max_tokens: 256 });
    const res1000 = accountSerializedProviderBody(
      body1000,
      makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 256 }),
    );
    assert.equal(res1000.safetyMarginTokens, 128);

    const body2560 = makeValidBody({ max_tokens: 512 });
    const res2560 = accountSerializedProviderBody(
      body2560,
      makeValidPolicy({ capacityTokens: 2_560, outputReserveTokens: 512 }),
    );
    assert.equal(res2560.safetyMarginTokens, 128);

    const body2561 = makeValidBody({ max_tokens: 512 });
    const res2561 = accountSerializedProviderBody(
      body2561,
      makeValidPolicy({ capacityTokens: 2_561, outputReserveTokens: 512 }),
    );
    assert.equal(res2561.safetyMarginTokens, 129);

    const body32k = makeValidBody({ max_tokens: 8_192 });
    const res32k = accountSerializedProviderBody(
      body32k,
      makeValidPolicy({ capacityTokens: 32_768, outputReserveTokens: 8_192 }),
    );
    assert.equal(res32k.safetyMarginTokens, 1_639);

    const body2m = makeValidBody({ max_tokens: 8_192 });
    const res2m = accountSerializedProviderBody(
      body2m,
      makeValidPolicy({ capacityTokens: 2_000_000, outputReserveTokens: 8_192 }),
    );
    assert.equal(res2m.safetyMarginTokens, 100_000);
  });
});

// =============================================================================
// 7. Unicode UTF-8 Multi-Byte Accounting & ceil(bytes / 4) Estimator
// =============================================================================
test("7. Unicode UTF-8 Multi-Byte Accounting & ceil(bytes / 4) Estimator", async (t) => {
  const policy = makeValidPolicy({ capacityTokens: 32_768, outputReserveTokens: 1_024 });

  await t.test("accurately counts multi-byte UTF-8 characters vs UTF-16 code units", () => {
    const emojis = "🚀🔥🎉🌍";
    assert.equal(emojis.length, 8);
    assert.equal(Buffer.byteLength(emojis, "utf8"), 16);

    const body = JSON.stringify({
      messages: [{ role: "user", content: emojis }],
      max_tokens: 1_024,
    });

    const utf8Bytes = Buffer.byteLength(body, "utf8");
    const res = accountSerializedProviderBody(body, policy);
    assert.equal(res.inputByteLength, utf8Bytes);
    assert.equal(res.estimatedInputTokens, Math.ceil(utf8Bytes / 4));
    assert.equal(res.isEstimate, true);
    assert.equal(res.isTokenizerBound, false);
    assert.equal(res.estimateExplanation, ESTIMATE_EXPLANATION);
  });

  await t.test("handles 1-byte, 2-byte, 3-byte and 4-byte UTF-8 mixtures", () => {
    const text = "ASCII (1B) | Ελληνικά (2B) | 日本語 (3B) | 🛰️ (4B)";
    const body = JSON.stringify({
      messages: [{ role: "user", content: text }],
      max_tokens: 1_024,
    });
    const utf8Bytes = Buffer.byteLength(body, "utf8");
    const res = accountSerializedProviderBody(body, policy);
    assert.equal(res.inputByteLength, utf8Bytes);
    assert.equal(res.estimatedInputTokens, Math.ceil(utf8Bytes / 4));
  });

  await t.test("exact ceil division behavior across remainder 0, 1, 2, 3", () => {
    for (let targetBytes = 100; targetBytes <= 104; targetBytes++) {
      const baseObj = { messages: [{ role: "user", content: "" }], max_tokens: 1_024 };
      let body = JSON.stringify(baseObj);
      const diff = targetBytes - Buffer.byteLength(body, "utf8");
      if (diff >= 0) {
        baseObj.messages[0].content = "A".repeat(diff);
        body = JSON.stringify(baseObj);
        assert.equal(Buffer.byteLength(body, "utf8"), targetBytes);
        const res = accountSerializedProviderBody(body, policy);
        assert.equal(res.estimatedInputTokens, Math.ceil(targetBytes / 4));
      }
    }
  });
});

// =============================================================================
// 8. Huge Schemas with Tiny Messages (Deliberate Full Serialized Inclusion)
// =============================================================================
test("8. Huge Schemas with Tiny Messages (Deliberate Full Serialized Inclusion)", async (t) => {
  const policy = makeValidPolicy({ capacityTokens: 32_768, outputReserveTokens: 2_048 });

  await t.test("measures complete serialized schema payload, not just messages array", () => {
    const tinyMessage = [{ role: "user", content: "ping" }];
    const tinyMessageSerialized = JSON.stringify({ messages: tinyMessage, max_tokens: 2_048 });
    const tinyBytes = Buffer.byteLength(tinyMessageSerialized, "utf8");
    const tinyTokens = Math.ceil(tinyBytes / 4);

    const tools = [];
    for (let i = 0; i < 50; i++) {
      tools.push({
        type: "function",
        function: {
          name: `massive_tool_${i}`,
          description: `Detailed explanation for massive schema tool number ${i} to demonstrate provider body inclusion.`,
          parameters: {
            type: "object",
            properties: {
              paramA: { type: "string", description: "Alpha identifier parameter" },
              paramB: { type: "number", description: "Beta numerical value" },
              paramC: {
                type: "array",
                items: {
                  type: "object",
                  properties: {
                    nestedField1: { type: "string" },
                    nestedField2: { type: "boolean" },
                  },
                  required: ["nestedField1"],
                },
              },
            },
            required: ["paramA", "paramB"],
          },
        },
      });
    }

    const bodyWithHugeSchema = JSON.stringify({
      messages: tinyMessage,
      tools,
      parallel_tool_calls: false,
      max_tokens: 2_048,
    });

    const hugeBytes = Buffer.byteLength(bodyWithHugeSchema, "utf8");
    assert(hugeBytes > 25_000, `Expected schema payload to exceed 25KB, actual ${hugeBytes}`);

    const res = accountSerializedProviderBody(bodyWithHugeSchema, policy);
    assert.equal(res.inputByteLength, hugeBytes);
    assert.equal(res.estimatedInputTokens, Math.ceil(hugeBytes / 4));

    assert(
      res.estimatedInputTokens > 6_000,
      `Estimated input tokens (${res.estimatedInputTokens}) must reflect schema size`,
    );
    assert(
      res.estimatedInputTokens > tinyTokens * 100,
      "Schema must be accounted for once in serialized body measurement",
    );
  });
});

// =============================================================================
// 9. Request Body Validation, Oversize & Malformed Rejections
// =============================================================================
test("9. Request Body Validation, Oversize & Malformed Rejections", async (t) => {
  const policy = makeValidPolicy();

  await t.test("rejects non-string body", () => {
    for (const bad of [null, undefined, 123, {}, []]) {
      assert.throws(() => accountSerializedProviderBody(bad as never, policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_BODY_TYPE");
        return true;
      });
    }
  });

  await t.test("rejects body exceeding 8 MiB UTF-8 (8,388,609 bytes)", () => {
    const header = '{"messages":[{"role":"user","content":"';
    const footer = '"}],"max_tokens":8192}';
    const padNeeded = MAX_BODY_BYTES + 1 - Buffer.byteLength(header + footer, "utf8");
    const oversizedBody = header + "X".repeat(padNeeded) + footer;

    assert.equal(Buffer.byteLength(oversizedBody, "utf8"), MAX_BODY_BYTES + 1);
    assert.throws(() => accountSerializedProviderBody(oversizedBody, policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "BODY_TOO_LARGE");
      return true;
    });
  });

  await t.test("accepts body at exact 8 MiB boundary (8,388,608 bytes)", () => {
    const header = '{"messages":[{"role":"user","content":"';
    const footer = '"}],"max_tokens":8192}';
    const padNeeded = MAX_BODY_BYTES - Buffer.byteLength(header + footer, "utf8");
    const exactBody = header + "X".repeat(padNeeded) + footer;

    assert.equal(Buffer.byteLength(exactBody, "utf8"), MAX_BODY_BYTES);
    const res = accountSerializedProviderBody(exactBody, policy);
    assert.equal(res.inputByteLength, MAX_BODY_BYTES);
    assert.equal(res.isAdmitted, false);
  });

  await t.test("rejects malformed JSON without leaking snippets", () => {
    for (const badJSON of ["", "{", '{"messages":', "not json at all"]) {
      assert.throws(() => accountSerializedProviderBody(badJSON, policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_JSON");
        assert.equal(err.message, "Failed to parse serialized provider body as JSON.");
        return true;
      });
    }
  });

  await t.test("rejects JSON top-level non-objects (array, number, string, null, boolean)", () => {
    for (const nonObj of ["[1, 2, 3]", "123", '"string"', "null", "true"]) {
      assert.throws(() => accountSerializedProviderBody(nonObj, policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_BODY_OBJECT");
        return true;
      });
    }
  });

  await t.test("rejects missing or non-array messages property", () => {
    for (const badMessages of [
      JSON.stringify({ max_tokens: 8_192 }),
      JSON.stringify({ messages: null, max_tokens: 8_192 }),
      JSON.stringify({ messages: "hello", max_tokens: 8_192 }),
      JSON.stringify({ messages: {}, max_tokens: 8_192 }),
      JSON.stringify({ messages: 123, max_tokens: 8_192 }),
    ]) {
      assert.throws(() => accountSerializedProviderBody(badMessages, policy), (err: Error) => {
        assert(err instanceof BodyAccountingError);
        assert.equal(err.code, "INVALID_MESSAGES");
        return true;
      });
    }
  });

  await t.test("rejects empty messages array []", () => {
    const body = JSON.stringify({ messages: [], max_tokens: 8_192 });
    assert.throws(() => accountSerializedProviderBody(body, policy), (err: Error) => {
      assert(err instanceof BodyAccountingError);
      assert.equal(err.code, "INVALID_MESSAGES");
      return true;
    });
  });
});

// =============================================================================
// 10. Admission Decisions, Negative Remaining Allowance & Working Target
// =============================================================================
test("10. Admission Decisions, Negative Remaining Allowance & Working Target", async (t) => {
  await t.test("admits request precisely at capacity boundary (remaining allowance === 0)", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 500 });
    const safetyMargin = Math.max(128, Math.ceil(1_000 * 0.05));
    assert.equal(safetyMargin, 128);

    const baseObj = { messages: [{ role: "user", content: "" }], max_tokens: 500 };
    const baseLen = Buffer.byteLength(JSON.stringify(baseObj), "utf8");
    const targetBytes = 372 * 4; // 1,488 bytes -> ceil(1488/4) = 372 tokens
    baseObj.messages[0].content = "X".repeat(targetBytes - baseLen);
    const body = JSON.stringify(baseObj);

    assert.equal(Buffer.byteLength(body, "utf8"), targetBytes);
    const res = accountSerializedProviderBody(body, policy);

    assert.equal(res.estimatedInputTokens, 372);
    assert.equal(res.outputReserveTokens, 500);
    assert.equal(res.safetyMarginTokens, 128);
    assert.equal(res.totalCommittedTokens, 1_000);
    assert.equal(res.remainingAllowanceTokens, 0);
    assert.equal(res.isAdmitted, true);
  });

  await t.test("rejects admission when 1 token over capacity (remaining allowance === -1)", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 500 });
    const baseObj = { messages: [{ role: "user", content: "" }], max_tokens: 500 };
    const baseLen = Buffer.byteLength(JSON.stringify(baseObj), "utf8");
    const targetBytes = 372 * 4 + 1; // 1,489 bytes -> ceil(1489/4) = 373 tokens
    baseObj.messages[0].content = "X".repeat(targetBytes - baseLen);
    const body = JSON.stringify(baseObj);

    assert.equal(Buffer.byteLength(body, "utf8"), targetBytes);
    const res = accountSerializedProviderBody(body, policy);

    assert.equal(res.estimatedInputTokens, 373);
    assert.equal(res.totalCommittedTokens, 1_001);
    assert.equal(res.remainingAllowanceTokens, -1);
    assert.equal(res.isAdmitted, false);
  });

  await t.test("handles large negative remaining allowance cleanly", () => {
    const policy = makeValidPolicy({ capacityTokens: 2_000, outputReserveTokens: 500 });
    const safetyMargin = Math.max(128, Math.ceil(2_000 * 0.05)); // 128
    const baseObj = { messages: [{ role: "user", content: "X".repeat(12_000) }], max_tokens: 500 };
    const body = JSON.stringify(baseObj);
    const bytes = Buffer.byteLength(body, "utf8");
    const estInput = Math.ceil(bytes / 4);

    const res = accountSerializedProviderBody(body, policy);
    assert.equal(res.isAdmitted, false);
    assert.equal(res.totalCommittedTokens, estInput + 500 + safetyMargin);
    assert.equal(res.remainingAllowanceTokens, 2_000 - (estInput + 500 + safetyMargin));
    assert(res.remainingAllowanceTokens < -1_000);
  });

  await t.test("working target calculation: floor((capacity - reserve - safetyMargin) * 0.8)", () => {
    const policy = makeValidPolicy({ capacityTokens: 32_768, outputReserveTokens: 8_192 });
    const body = makeValidBody({ max_tokens: 8_192 });
    const res = accountSerializedProviderBody(body, policy);

    assert.equal(res.workingTargetTokens, 18_349);
  });

  await t.test("working target is bounded >= 0 when headroom is negative", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 900 });
    const body = makeValidBody({ max_tokens: 900 });
    const res = accountSerializedProviderBody(body, policy);

    assert.equal(res.workingTargetTokens, 0);
  });

  await t.test("working target is 0 when headroom is exactly 0", () => {
    const policy = makeValidPolicy({ capacityTokens: 1_000, outputReserveTokens: 872 });
    const body = makeValidBody({ max_tokens: 872 });
    const res = accountSerializedProviderBody(body, policy);

    assert.equal(res.workingTargetTokens, 0);
  });
});

// =============================================================================
// 11. Pure Function Guarantees & Non-Mutation
// =============================================================================
test("11. Pure Function Guarantees & Non-Mutation", async (t) => {
  await t.test("never modifies input body string or policy object", () => {
    const policy: ContextBudgetPolicy = {
      version: 1,
      capacityTokens: 16_384,
      capacityProvenance: "manual",
      outputReserveTokens: 2_048,
      accountingPolicy: "estimated-openai-compatible-body-v1",
    };

    const policySnapshot = JSON.stringify(policy);
    const body = JSON.stringify({
      model: "example-legacy-qwen3.8:27b",
      messages: [{ role: "user", content: "immutable test" }],
      max_tokens: 2_048,
      extra_custom_field: { keep: "all", nested: [1, 2, 3] },
    });
    const bodySnapshot = body;

    const res = accountSerializedProviderBody(body, policy);

    assert.equal(body, bodySnapshot);
    assert.equal(JSON.stringify(policy), policySnapshot);
    assert.deepEqual(res.policy, policy);
    assert(Object.isFrozen(res.policy));
    assert(Object.isFrozen(res));
    assert.equal(res.outputReserveTokens, policy.outputReserveTokens);
  });

  await t.test("no additional old native framing reserve is added", () => {
    const policy = makeValidPolicy({ capacityTokens: 32_768, outputReserveTokens: 4_096 });
    const body = makeValidBody({ max_tokens: 4_096 });
    const res = accountSerializedProviderBody(body, policy);

    assert.equal(
      res.totalCommittedTokens,
      res.estimatedInputTokens + res.outputReserveTokens + res.safetyMarginTokens,
    );
  });
});


test("descriptor validation never reads inherited get accessors", () => {
  const original = Object.getOwnPropertyDescriptor(Object.prototype, "get");
  const policy = makeValidPolicy();
  const body = makeValidBody();
  let accesses = 0;
  let result: BodyAccountingResult | undefined;
  let failure: unknown;
  Object.defineProperty(Object.prototype, "get", {
    configurable: true,
    get() { accesses++; throw new Error("Inherited accessor invoked"); },
  });
  try {
    result = accountSerializedProviderBody(body, policy);
  } catch (error) {
    failure = error;
  } finally {
    Reflect.deleteProperty(Object.prototype, "get");
    if (original) Object.defineProperty(Object.prototype, "get", original);
  }
  assert.equal(accesses, 0);
  assert.equal(failure, undefined);
  assert.equal(result?.isAdmitted, true);
});
