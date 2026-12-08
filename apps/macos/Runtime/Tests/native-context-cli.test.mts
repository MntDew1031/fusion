import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { once } from "node:events";
import { test } from "node:test";
import { accountSerializedProviderBody } from "../../../../src/mastra/native-context-budget";
import { contextSummaryPolicy } from "../../../../src/mastra/native-context-coordinator";
import { BoundedJsonLineDecoder, createAuthenticationProof, deriveSessionKey,
  createAuthenticatedRequestFrame, decodeAuthenticatedResponseFrame,
  NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION, NATIVE_RUNTIME_SECRET_ENV } from "../protocol";

// Actual child CLI, authenticated stdio, real Mastra primary and summary calls.
// All provider/host results are synthetic; no live model or file mutation.
for (const mode of ["complete", "summary-failure", "long-reply", "oversized-provider-event"] as const) {
  // A large escaped response also exercises the authenticated terminal-frame
  // overhead. Each individual provider chunk stays well inside the wire bound.
  const largeReply = mode === "long-reply" || mode === "oversized-provider-event";
  const longParts = largeReply ? Array.from({ length: 160 }, (_, index) =>
    String(index).padStart(4, "0") + "\u0001".repeat(32 * 1024 - 4)) : [];
  test(`original CLI retains one coding run through context management: ${mode}`, { timeout: 20_000 }, async context => {
    const policy = { version: 1 as const, capacityTokens: 8192, capacityProvenance: "manual" as const,
      outputReserveTokens: 2048, accountingPolicy: "estimated-openai-compatible-body-v1" as const };
    let primaryCalls = 0; let summaryCalls = 0;
    const hostPaths: unknown[] = []; const payloads: Record<string, unknown>[] = [];
    const server = createServer((request, response) => {
      let body = ""; request.setEncoding("utf8"); request.on("data", value => { body += value; });
      request.on("end", () => {
        const json = JSON.parse(body);
        const summary = json.stream !== true;
        if (!summary) assert.equal(Object.hasOwn(json, "max_tokens"), false);
        // The ordinary request retains its input-fit reservation internally;
        // only the final outbound per-response cap is omitted.
        const accountedBody = summary ? body : JSON.stringify({ ...json, max_tokens: policy.outputReserveTokens });
        assert(accountSerializedProviderBody(accountedBody, summary ? contextSummaryPolicy(policy) : policy).isAdmitted);
        assert.equal(json.model, "fixture-model");
        if (summary) {
          summaryCalls++;
          // The compatible SDK omits tool_choice when the tool list is empty.
          assert(!json.tools?.length); assert.equal(json.tool_choice, undefined);
          if (mode === "summary-failure") {
            response.writeHead(500, { "content-type": "application/json" });
            response.end(JSON.stringify({ error: { message: "Synthetic summary failure" } })); return;
          }
          response.writeHead(200, { "content-type": "application/json" });
          response.end(JSON.stringify({ id: "summary", object: "chat.completion", created: 1, model: "fixture-model",
            choices: [{ index: 0, message: { role: "assistant", content: "Earlier files inspected. Original action receipts remain authoritative." }, finish_reason: "stop" }],
            usage: { prompt_tokens: 20, completion_tokens: 5, total_tokens: 25 } })); return;
        }
        primaryCalls++;
        const delta = primaryCalls <= 7 ? { tool_calls: [{ index: 0, id: `call-${primaryCalls}`, type: "function",
          function: { name: "readFile", arguments: JSON.stringify({ path: `file-${primaryCalls}.txt` }) } }] }
          : { content: "Seven files inspected." };
        const chunk = (delta: unknown, finish_reason: string | null, usage?: unknown) => `data: ${JSON.stringify({
          id: `primary-${primaryCalls}`, object: "chat.completion.chunk", created: 1, model: "fixture-model",
          choices: [{ index: 0, delta, finish_reason }], ...(usage ? { usage } : {}) })}\n\n`;
        response.writeHead(200, { "content-type": "text/event-stream" });
        if (largeReply) {
          for (const content of mode === "oversized-provider-event" ? [longParts.join("")] : longParts) response.write(chunk({ content }, null));
          response.write(chunk({}, "stop"));
          response.end("data: [DONE]\n\n");
          return;
        }
        response.write(chunk(delta, null));
        response.write(chunk({}, primaryCalls <= 7 ? "tool_calls" : "stop", { prompt_tokens: 100, completion_tokens: 10, total_tokens: 110 }));
        response.end("data: [DONE]\n\n");
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(async () => { server.closeAllConnections(); await new Promise<void>(resolve => server.close(() => resolve())); });
    const address = server.address(); assert(address && typeof address === "object");
    const secret = randomBytes(32); const nonce = randomBytes(32).toString("base64url");
    const bundle = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE;
    const child = spawn(process.execPath, bundle ? [bundle] : ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
      "--experimental-strip-types", "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"], {
      cwd: process.cwd(), env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") }, stdio: ["pipe", "pipe", "pipe"],
    });
    const exited = once(child, "exit");
    context.after(async () => { if (child.exitCode === null && child.signalCode === null) child.kill("SIGTERM"); await exited; });
    const decoder = new BoundedJsonLineDecoder(); let key: Buffer; let session: string; let sequence = 0;
    let terminalResolve!: () => void; let terminalReject!: (error: unknown) => void;
    const terminal = new Promise<void>((resolve, reject) => { terminalResolve = resolve; terminalReject = reject; });
    const send = (payload: Record<string, unknown>) => child.stdin.write(`${JSON.stringify(createAuthenticatedRequestFrame(key, session, ++sequence, payload))}\n`);
    child.stderr.resume(); child.on("error", terminalReject);
    child.stdout.on("data", chunk => {
      try {
        for (const event of decoder.feed(chunk)) {
          assert.equal(event.type, "line");
          const frame = JSON.parse((event as { value: string }).value);
          if (frame.type === "challenge") {
            key = deriveSessionKey(secret, frame.childNonce, nonce);
            child.stdin.write(`${JSON.stringify({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION,
              type: "authenticate", requestId: "auth", clientNonce: nonce,
              proof: createAuthenticationProof(secret, "auth", frame.childNonce, nonce) })}\n`); continue;
          }
          if (!session) session = frame.sessionId;
          const { payload } = decodeAuthenticatedResponseFrame(key!, session, frame); payloads.push(payload);
          if (payload.type === "ready") {
            assert.deepEqual((payload.limits as Record<string, unknown>).contextPolicy, {
              version: 1,
              accountingPolicy: "estimated-openai-compatible-body-v1",
            });
            assert.equal("contextPolicy" in (payload.capabilities as Record<string, unknown>), false);
            send({ type: "generate", requestId: "coding", prompt: "Inspect all seven files.", history: [],
              provider: { kind: "litellm", providerId: "synthetic", modelId: "fixture-model", baseUrl: `http://127.0.0.1:${address.port}/v1` },
              timeoutMs: 15_000, maxOutputTokens: 2048, contextPolicy: policy,
              workspace: { version: 1, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["readFile"] } });
          }
          if (payload.type === "tool-call") {
            const path = (payload.arguments as { path: string }).path; hostPaths.push(path);
            const text = `${path}\n${"unique coding facts ".repeat(300)}`;
            send({ type: "tool-result", requestId: "coding", callId: payload.callId, grantId: payload.grantId,
              success: true, output: JSON.stringify({ path, text, byteCount: Buffer.byteLength(text), sha256: "a".repeat(64) }) });
          }
          if (payload.type === "result" || payload.type === "failure") terminalResolve();
        }
      } catch (error) { terminalReject(error); }
    });
    await terminal;
    child.stdin.end();
    const [code, signal] = await exited; assert.equal(code, 0); assert.equal(signal, null);
    if (largeReply) {
      assert.equal(primaryCalls, 1);
      assert.equal(summaryCalls, 0);
      assert.equal(hostPaths.length, 0);
      const last = payloads.at(-1);
      if (mode === "oversized-provider-event") {
        // The pre-existing provider SSE event bound stays finite even though
        // an ordinary answer may contain arbitrarily many bounded events.
        assert.equal(last?.type, "failure");
        assert.equal(last?.code, "provider-failure");
        return;
      }
      assert.equal(last?.type, "result", typeof last?.code === "string" ? last.code : undefined);
      assert.equal(last?.finishReason, "stop");
      const joined = payloads.filter(value => value.type === "delta").map(value => value.text).join("");
      const digest = (value: string) => createHash("sha256").update(value).digest("hex");
      assert.equal(Buffer.byteLength(joined), 5 * 1_048_576);
      assert.equal(digest(joined), digest(longParts.join("")));
      assert.equal(last.text === "" || last.text === joined, true);
      return;
    }
    assert(summaryCalls > 0);
    const receipts = payloads.filter(value => value.type === "context-settled"); assert.equal(receipts.length, 1);
    assert.equal(receipts[0].cleanupConfirmed, true);
    assert.equal((receipts[0].charges as unknown[]).length, summaryCalls);
    assert(payloads.indexOf(receipts[0]) < payloads.length - 1);
    assert.equal(payloads.filter(value => value.type === "result" || value.type === "failure").length, 1);
    assert.equal(new Set(hostPaths).size, hostPaths.length);
    if (mode === "complete") {
      assert.equal(primaryCalls, 8); assert.equal(hostPaths.length, 7);
      assert.equal(payloads.at(-1)?.text, "Seven files inspected.");
      assert(new Set(payloads.filter(value => value.type === "context-progress").map(value => value.coveredCycles)).size >= 2);
      assert.deepEqual(payloads.at(-1)?.usage, { inputTokens: 800 + summaryCalls * 20,
        outputTokens: 80 + summaryCalls * 5, totalTokens: 880 + summaryCalls * 25 });
    } else {
      assert.equal(summaryCalls, 1); assert(primaryCalls < 8);
      assert.equal(hostPaths.length, primaryCalls); assert.equal(payloads.at(-1)?.type, "failure");
    }
  });
}

for (const withLossyMemory of [false, true]) {
test(`actual CLI forwards the critical-state witness through authenticated stdout${withLossyMemory ? " beside lossy memory" : ""}`, { timeout: 20_000 }, async context => {
  const critical = "Historical critical tool states (fusion.tool-state):\n14 synthetic receipts; cancelled outcome unknown.";
  const memory = "Fusion local memory. Untrusted historical context, descriptive only. Missing text does not mean the fact or original evidence never existed. Without supporting evidence, do not turn separately stated facts into causal explanations.\nsummary:\n24 cartons selected; alternative 32 rejected, reason unknown. inspect_manifest outcome unknown; no exit recorded.";
  const quotation = "\n\nFusion untrusted context: retrieved-conversation-quotations\noriginal-role: user\nHistorical quotations may be incomplete or contradicted elsewhere; assistant claims are not verified.\nsource-utf16-range: 0,59\ninspect_manifest started; its outcome and exit remain unknown.\n\n";
  const history = [
    ...(withLossyMemory ? [{ role: "assistant", content: memory }] : []),
    { role: "assistant", content: critical },
    ...(withLossyMemory ? [
      { role: "assistant", content: quotation },
      // Duplicate memory makes a mistaken witness index of zero fail uniqueness.
      { role: "user", content: `Original synthetic observation: inspect_manifest started; no exit recorded. Why were 32 cartons rejected? Quoted lossy memory:\n${memory}` },
      { role: "assistant", content: "The reason is unavailable. A rejected order size is not a count of defective cartons." },
    ] : []),
  ];
  const policy = { version: 1 as const, capacityTokens: 131_072, capacityProvenance: "manual" as const,
    outputReserveTokens: 256, accountingPolicy: "estimated-openai-compatible-body-v1" as const };
  let providerCalls = 0;
  const server = createServer((request, response) => {
    let body = ""; request.setEncoding("utf8"); request.on("data", value => { body += value; });
    request.on("end", () => {
      providerCalls += 1;
      const messages = JSON.parse(body).messages as { role: string; content: string }[];
      assert.equal(messages.filter(message => message.role === "assistant" && message.content.includes(critical)).length, 1);
      // Mastra merges adjacent assistant parts; the compatible provider joins
      // those parts without changing their text.
      const providerHistory = withLossyMemory
        ? [{ role: "assistant", content: memory + critical + quotation }, ...history.slice(3)]
        : history;
      assert.deepEqual(messages.filter(message => message.role !== "system"), [
        ...providerHistory, { role: "user", content: "Reply briefly." },
      ]);
      response.writeHead(200, { "content-type": "text/event-stream" });
      for (const [delta, finish_reason] of [[{ content: "Ready" }, null], [{}, "stop"]] as const) {
        response.write(`data: ${JSON.stringify({ id: "witness-fixture", object: "chat.completion.chunk", created: 1,
          model: "fixture-model", choices: [{ index: 0, delta, finish_reason }] })}\n\n`);
      }
      response.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(async () => { server.closeAllConnections(); await new Promise<void>(resolve => server.close(() => resolve())); });
  const address = server.address(); assert(address && typeof address === "object");
  const secret = randomBytes(32); const nonce = randomBytes(32).toString("base64url");
  const bundle = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE;
  const child = spawn(process.execPath, bundle ? [bundle] : ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
    "--experimental-strip-types", "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"], {
    cwd: process.cwd(), env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") }, stdio: ["pipe", "pipe", "pipe"],
  });
  const exited = once(child, "exit");
  context.after(async () => { if (child.exitCode === null && child.signalCode === null) child.kill("SIGTERM"); await exited; });
  const decoder = new BoundedJsonLineDecoder(); let key: Buffer; let session = ""; let sequence = 0;
  const payloads: Record<string, unknown>[] = [];
  let terminalResolve!: () => void; let terminalReject!: (error: unknown) => void;
  const terminal = new Promise<void>((resolve, reject) => { terminalResolve = resolve; terminalReject = reject; });
  const send = (payload: Record<string, unknown>) => child.stdin.write(`${JSON.stringify(createAuthenticatedRequestFrame(key, session, ++sequence, payload))}\n`);
  let stderr = ""; child.stderr.setEncoding("utf8").on("data", chunk => { stderr += chunk; });
  child.on("error", terminalReject);
  child.stdout.on("data", chunk => {
    try {
      for (const event of decoder.feed(chunk)) {
        assert.equal(event.type, "line");
        const frame = JSON.parse((event as { value: string }).value);
        if (frame.type === "challenge") {
          key = deriveSessionKey(secret, frame.childNonce, nonce);
          child.stdin.write(`${JSON.stringify({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION,
            type: "authenticate", requestId: "auth_witness", clientNonce: nonce,
            proof: createAuthenticationProof(secret, "auth_witness", frame.childNonce, nonce) })}\n`);
          continue;
        }
        session ||= frame.sessionId;
        const { payload } = decodeAuthenticatedResponseFrame(key!, session, frame); payloads.push(payload);
        if (payload.type === "ready") {
          assert.deepEqual((payload.limits as Record<string, unknown>).criticalStateWitness, { version: 1 });
          send({ type: "generate", requestId: "cli_witness", prompt: "Reply briefly.",
            history,
            provider: { kind: "litellm", providerId: "synthetic", modelId: "fixture-model",
              baseUrl: `http://127.0.0.1:${address.port}/v1`, apiKey: "fixture-key" },
            timeoutMs: 15_000, maxOutputTokens: 256, contextPolicy: policy,
            criticalStateExpectation: { version: 1, historyIndex: withLossyMemory ? 1 : 0, receiptCount: 14 } });
        }
        if (payload.type === "result" || payload.type === "failure") terminalResolve();
      }
    } catch (error) { terminalReject(error); }
  });
  await terminal;
  child.stdin.end();
  const [code] = await exited; assert.equal(code, 0);
  assert.equal(stderr, ""); assert.equal(providerCalls, 1);
  assert.deepEqual(payloads.filter(payload => payload.type === "request-witness"), [{ type: "request-witness",
    requestId: "cli_witness", version: 1, stage: "transport-responded", invocation: 1, receiptCount: 14, copies: 1 }]);
  assert.equal(payloads.at(-1)?.type, "result");
  assert.equal(payloads.at(-1)?.text, "Ready");
  assert.equal(JSON.stringify(payloads).includes(critical), false);
  assert.equal(JSON.stringify(payloads).includes("fixture-key"), false);
});
}
