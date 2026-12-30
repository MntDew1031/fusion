import assert from "node:assert/strict";
import { createHmac, randomBytes } from "node:crypto";
import { createServer } from "node:http";
import { setTimeout as delay } from "node:timers/promises";
import { generateNativeLocalResponse } from "../mastra-engine";
import { type NativeBrowser, type NativeBrowserExecute, type NativeBrowserCall, NATIVE_BROWSER_MAX_CALLS, NATIVE_BROWSER_RESULT_BYTES, NATIVE_BROWSER_TOOL_NAMES } from "../../../../src/mastra/tools/native-browser-tool-schema";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { NATIVE_WORKSPACE_MAX_CALLS, NATIVE_WORKSPACE_TOOL_NAMES, NativeWorkspaceResultBudget, nativeWorkspaceReadContextBytes, nativeWorkspaceSchema, nativeWorkspaceInputSchemas, nativeWorkspaceFullAccessInputSchemas, nativeWorkspaceResultSchema, parseNativeWorkspaceInput } from "../../../../src/mastra/tools/native-workspace-tool-schema";
import { NATIVE_MEMORY_MAX_CALLS, NATIVE_MEMORY_TOOL_NAMES } from "../../../../src/mastra/tools/native-memory-tool-schema";
import { NATIVE_FAILURE_MESSAGES } from "../diagnostics";
import {
  BoundedJsonLineDecoder,
  NATIVE_RUNTIME_PROTOCOL,
  NATIVE_RUNTIME_VERSION,
  NativeRuntimeProtocol,
  RUNTIME_LIMITS,
  nativeFileAssistanceSchema,
  createAuthenticatedRequestFrame,
  createAuthenticationProof,
  decodeAuthenticatedResponseFrame,
  deriveSessionKey,
  parseBootstrapSecret,
  validatePrivateModelBaseUrl,
  type GenerateRequest,
  type NativeGenerate,
  type RuntimeOutput,
} from "../protocol";

const readOutput = (text: string, path = "test.yaml") => JSON.stringify({ path, text, byteCount: Buffer.byteLength(text, "utf8"), sha256: "a".repeat(64) });

const fileContext = { version: 1 as const, contextId: "12345678-1234-1234-1234-123456789abc", mode: "replace" as const, displayName: "example.swift", text: "before\r\n" };

const browserCapabilities = { version: 1, toolNames: [...NATIVE_BROWSER_TOOL_NAMES], maximumResultUTF8Bytes: 65536, maximumResultUTF8BytesPerTurn: 524288, maximumCallsPerTurn: NATIVE_BROWSER_MAX_CALLS };
const memoryCapabilities = { version: 1, toolNames: [...NATIVE_MEMORY_TOOL_NAMES], maximumCallsPerTurn: NATIVE_MEMORY_MAX_CALLS };
const workspaceCapabilities = { version: 6, maximumFileUTF8Bytes: 262144, maximumFragmentUTF8Bytes: 16384, maximumReadContextUTF8BytesPerTurn: 1048576, maximumResultUTF8BytesPerTurn: 8388608, maximumFrameBytes: 4194304, approvalToolNames: ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"], toolNames: [...NATIVE_WORKSPACE_TOOL_NAMES], maximumResultUTF8Bytes: 2097152, maximumCallsPerTurn: NATIVE_WORKSPACE_MAX_CALLS, maximumApprovalWaitMs: 600000, maximumExecutionWaitMs: 605000 };
const workspace = { version: 1 as const, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["listDirectory", "readFile", "searchFiles"] as ("listDirectory" | "readFile" | "searchFiles")[] };
const localWorkerWorkspace = {
  version: 2 as const,
  grantId: workspace.grantId,
  tools: ["readFile", "runCommand"] as ("readFile" | "runCommand")[],
  declaredCommandIds: ["aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"],
};
const localWorkerPolicy = {
  version: 1 as const,
  capacityTokens: 32_768,
  capacityProvenance: "advertised" as const,
  outputReserveTokens: 256,
  accountingPolicy: "estimated-openai-compatible-body-v1" as const,
};
const workspaceCall = { callId: "provider-controlled-call-id", grantId: workspace.grantId, toolName: "readFile" as const, arguments: { path: "test.yaml" } };

test("invalid tool call diagnostics are authenticated, masked and capped per request", async () => {
  const harness = createHarness(async (...args) => {
    const report = args[12];
    assert(report);
    await report({ reason: "invalid-json", preview: '{"x":x}' });
    await report({ reason: "unknown-tool", preview: '[{"x":x}]' });
    await report({ reason: "invalid-arguments", preview: '{"x":x}' });
    await report({ reason: "invalid-json", preview: '{"x":x}' });
    await report({ reason: "invalid-json", preview: '{"secret":x}' });
    await args[2]("Finished");
    return { text: "Finished", finishReason: "stop" };
  });
  send(harness, request());
  const terminal = await waitForPayload(harness, payload => payload.type === "result" || payload.type === "failure");
  assert.equal(terminal.type, "result", JSON.stringify(terminal));
  const diagnostics = decodedResponses(harness).map(({ payload }) => payload)
    .filter(payload => payload.type === "invalid-tool-call");
  assert.deepEqual(diagnostics.map(({ reason, preview }) => [reason, preview]), [
    ["invalid-json", '{"x":x}'], ["unknown-tool", '[{"x":x}]'], ["invalid-arguments", '{"x":x}'],
  ]);
  harness.runtime.close();
});

test("v4 complete-file golden vectors preserve worst-case escaped UTF8 within4MiB", async () => {
  const fixture = JSON.parse(readFileSync(new URL("./Fixtures/workspace-limits-v4.json", import.meta.url), "utf8"));
  for (const vector of fixture.vectors) {
    const text = vector.unit.repeat(vector.count);
    assert.equal(Buffer.byteLength(text), vector.byteCount);
    assert(nativeWorkspaceInputSchemas.createFile.safeParse({ path: "test.yaml", text }).success);
    assert(!nativeWorkspaceInputSchemas.createFile.safeParse({ path: "test.yaml", text: "x".repeat(fixture.fileBytes + 1) }).success);
    const harness = createHarness(async (_request, _signal, _delta, execute) => {
      const result = await execute(workspaceCall);
      assert.equal(JSON.parse(result.output).text, text);
      return { text: "", finishReason: "stop" };
    });
    send(harness, request({ workspace }));
    const call = await waitForPayload(harness, payload => payload.type === "tool-call");
    const output = JSON.stringify({ path: "test.yaml", text, byteCount: vector.byteCount, sha256: vector.sha256 });
    assert(Buffer.byteLength(output) <= fixture.resultBytes);
    const frame = send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output });
    assert(Buffer.byteLength(JSON.stringify(frame)) <= fixture.frameBytes);
    await waitForPayload(harness, payload => payload.type === "result"); harness.runtime.close();
  }
});

test("range/edit schemas and decoded context budgets reject bypasses at exactlimits", () => {
  const edit = { path: "test.yaml", expectedHash: "a".repeat(64), oldText: "old", newText: "" };
  assert(nativeWorkspaceInputSchemas.editFile.safeParse(edit).success);
  for (const change of [{ oldText: "" }, { oldText: "x".repeat(16385) }, { newText: "x".repeat(16385) }, { expectedHash: "bad" }, { text: "unexpected" }]) assert(!nativeWorkspaceInputSchemas.editFile.safeParse({ ...edit, ...change }).success);
  for (const value of [{ startLine: 0, maxLines: 1 }, { startLine: 1, maxLines: 201 }, { startLine: 1.5, maxLines: 1 }]) assert(!nativeWorkspaceInputSchemas.readFileRange.safeParse({ path: "test.yaml", ...value }).success);
  const rangeCall = { ...workspaceCall, toolName: "readFileRange" as const, arguments: { path: "test.yaml", startLine: 1, maxLines: 200 } };
  const range = { path: "test.yaml", text: "line\n", byteCount: 5, sha256: "a".repeat(64), fullFileByteCount: 100, totalLines: 20, startLine: 1, endLine: 1, truncated: true, nextStartLine: 2 };
  assert.equal(nativeWorkspaceReadContextBytes(rangeCall, { success: true, output: JSON.stringify(range) }), 5);
  for (const change of [{ byteCount: 0 }, { text: "x".repeat(16385), byteCount: 16385 }, { secret: "bypass" }, { nextStartLine: null }, { path: "other" }]) assert.throws(() => nativeWorkspaceReadContextBytes(rangeCall, { success: true, output: JSON.stringify({ ...range, ...change }) }));
  const budget = new NativeWorkspaceResultBudget();
  for (let index = 0; index < 4; index++) budget.accept(workspaceCall, { success: true, output: readOutput("x".repeat(262144)) });
  assert.throws(() => budget.accept(workspaceCall, { success: true, output: readOutput("x") }));
  const encodedBudget = new NativeWorkspaceResultBudget();
  const directoryCall = { ...workspaceCall, toolName: "listDirectory" as const, arguments: { path: "." } };
  for (let index = 0; index < 4; index++) encodedBudget.accept(directoryCall, { success: true, output: "x".repeat(2097152) });
  assert.throws(() => encodedBudget.accept(directoryCall, { success: true, output: "x" }));
  assert.throws(() => new NativeWorkspaceResultBudget().accept(workspaceCall, { success: false, output: "x".repeat(4097) }));
});

test("protocol refuses the fifthfull read before modelcontinuation", async () => {
  let completed = 0;
  const harness = createHarness(async (_request, _signal, _delta, execute) => {
    for (let index = 0; index < 5; index++) { await execute(workspaceCall); completed++; }
    return { text: "" };
  });
  send(harness, request({ workspace }));
  const seen = new Set();
  for (let index = 0; index < 5; index++) {
    const call = await waitForPayload(harness, payload => payload.type === "tool-call" && !seen.has(payload.callId)); seen.add(call.callId);
    send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: readOutput("x".repeat(262144)) });
  }
  await flushMicrotasks(); assert.equal(completed, 4); assert(harness.runtime.isRejected);
  assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result")); harness.runtime.close();
});

test("Local Worker profiles block the workspace action past the budget with a fixed failure before native dispatch", async () => {
  let completed = 0;
  const harness = createHarness(async (_request, _signal, _delta, execute, _browser, _progress, settle) => {
    try {
      for (let index = 0; index <= NATIVE_WORKSPACE_MAX_CALLS; index++) {
        await execute(workspaceCall);
        completed++;
      }
    } catch (error) {
      await settle([]);
      throw error;
    }
    return { text: "" };
  });
  send(harness, request({ inferenceProfile: "local-worker", contextPolicy: localWorkerPolicy, workspace }));
  const seen = new Set<string>();
  for (let index = 0; index < NATIVE_WORKSPACE_MAX_CALLS; index++) {
    const call = await waitForPayload(harness, payload => payload.type === "tool-call" && !seen.has(String(payload.callId)));
    seen.add(String(call.callId));
    send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId,
      grantId: call.grantId, success: true, output: readOutput(`contents-${index}`) });
  }
  const failure = await waitForPayload(harness, payload => payload.type === "failure");
  assert.equal(failure.code, "workspace-call-budget-exhausted");
  assert.equal(failure.message, NATIVE_FAILURE_MESSAGES["workspace-call-budget-exhausted"]);
  assert.equal(completed, NATIVE_WORKSPACE_MAX_CALLS);
  assert.equal(decodedResponses(harness).filter(({ payload }) => payload.type === "tool-call").length, NATIVE_WORKSPACE_MAX_CALLS);
  harness.runtime.close();
});

test("workspace input grants and operation arguments fail closed at UTF8 and path boundaries", () => {
  assert(nativeWorkspaceSchema.safeParse(workspace).success);
  for (const tools of [[], ["readFile", "readFile"], ["terminal"]]) assert(!nativeWorkspaceSchema.safeParse({ ...workspace, tools }).success);
  assert(!nativeWorkspaceSchema.safeParse({ ...workspace, grantId: workspace.grantId.toUpperCase() }).success);
  for (const path of [".", "..", "a/../b", "/tmp/file", "a//b", "a\\b", "a\u202E", "\uD800", "é".repeat(513)]) {
    assert(!nativeWorkspaceInputSchemas.readFile.safeParse({ path }).success, path);
  }
  assert(nativeWorkspaceInputSchemas.listDirectory.safeParse({ path: "." }).success);
  assert(!nativeWorkspaceInputSchemas.readFile.safeParse({ path: "a", shell: "touch file" }).success);
  assert(!nativeWorkspaceInputSchemas.searchFiles.safeParse({ path: ".", query: "é".repeat(129) }).success);
  assert(!nativeWorkspaceInputSchemas.createFile.safeParse({ path: "a", text: "é".repeat(131073) }).success);
  assert(nativeWorkspaceInputSchemas.createFile.safeParse({ path: "a", text: "é".repeat(8192) }).success);
  assert(!nativeWorkspaceInputSchemas.replaceFile.safeParse({ path: "a", text: "new" }).success);
  assert(!nativeWorkspaceResultSchema.safeParse({ success: true, output: "é".repeat(1048577) }).success);
});

test("Local Worker declared command grants reject raw shell text at every parser boundary", () => {
  const commandId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  const declared = nativeWorkspaceSchema.parse({
    version: 2,
    grantId: workspace.grantId,
    tools: ["readFile", "runCommand"],
    declaredCommandIds: [commandId],
  });
  assert.equal(nativeWorkspaceSchema.safeParse({ ...declared, version: 1 }).success, false);
  assert.equal(nativeWorkspaceSchema.safeParse({ version: 2, grantId: workspace.grantId, tools: ["runCommand"] }).success, false);
  assert.deepEqual(parseNativeWorkspaceInput(declared, "runCommand", { path: ".", commandId }), { path: ".", commandId });
  for (const input of [
    { path: ".", command: "git status --short" },
    { path: ".", commandId: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee" },
    { path: "subdir", commandId },
    { path: ".", commandId, timeoutSeconds: 120 },
  ]) assert.throws(() => parseNativeWorkspaceInput(declared, "runCommand", input));
  assert.deepEqual(parseNativeWorkspaceInput(workspace, "runCommand", { path: ".", command: "git status --short" }), { path: ".", command: "git status --short" });
});

test("authenticated workspace calls continue on exact host results and use runtime UUIDs", async () => {
  const received: unknown[] = [];
  const harness = createHarness(async (_request, _signal, delta, execute) => {
    received.push(await execute(workspaceCall));
    received.push(await execute({ ...workspaceCall, toolName: "listDirectory", arguments: { path: "." } }));
    await delta("Inspected."); return { text: "Inspected.", finishReason: "stop" };
  });
  send(harness, request({ workspace }));
  const first = await waitForPayload(harness, (value) => value.type === "tool-call");
  assert.match(String(first.callId), /^[0-9a-f-]{36}$/);
  assert.notEqual(first.callId, workspaceCall.callId);
  assert.deepEqual(first.arguments, { path: "test.yaml" });
  send(harness, { type: "tool-result", requestId: first.requestId, callId: first.callId, grantId: first.grantId, success: true, output: readOutput("file text") });
  const second = await waitForPayload(harness, (value) => value.type === "tool-call" && value.callId !== first.callId);
  send(harness, { type: "tool-result", requestId: second.requestId, callId: second.callId, grantId: second.grantId, success: false, output: "Directory unavailable." });
  assert.equal((await waitForPayload(harness, (value) => value.type === "result")).text, "Inspected.");
  assert.deepEqual(received, [{ success: true, output: readOutput("file text") }, { success: false, output: "Directory unavailable." }]);
});

test("workspace results reject foreign run, grant, call, unknown fields, invalid output and replay", async () => {
  for (const mismatch of [
    { requestId: "foreign" }, { grantId: "aaaaaaaa-1234-1234-1234-123456789abc" },
    { callId: "aaaaaaaa-1234-1234-1234-123456789abc" }, { extra: true },
    { output: "é".repeat(1048577) }, { output: "\uD800" },
  ]) {
    let continued = false;
    const harness = createHarness(async (_request, _signal, _delta, execute) => {
      await execute(workspaceCall); continued = true; return { text: "" };
    });
    send(harness, request({ workspace }));
    const call = await waitForPayload(harness, (value) => value.type === "tool-call");
    send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: readOutput("ok"), ...mismatch });
    await waitForPayload(harness, (value) => value.type === "failure");
    assert(harness.runtime.isRejected); assert.equal(continued, false);
  }
  const harness = createHarness(async (_request, _signal, _delta, execute) => { await execute(workspaceCall); return { text: "" }; });
  send(harness, request({ workspace }));
  const call = await waitForPayload(harness, (value) => value.type === "tool-call");
  const result = { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: readOutput("ok") };
  send(harness, result);
  await waitForPayload(harness, (value) => value.type === "result");
  send(harness, result); // Fresh valid envelope still cannot replay the tool result.
  assert(harness.runtime.isRejected);
});

test("workspace cancellation and timeout drain outstanding waiters without claiming completion", async () => {
  for (const mode of ["cancel", "timeout"] as const) {
    let drained = false;
    const harness = createHarness(async (_request, _signal, _delta, execute) => {
      try { await execute(workspaceCall); } finally { drained = true; }
      return { text: "" };
    });
    send(harness, request({ workspace, timeoutMs: 1000 }));
    await waitForPayload(harness, (value) => value.type === "tool-call");
    if (mode === "cancel") send(harness, { type: "cancel", requestId: "cancel_workspace", targetRequestId: "request_1" });
    assert.equal((await waitForPayload(harness, (value) => value.type === "failure")).code, mode === "cancel" ? "cancelled" : "timeout");
    assert(drained);
    assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result"));
    harness.runtime.close();
  }
});

const mutationWorkspace = { ...workspace, tools: ["createFile" as const] };
const mutationCall = { ...workspaceCall, toolName: "createFile" as const, arguments: { path: "new.txt", text: "complete file" } };
const flushMicrotasks = async () => { for (let i = 0; i < 40; i++) await Promise.resolve(); };
const approvalFrame = (call: Record<string, unknown>, state = "waiting") => ({
  type: "tool-approval", requestId: call.requestId, callId: call.callId, grantId: call.grantId, state,
});

test("delete keeps its project boundary and accepts a declined native review", async () => {
  assert(!nativeWorkspaceFullAccessInputSchemas.trashPath.safeParse({ path: "/tmp/sample" }).success);
  assert(!nativeWorkspaceInputSchemas.trashPath.safeParse({ path: "../sample" }).success);
  const deletion = { ...workspaceCall, toolName: "trashPath" as const, arguments: { path: "folder/sample.txt" } };
  const harness = createHarness(async (_request, _signal, delta, execute) => {
    const result = await execute(deletion);
    assert.deepEqual(result, { success: false, output: "The delete was declined." });
    await delta("The file was kept.");
    return { text: "The file was kept.", finishReason: "stop" };
  });
  try {
    send(harness, request({ workspace: { ...workspace, tools: ["trashPath"] } }));
    const call = await waitForPayload(harness, (payload) => payload.type === "tool-call");
    assert.equal(call.toolName, "trashPath");
    send(harness, approvalFrame(call));
    send(harness, approvalFrame(call, "resumed"));
    send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId,
      grantId: call.grantId, success: false, output: "The delete was declined." });
    const terminal = await waitForPayload(harness, (payload) => payload.type === "result" || payload.type === "failure");
    assert.equal(terminal.type, "result", JSON.stringify(terminal));
    assert.equal(terminal.text, "The file was kept.");
  } finally {
    harness.runtime.close();
  }
});

test("native approval pauses a 120sec generation across 5min and resumes only its remaining budget", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let now = 0;
  t.mock.method(performance, "now", () => now);
  let drained = false;
  const harness = createHarness(async (_request, signal, _delta, execute) => {
    await execute(mutationCall);
    await new Promise<void>((_, reject) => signal.addEventListener("abort", () => { drained = true; reject(signal.reason); }));
    return { text: "" };
  });
  send(harness, request({ workspace: mutationWorkspace, timeoutMs: 120000 }));
  await flushMicrotasks();
  const call = decodedResponses(harness).find(({ payload }) => payload.type === "tool-call")!.payload;
  now += 30000; t.mock.timers.tick(30000);
  send(harness, approvalFrame(call));
  now += 300000; t.mock.timers.tick(300000); await flushMicrotasks();
  assert(!decodedResponses(harness).some(({ payload }) => payload.type === "failure"));
  send(harness, approvalFrame(call, "resumed"));
  send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: "created" });
  await flushMicrotasks();
  now += 89999; t.mock.timers.tick(89999); await flushMicrotasks(); assert.equal(drained, false);
  now += 1; t.mock.timers.tick(1); await flushMicrotasks();
  assert.equal(drained, true);
  assert(decodedResponses(harness).some(({ payload }) => payload.code === "timeout"));
  harness.runtime.close();
});

test("native approval expires at10min and cancellation drains the pending operation", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  t.mock.method(performance, "now", () => 0);
  for (const action of ["expire", "cancel"]) {
    let drained = false;
    const harness = createHarness(async (_request, _signal, _delta, execute) => {
      try { await execute(mutationCall); } finally { drained = true; }
      return { text: "" };
    });
    send(harness, request({ workspace: mutationWorkspace })); await flushMicrotasks();
    const call = decodedResponses(harness).find(({ payload }) => payload.type === "tool-call")!.payload;
    send(harness, approvalFrame(call));
    if (action === "expire") {
      t.mock.timers.tick(599999); await flushMicrotasks(); assert.equal(drained, false);
      t.mock.timers.tick(1);
    } else send(harness, { type: "cancel", requestId: "cancel_approval", targetRequestId: call.requestId });
    await flushMicrotasks(); assert.equal(drained, true);
    assert(decodedResponses(harness).some(({ payload }) => payload.code === (action === "expire" ? "timeout" : "cancelled")));
    assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result"));
    harness.runtime.close();
  }
});

test("approval rejects wrong identities, read tools, duplicate phases and result before resume", async () => {
  for (const action of ["wrong-call", "wrong-grant", "wrong-run", "extra", "read", "resume-first", "duplicate", "result-pending"]) {
    const harness = createHarness(async (_request, _signal, _delta, execute) => {
      await execute(action === "read" ? workspaceCall : mutationCall); return { text: "" };
    });
    send(harness, request({ workspace: action === "read" ? workspace : mutationWorkspace }));
    const call = await waitForPayload(harness, (payload) => payload.type === "tool-call");
    const phase = approvalFrame(call);
    if (action === "wrong-call") phase.callId = "ffffffff-ffff-ffff-ffff-ffffffffffff";
    if (action === "wrong-grant") phase.grantId = "ffffffff-ffff-ffff-ffff-ffffffffffff";
    if (action === "wrong-run") phase.requestId = "other";
    if (action === "resume-first") phase.state = "resumed";
    send(harness, action === "extra" ? { ...phase, extra: true } : phase);
    if (action === "duplicate") send(harness, phase);
    if (action === "result-pending") send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: "created" });
    assert(harness.runtime.isRejected, action);
    harness.runtime.close();
  }
});

test("directory and move approval bind identity, wait, cancel and reject replay", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  t.mock.method(performance, "now", () => 0);
  for (const toolName of ["createDirectory", "movePath", "editFile"] as const) {
    for (const action of ["resume", "cancel", "replay", "foreign-call", "foreign-grant", "foreign-run"]) {
      let drained = false;
      const harness = createHarness(async (_request, _signal, _delta, execute) => {
        try { await execute({ ...workspaceCall, toolName, arguments: toolName === "createDirectory" ? { path: "Sources" } : toolName === "editFile" ? { path: "test.yaml", expectedHash: "a".repeat(64), oldText: "before", newText: "after" } : { path: "before.txt", destination: "after.txt" } }); }
        finally { drained = true; }
        return { text: "", finishReason: "stop" };
      });
      send(harness, request({ workspace: { ...workspace, tools: [toolName] }, timeoutMs: 1000 }));
      await flushMicrotasks();
      const call = decodedResponses(harness).find(({ payload }) => payload.type === "tool-call")!.payload;
      const phase = approvalFrame(call);
      if (action === "foreign-call") phase.callId = "ffffffff-ffff-ffff-ffff-ffffffffffff";
      if (action === "foreign-grant") phase.grantId = "ffffffff-ffff-ffff-ffff-ffffffffffff";
      if (action === "foreign-run") phase.requestId = "other";
      send(harness, phase);
      if (action.startsWith("foreign")) assert(harness.runtime.isRejected);
      else {
        t.mock.timers.tick(2000); await flushMicrotasks(); assert.equal(drained, false);
        if (action === "cancel") send(harness, { type: "cancel", requestId: "cancel_directory", targetRequestId: call.requestId });
        else if (action === "replay") { send(harness, phase); assert(harness.runtime.isRejected); }
        else {
          send(harness, approvalFrame(call, "resumed"));
          send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: "verified" });
        }
      }
      await flushMicrotasks(); assert.equal(drained, true);
      assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), action === "resume");
      harness.runtime.close();
    }
  }
});

test("workspace forbids ungranted tools, concurrent calls, and host operations past the budget", async () => {
  let rejectedConcurrent = false;
  const harness = createHarness(async (_request, _signal, _delta, execute) => {
    await assert.rejects(execute({ ...workspaceCall, toolName: "createFile", arguments: { path: "a", text: "no" } }));
    for (let i = 0; i < NATIVE_WORKSPACE_MAX_CALLS; i++) {
      const pending = execute(workspaceCall);
      await assert.rejects(execute(workspaceCall)); rejectedConcurrent = true;
      await pending;
    }
    await assert.rejects(execute(workspaceCall));
    return { text: "", finishReason: "stop" };
  });
  send(harness, request({ workspace }));
  const seen = new Set();
  for (let i = 0; i < NATIVE_WORKSPACE_MAX_CALLS; i++) {
    const call = await waitForPayload(harness, (value) => value.type === "tool-call" && !seen.has(value.callId));
    seen.add(call.callId);
    send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: readOutput("ok") });
  }
  await waitForPayload(harness, (value) => value.type === "result");
  assert.equal(seen.size, NATIVE_WORKSPACE_MAX_CALLS); assert(rejectedConcurrent);
});

test("workspace generation cannot also request inert file assistance", async () => {
  let called = false;
  const harness = createHarness(async () => { called = true; return { text: "" }; });
  send(harness, request({ workspace, fileAssistance: fileContext }));
  assert.equal((await waitForPayload(harness, (value) => value.type === "failure")).code, "invalid-request");
  assert.equal(called, false);
});

test("shared v3 golden frames authenticate exact escaped Unicode bytes and workspace exchanges", () => {
  const fixture = JSON.parse(readFileSync(new URL("./Fixtures/native-file-assistance-v3.json", import.meta.url), "utf8"));
  const key = Buffer.from(fixture.sessionKeyHex, "hex");
  for (const row of fixture.requests) {
    assert.deepEqual(createAuthenticatedRequestFrame(key, fixture.sessionId, 1, row.payload), row.frame);
    assert.equal(JSON.stringify(row.frame), row.serialized);
    assert.equal(Buffer.byteLength(row.serialized), row.frameByteCount);
  }
  for (const row of fixture.responses) {
    assert.deepEqual(decodeAuthenticatedResponseFrame(key, fixture.sessionId, row.frame).payload, row.payload);
    assert.equal(JSON.stringify(row.frame), row.serialized);
    assert.equal(Buffer.byteLength(row.serialized), row.frameByteCount);
  }
});

test("file request bound includes escaping and outer base64 authenticated frame", async () => {
  let called = false;
  const harness = createHarness(async () => { called = true; return { text: "" }; });
  // Valid 16KiB file text, but escaping expands beyond the unchanged 64KiB frame.
  const text = "\u0001".repeat(16384);
  assert(nativeFileAssistanceSchema.safeParse({ ...fileContext, text }).success);
  send(harness, request({ fileAssistance: { ...fileContext, text } }));
  const failure = await waitForPayload(harness, (value) => value.type === "failure");
  assert.equal(failure.code, "frame-too-large"); assert.equal(called, false);
});

test("file explanations are byte bounded and oversized final envelope never publishes proposal", async () => {
  const proposal = { version: 1, mode: "replace", contextId: fileContext.contextId, text: "after" } as const;
  const harness = createHarness(async (_request, _signal, delta) => {
    await delta("é".repeat(8193)); return { text: "é".repeat(8193), finishReason: "tool-calls", proposal };
  });
  send(harness, request({ fileAssistance: fileContext }));
  const failure = await waitForPayload(harness, (value) => value.type === "failure");
  assert.equal(failure.code, "output-too-large");
  assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result"));
  const escaped = "\u0001".repeat(16384);
  const combined = createHarness(async (_request, _signal, delta) => {
    await delta(escaped);
    return { text: escaped, finishReason: "tool-calls", proposal: { ...proposal, text: escaped } };
  });
  send(combined, request({ fileAssistance: fileContext }));
  assert.equal((await waitForPayload(combined, (value) => value.type === "failure")).code, "output-too-large");
  assert(!decodedResponses(combined).some(({ payload }) => payload.type === "result"));
});

test("v3 file context is strict, UTF8 bounded and preserves explicit text scalars", () => {
  assert.equal(NATIVE_RUNTIME_VERSION, 3);
  for (const text of ["", "\uFEFFa\r\nb\nc\r", "é".repeat(8192)]) {
    const parsed = nativeFileAssistanceSchema.parse({ ...fileContext, text });
    assert.equal(parsed.mode === "replace" ? parsed.text : undefined, text);
  }
  for (const change of [
    { text: "é".repeat(8193) }, { text: "\uD800" }, { text: "\0" },
    { contextId: fileContext.contextId.toUpperCase() }, { path: "/tmp/source" }, { text: null },
  ]) assert.equal(nativeFileAssistanceSchema.safeParse({ ...fileContext, ...change }).success, false);
  assert(nativeFileAssistanceSchema.safeParse({ version: 1, mode: "create", contextId: fileContext.contextId }).success);
  assert(!nativeFileAssistanceSchema.safeParse({ ...fileContext, mode: "create" }).success);
});

test("v3 advertises host workspace tools and accepts proposal-only terminal results", async () => {
  const proposal = { version: 1, mode: "replace", contextId: fileContext.contextId, text: "" } as const;
  const harness = createHarness(async () => ({ text: "", finishReason: "tool-calls", proposal }));
  const ready = decodedResponses(harness)[0].payload;
  assert.deepEqual(ready.capabilities, { generate: true, cancel: true, tools: true, filesystem: false,
    workspaceTools: workspaceCapabilities,
    browserTools: browserCapabilities,
    memoryTools: memoryCapabilities,
    extensionTools: { version: 1, maximumCallsPerTurn: 8, maximumResultUTF8Bytes: 16384 },
    toolNames: ["proposeNativeFile"], fileProposals: { version: 1, modes: ["create", "replace"], maximumTextUTF8Bytes: 16384, maximumProposalsPerTurn: 1 } });
  send(harness, request({ fileAssistance: fileContext }));
  const result = await waitForPayload(harness, (value) => value.type === "result");
  assert.deepEqual(result.proposal, proposal);
  assert.equal(result.text, "");
});

test("proposal output rejects no-context, foreign stamps, wrong modes, extra keys and truncated completion", async () => {
  const valid = { version: 1, mode: "replace", contextId: fileContext.contextId, text: "after" };
  for (const [context, proposal, finishReason] of [
    [undefined, valid, "tool-calls"],
    [fileContext, { ...valid, contextId: "aaaaaaaa-1234-1234-1234-123456789abc" }, "tool-calls"],
    [fileContext, { ...valid, mode: "create", suggestedName: "new.swift" }, "tool-calls"],
    [fileContext, { ...valid, saved: true }, "tool-calls"],
    [fileContext, valid, "length"],
    [fileContext, undefined, "stop"],
  ] as const) {
    const harness = createHarness(async () => ({ text: "", finishReason, ...(proposal ? { proposal } : {}) }) as never);
    send(harness, request({ ...(context ? { fileAssistance: context } : {}) }));
    const failure = await waitForPayload(harness, (value) => value.type === "failure");
    assert.equal(failure.code, "provider-failure");
    assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result"));
  }
});

test("statusless streamed provider errors become fixed authenticated diagnostics", async () => {
  const providerDetail = "untrusted provider detail";
  const harness = createHarness(async () => {
    throw { type: "server_error", code: "server_error", message: providerDetail };
  });
  send(harness, request());
  const failure = await waitForPayload(harness, (value) => value.type === "failure");
  assert.equal(failure.code, "provider-unavailable");
  assert.equal(failure.message, NATIVE_FAILURE_MESSAGES["provider-unavailable"]);
  assert.equal(JSON.stringify(harness.outputs).includes(providerDetail), false);
  assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
});

test("cancellation after provider staged a proposal emits no terminal proposal", async () => {
  let release!: () => void;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const harness = createHarness(async () => {
    await gate;
    return { text: "", finishReason: "tool-calls", proposal: { version: 1, mode: "replace", contextId: fileContext.contextId, text: "after" } };
  });
  send(harness, request({ fileAssistance: fileContext }));
  await waitForPayload(harness, (value) => value.type === "accepted");
  send(harness, { type: "cancel", requestId: "cancel_file", targetRequestId: "request_1" });
  release();
  await waitForPayload(harness, (value) => value.type === "failure" && value.code === "cancelled");
  assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result"));
});

test("a fresh sequence cannot replay a completed request or a one-turn file context", async () => {
  let calls = 0;
  const harness = createHarness(async () => {
    calls += 1;
    return { text: "", finishReason: "tool-calls", proposal: { version: 1, contextId: fileContext.contextId, mode: "replace", text: "after" } };
  });
  send(harness, request({ fileAssistance: fileContext }));
  await waitForPayload(harness, (value) => value.type === "result");
  send(harness, request({ fileAssistance: fileContext }));
  await waitForPayload(harness, (value) => value.type === "failure" && value.code === "replayed-request");
  send(harness, request({ requestId: "new_request", fileAssistance: fileContext }));
  await waitForPayload(harness, (value) => value.type === "failure" && value.requestId === "new_request");
  assert.equal(calls, 1);
});

test("authenticated invalid UTF8 is rejected without replacement decoding", async () => {
  let calls = 0;
  const harness = createHarness(async () => { calls += 1; return { text: "" }; });
  const valid = JSON.stringify(request({ fileAssistance: { ...fileContext, text: "PLACEHOLDER" } }));
  const [before, after] = valid.split("PLACEHOLDER");
  const payload = Buffer.concat([Buffer.from(before), Buffer.from([0x80]), Buffer.from(after)]).toString("base64url");
  const sequence = harness.nextSequence++;
  const mac = createHmac("sha256", harness.sessionKey)
    .update(`${NATIVE_RUNTIME_PROTOCOL}|${NATIVE_RUNTIME_VERSION}|request|${harness.sessionId}|${sequence}|${payload}`).digest("base64url");
  harness.runtime.receive(JSON.stringify({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION,
    type: "request", sessionId: harness.sessionId, sequence, payload, mac }));
  assert.equal((await waitForPayload(harness, (value) => value.type === "failure")).code, "invalid-request");
  assert.equal(calls, 0);
});


const browser: NativeBrowser = { version: 1, grantId: "87654321-4321-4321-4321-cba987654321", origin: "https://example.com", tools: ["browser_snapshot", "browser_click"] };
const browserForms: NativeBrowser = { ...browser, tools: ["browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate", "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait"] };
const documentId = "11111111-2222-3333-4444-555555555555";
const browserRef = `br_${documentId}`;
const browserOptionRef = `bo_${documentId}`;
const browserCall: NativeBrowserCall = { callId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", grantId: browser.grantId, toolName: "browser_snapshot", arguments: {} };
const snapshotOutput = (changes = {}) => JSON.stringify({ documentId, origin: browser.origin, url: `${browser.origin}/`, title: "Example", text: "Page data", controls: [{ ref: browserRef, role: "button", name: "Go", disabled: false, actions: ["click"] }], ...changes });
const browserReply = (call: Record<string, unknown>, changes = {}) => ({ type: "browser-tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: snapshotOutput(), ...changes });

test("browser capability is additive and grants support browser-only and independent workspace access", async () => {
  for (const withWorkspace of [false, true]) {
    const harness = createHarness(async (input, _signal, delta, execute, executeBrowser) => {
      assert.deepEqual(input.browser, browser);
      const snapshot = await executeBrowser(browserCall);
      assert.equal(JSON.parse(snapshot.output).documentId, documentId);
      await executeBrowser({ ...browserCall, toolName: "browser_click", arguments: { documentId, ref: browserRef } });
      if (withWorkspace) await execute(workspaceCall);
      await delta("Done"); return { text: "Done" };
    });
    const capabilities = decodedResponses(harness)[0].payload.capabilities as Record<string, unknown>;
    assert.deepEqual(capabilities.browserTools, browserCapabilities);
    send(harness, request({ browser, ...(withWorkspace ? { workspace } : {}), timeoutMs: 600000 }));
    const snapshot = await waitForPayload(harness, value => value.type === "browser-tool-call");
    assert.notEqual(snapshot.callId, browserCall.callId);
    assert.match(String(snapshot.callId), /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    send(harness, browserReply(snapshot));
    const click = await waitForPayload(harness, value => value.type === "browser-tool-call" && value.callId !== snapshot.callId);
    assert.deepEqual(click.arguments, { documentId, ref: browserRef });
    send(harness, browserReply(click, { output: JSON.stringify({ status: "submitted", documentId, ref: browserRef, navigationMayFollow: true }) }));
    if (withWorkspace) {
      const call = await waitForPayload(harness, value => value.type === "tool-call");
      send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: readOutput("ok") });
    }
    await waitForPayload(harness, value => value.type === "result"); harness.runtime.close();
  }
});

test("browser grants reject file assistance, malformed origins, duplicate tools and unknown fields", async () => {
  for (const override of [
    { browser, fileAssistance: fileContext },
    { browser: { ...browser, origin: `${browser.origin}/` } },
    { browser: { ...browser, tools: ["browser_snapshot", "browser_snapshot"] } },
    { browser: { ...browser, grantId: browser.grantId.toUpperCase() } },
    { browser: { ...browser, workspace: true } },
  ]) {
    let invoked = false;
    const harness = createHarness(async () => { invoked = true; return { text: "" }; });
    send(harness, { ...request(), ...override });
    assert.equal((await waitForPayload(harness, value => value.type === "failure")).code, "invalid-request");
    assert.equal(invoked, false); harness.runtime.close();
  }
});

test("browser calls cannot infer grants or overlap either workspace or browser calls", async () => {
  for (const firstDomain of ["browser", "workspace"] as const) {
    const harness = createHarness(async (_request, _signal, _delta, execute, executeBrowser) => {
      const first = firstDomain === "browser" ? executeBrowser(browserCall) : execute(workspaceCall);
      await assert.rejects(executeBrowser(browserCall), /not authorized/);
      await assert.rejects(execute(workspaceCall), /not authorized/);
      await first; return { text: "" };
    });
    send(harness, request({ browser, workspace }));
    const call = await waitForPayload(harness, value => value.type === (firstDomain === "browser" ? "browser-tool-call" : "tool-call"));
    send(harness, firstDomain === "browser" ? browserReply(call) : { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: readOutput("ok") });
    await waitForPayload(harness, value => value.type === "result"); harness.runtime.close();
  }
  for (const grant of [undefined, { ...browser, tools: ["browser_click"] }]) {
    const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
      await assert.rejects(executeBrowser(browserCall), /not authorized/); return { text: "" };
    });
    send(harness, request({ browser: grant as NativeBrowser | undefined, workspace }));
    await waitForPayload(harness, value => value.type === "result");
    assert(!decodedResponses(harness).some(({ payload }) => payload.type === "browser-tool-call")); harness.runtime.close();
  }
});

test("browser results reject foreign identities, workspace phases, malformed data and origin escapes", async () => {
  for (const change of [
    { requestId: "foreign" }, { callId: browserCall.callId }, { grantId: workspace.grantId },
    { callId: browserCall.callId.toUpperCase() }, { toolName: "browser_snapshot" },
    { success: false, output: "é".repeat(2049) }, { output: "\uD800" },
    { output: snapshotOutput({ origin: "https://other.example" }) },
    { output: snapshotOutput({ url: "https://other.example/" }) },
    { output: snapshotOutput({ injected: true }) },
    { output: "x".repeat(65537) }, { output: "x".repeat(262144) },
    { type: "tool-result" }, { type: "tool-approval", state: "waiting" }, { type: "tool-execution", state: "started" },
  ]) {
    let continued = false;
    const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
      await executeBrowser(browserCall); continued = true; return { text: "" };
    });
    send(harness, request({ browser }));
    const call = await waitForPayload(harness, value => value.type === "browser-tool-call");
    send(harness, browserReply(call, change));
    await waitForPayload(harness, value => value.type === "failure");
    assert(harness.runtime.isRejected); assert.equal(continued, false); harness.runtime.close();
  }
});

test("browser replay cannot settle a later call or a terminal generation", async () => {
  for (const laterCall of [false, true]) {
    const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
      await executeBrowser(browserCall);
      if (laterCall) await executeBrowser(browserCall);
      return { text: "" };
    });
    send(harness, request({ browser }));
    const call = await waitForPayload(harness, value => value.type === "browser-tool-call");
    send(harness, browserReply(call));
    await waitForPayload(harness, value => laterCall ? value.type === "browser-tool-call" && value.callId !== call.callId : value.type === "result");
    send(harness, browserReply(call)); assert(harness.runtime.isRejected); harness.runtime.close();
  }
});

test("browser calls reserve their budget before dispatch including failures and invalid arguments", async () => {
  for (const malformed of [false, true]) {
    const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
      for (let index = 0; index < NATIVE_BROWSER_MAX_CALLS; index++) {
        if (malformed) await assert.rejects(executeBrowser({ ...browserCall, arguments: { injected: true } } as unknown as NativeBrowserCall));
        else assert.equal((await executeBrowser(browserCall)).success, false);
      }
      await assert.rejects(executeBrowser(browserCall), /budget exceeded/);
      return { text: "" };
    });
    send(harness, request({ browser }));
    const seen = new Set();
    if (!malformed) for (let index = 0; index < NATIVE_BROWSER_MAX_CALLS; index++) {
      const call = await waitForPayload(harness, value => value.type === "browser-tool-call" && !seen.has(value.callId));
      seen.add(call.callId); send(harness, browserReply(call, { success: false, output: "Unavailable" }));
    }
    await waitForPayload(harness, value => value.type === "result");
    assert.equal(decodedResponses(harness).filter(({ payload }) => payload.type === "browser-tool-call").length, malformed ? 0 : NATIVE_BROWSER_MAX_CALLS);
    harness.runtime.close();
  }
});

function maximumBrowserSnapshot() {
  const controls = Array.from({ length: 96 }, (_, index) => ({ ref: `br_${index.toString(16).padStart(8, "0")}-2222-3333-4444-555555555555`, role: "a".repeat(64), name: "é".repeat(100), disabled: false, actions: [] }));
  const empty = snapshotOutput({ controls, text: "" });
  return snapshotOutput({ controls, text: "x".repeat(NATIVE_BROWSER_RESULT_BYTES - Buffer.byteLength(empty)) });
}

test("browser accepts full escaped result frames and rejects actual aggregate bytes beyond512KiB", async () => {
  const output = maximumBrowserSnapshot();
  assert.equal(Buffer.byteLength(output), NATIVE_BROWSER_RESULT_BYTES);
  let completed = 0;
  const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
    for (let index = 0; index < 9; index++) { await executeBrowser(browserCall); completed++; }
    return { text: "" };
  });
  send(harness, request({ browser }));
  const seen = new Set();
  for (let index = 0; index < 9; index++) {
    const call = await waitForPayload(harness, value => value.type === "browser-tool-call" && !seen.has(value.callId)); seen.add(call.callId);
    const frame = send(harness, browserReply(call, { output: index < 8 ? output : snapshotOutput() }));
    if (index < 8) assert(Buffer.byteLength(JSON.stringify(frame)) > RUNTIME_LIMITS.maxGeneralRequestFrameBytes);
  }
  await waitForPayload(harness, value => value.type === "failure");
  assert.equal(completed, 8); assert(harness.runtime.isRejected); harness.runtime.close();
});

test("browser cancellation, timeout, close and premature generation settlement reject pending waiters", async () => {
  for (const mode of ["cancel", "timeout", "close", "terminal"] as const) {
    let drained = false;
    let retained!: NativeBrowserExecute;
    const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
      retained = executeBrowser;
      const pending = executeBrowser(browserCall);
      if (mode === "terminal") { void pending.catch(() => { drained = true; }); return { text: "" }; }
      try { await pending; } finally { drained = true; }
      return { text: "" };
    });
    send(harness, request({ browser, timeoutMs: 1000 }));
    const call = await waitForPayload(harness, value => value.type === "browser-tool-call");
    if (mode === "cancel") send(harness, { type: "cancel", requestId: "cancel_browser", targetRequestId: "request_1" });
    if (mode === "close") harness.runtime.close();
    else await waitForPayload(harness, value => value.type === "failure");
    await new Promise(resolve => setTimeout(resolve, 0));
    assert(drained); await assert.rejects(retained(browserCall), /not authorized/);
    assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result"));
    if (mode !== "close") { send(harness, browserReply(call)); assert(harness.runtime.isRejected); }
    harness.runtime.close();
  }
});


test("browser click result must bind the submitted document and reference", async () => {
  for (const changes of [{ documentId: browser.grantId }, { ref: `br_${browser.grantId}` }, { navigationMayFollow: false }]) {
    const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
      await executeBrowser({ ...browserCall, toolName: "browser_click", arguments: { documentId, ref: browserRef } }); return { text: "" };
    });
    send(harness, request({ browser }));
    const call = await waitForPayload(harness, value => value.type === "browser-tool-call");
    send(harness, browserReply(call, { output: JSON.stringify({ status: "submitted", documentId, ref: browserRef, navigationMayFollow: true, ...changes }) }));
    assert(harness.runtime.isRejected); harness.runtime.close();
  }
});

test("browser fill, select, navigation, scroll, history and reload dispatch exact arguments and bind submitted receipts", async () => {
  const text = "café 🌵\nsecond line";
  const url = `${browser.origin}/results?q=cactus`;
  const harness = createHarness(async (_request, _signal, delta, _execute, executeBrowser) => {
    await executeBrowser({ ...browserCall, toolName: "browser_fill", arguments: { documentId, ref: browserRef, text } });
    await executeBrowser({ ...browserCall, toolName: "browser_select_option", arguments: { documentId, ref: browserRef, optionRef: browserOptionRef } });
    await executeBrowser({ ...browserCall, toolName: "browser_navigate", arguments: { documentId, url } });
    await executeBrowser({ ...browserCall, toolName: "browser_scroll", arguments: { documentId, deltaX: -40, deltaY: 720 } });
    await executeBrowser({ ...browserCall, toolName: "browser_navigate_back", arguments: { documentId } });
    await executeBrowser({ ...browserCall, toolName: "browser_navigate_forward", arguments: { documentId } });
    await executeBrowser({ ...browserCall, toolName: "browser_reload", arguments: { documentId } });
    await executeBrowser({ ...browserCall, toolName: "browser_wait", arguments: { documentId, text: "Build complete", timeoutMs: 1000 } });
    await delta("Done");
    return { text: "Done", finishReason: "stop" };
  });
  send(harness, request({ browser: browserForms }));
  const fill = await waitForPayload(harness, value => value.type === "browser-tool-call" || value.type === "failure");
  assert.equal(fill.type, "browser-tool-call", JSON.stringify(fill));
  assert.equal(fill.toolName, "browser_fill");
  assert.deepEqual(fill.arguments, { documentId, ref: browserRef, text });
  send(harness, browserReply(fill, { output: JSON.stringify({ status: "submitted", documentId, ref: browserRef, navigationMayFollow: true }) }));
  const select = await waitForPayload(harness, candidate => (candidate.type === "browser-tool-call" && candidate.callId !== fill.callId) || candidate.type === "failure");
  assert.equal(select.type, "browser-tool-call", JSON.stringify(select));
  assert.equal(select.toolName, "browser_select_option");
  assert.deepEqual(select.arguments, { documentId, ref: browserRef, optionRef: browserOptionRef });
  send(harness, browserReply(select, { output: JSON.stringify({ status: "submitted", documentId, ref: browserRef, navigationMayFollow: true }) }));
  const navigate = await waitForPayload(harness, candidate => (candidate.type === "browser-tool-call" && ![fill.callId, select.callId].includes(String(candidate.callId))) || candidate.type === "failure");
  assert.equal(navigate.type, "browser-tool-call", JSON.stringify(navigate));
  assert.equal(navigate.toolName, "browser_navigate");
  assert.deepEqual(navigate.arguments, { documentId, url });
  send(harness, browserReply(navigate, { output: JSON.stringify({ status: "submitted", documentId, url, navigationMayFollow: true }) }));
  const scroll = await waitForPayload(harness, value => (value.type === "browser-tool-call" && ![fill.callId, select.callId, navigate.callId].includes(String(value.callId))) || value.type === "failure");
  assert.equal(scroll.type, "browser-tool-call", JSON.stringify(scroll));
  assert.equal(scroll.toolName, "browser_scroll");
  assert.deepEqual(scroll.arguments, { documentId, deltaX: -40, deltaY: 720 });
  send(harness, browserReply(scroll, { output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }) }));
  const back = await waitForPayload(harness, value => (value.type === "browser-tool-call" && ![fill.callId, select.callId, navigate.callId, scroll.callId].includes(String(value.callId))) || value.type === "failure");
  assert.equal(back.type, "browser-tool-call", JSON.stringify(back));
  assert.equal(back.toolName, "browser_navigate_back");
  assert.deepEqual(back.arguments, { documentId });
  send(harness, browserReply(back, { output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }) }));
  const forward = await waitForPayload(harness, value => (value.type === "browser-tool-call" && ![fill.callId, select.callId, navigate.callId, scroll.callId, back.callId].includes(String(value.callId))) || value.type === "failure");
  assert.equal(forward.type, "browser-tool-call", JSON.stringify(forward));
  assert.equal(forward.toolName, "browser_navigate_forward");
  assert.deepEqual(forward.arguments, { documentId });
  send(harness, browserReply(forward, { output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }) }));
  const reload = await waitForPayload(harness, value => (value.type === "browser-tool-call" && ![fill.callId, select.callId, navigate.callId, scroll.callId, back.callId, forward.callId].includes(String(value.callId))) || value.type === "failure");
  assert.equal(reload.type, "browser-tool-call", JSON.stringify(reload));
  assert.equal(reload.toolName, "browser_reload");
  assert.deepEqual(reload.arguments, { documentId });
  send(harness, browserReply(reload, { output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }) }));
  const wait = await waitForPayload(harness, value => (value.type === "browser-tool-call" && ![fill.callId, select.callId, navigate.callId, scroll.callId, back.callId, forward.callId, reload.callId].includes(String(value.callId))) || value.type === "failure");
  assert.equal(wait.type, "browser-tool-call", JSON.stringify(wait));
  assert.equal(wait.toolName, "browser_wait");
  assert.deepEqual(wait.arguments, { documentId, text: "Build complete", timeoutMs: 1000 });
  send(harness, browserReply(wait, { output: JSON.stringify({ status: "matched", documentId, inspectAgain: true }) }));
  const terminal = await waitForPayload(harness, value => value.type === "result" || value.type === "failure");
  assert.equal(terminal.type, "result", JSON.stringify(terminal));
  harness.runtime.close();
});

test("browser scroll and history navigation reject malformed arguments before authenticated native dispatch", async () => {
  const invalidCalls = [
    { ...browserCall, toolName: "browser_scroll", arguments: { documentId, deltaX: 0, deltaY: 0 } },
    { ...browserCall, toolName: "browser_scroll", arguments: { documentId, deltaX: 4001, deltaY: 0 } },
    { ...browserCall, toolName: "browser_scroll", arguments: { documentId, deltaX: 1.5, deltaY: 1 } },
    { ...browserCall, toolName: "browser_scroll", arguments: { documentId, deltaX: 0, deltaY: 1, ref: browserRef } },
    { ...browserCall, toolName: "browser_select_option", arguments: { documentId, ref: browserRef, optionRef: browserRef } },
    { ...browserCall, toolName: "browser_select_option", arguments: { documentId, ref: browserRef, optionRef: browserOptionRef, text: "confused" } },
    { ...browserCall, toolName: "browser_navigate_back", arguments: { documentId, url: `${browser.origin}/` } },
    { ...browserCall, toolName: "browser_navigate_forward", arguments: { documentId, ref: browserRef } },
    { ...browserCall, toolName: "browser_reload", arguments: { documentId, url: `${browser.origin}/` } },
    { ...browserCall, toolName: "browser_wait", arguments: { documentId, text: "ready", timeoutMs: 249 } },
    { ...browserCall, toolName: "browser_wait", arguments: { documentId, text: "ready", timeoutMs: 1000, selector: "#status" } },
  ];
  for (const invalidCall of invalidCalls) {
    const harness = createHarness(async (_request, _signal, delta, _execute, executeBrowser) => {
      await assert.rejects(executeBrowser(invalidCall as unknown as NativeBrowserCall));
      await delta("Refused");
      return { text: "Refused", finishReason: "stop" };
    });
    send(harness, request({ browser: browserForms }));
    const terminal = await waitForPayload(harness, value => value.type === "result" || value.type === "failure");
    assert.equal(terminal.type, "result", JSON.stringify(terminal));
    assert(!decodedResponses(harness).some(({ payload }) => payload.type === "browser-tool-call"));
    harness.runtime.close();
  }
});

test("cross-origin browser navigation is refused before native dispatch", async () => {
  const harness = createHarness(async (_request, _signal, delta, _execute, executeBrowser) => {
    await assert.rejects(executeBrowser({ ...browserCall, toolName: "browser_navigate",
      arguments: { documentId, url: "https://other.example/path" } }), /outside the granted origin/);
    await delta("Refused");
    return { text: "Refused", finishReason: "stop" };
  });
  send(harness, request({ browser: browserForms }));
  const terminal = await waitForPayload(harness, value => value.type === "result" || value.type === "failure");
  assert.equal(terminal.type, "result", JSON.stringify(terminal));
  assert(!decodedResponses(harness).some(({ payload }) => payload.type === "browser-tool-call"));
  harness.runtime.close();
});

test("browser fill and navigation receipts cannot change bound fields or expose values", async () => {
  const url = `${browser.origin}/next`;
  const cases = [
    { call: { ...browserCall, toolName: "browser_fill" as const, arguments: { documentId, ref: browserRef, text: "secret" } },
      output: { status: "submitted", documentId, ref: browserRef, navigationMayFollow: true, value: "secret" } },
    { call: { ...browserCall, toolName: "browser_navigate" as const, arguments: { documentId, url } },
      output: { status: "submitted", documentId, url: `${browser.origin}/different`, navigationMayFollow: true } },
  ];
  for (const item of cases) {
    const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
      await executeBrowser(item.call); return { text: "" };
    });
    send(harness, request({ browser: browserForms }));
    const call = await waitForPayload(harness, value => value.type === "browser-tool-call");
    send(harness, browserReply(call, { output: JSON.stringify(item.output) }));
    await waitForPayload(harness, value => value.type === "failure");
    assert(harness.runtime.isRejected);
    harness.runtime.close();
  }
});

test("browser emission failure rejects the waiter and never retries an uncertain click", async () => {
  let drained = false;
  const harness = createHarness(async (_request, _signal, _delta, _execute, executeBrowser) => {
    try { await executeBrowser({ ...browserCall, toolName: "browser_click", arguments: { documentId, ref: browserRef } }); }
    finally { drained = true; }
    return { text: "" };
  }, output => {
    if (output.type === "response" && JSON.parse(Buffer.from(String(output.payload), "base64url").toString()).type === "browser-tool-call") {
      return Promise.reject(new Error("pipe closed"));
    }
  });
  send(harness, request({ browser }));
  await waitForPayload(harness, value => value.type === "browser-tool-call");
  await new Promise(resolve => setTimeout(resolve, 0));
  assert(drained); assert(harness.runtime.isRejected);
  assert.equal(decodedResponses(harness).filter(({ payload }) => payload.type === "browser-tool-call").length, 1);
});

test("retained callbacks cannot dispatch browser or workspace calls while terminal output is blocked", async () => {
  let retainedBrowser!: NativeBrowserExecute;
  let retainedWorkspace!: Parameters<NativeGenerate>[3];
  let release!: () => void;
  const blocked = new Promise<void>(resolve => { release = resolve; });
  const harness = createHarness(async (_request, _signal, _delta, execute, executeBrowser) => {
    retainedBrowser = executeBrowser; retainedWorkspace = execute; return { text: "" };
  }, output => {
    if (output.type === "response" && JSON.parse(Buffer.from(String(output.payload), "base64url").toString()).type === "result") return blocked;
  });
  send(harness, request({ browser, workspace }));
  await waitForPayload(harness, value => value.type === "result");
  await assert.rejects(retainedBrowser(browserCall), /not authorized/);
  await assert.rejects(retainedWorkspace(workspaceCall), /not authorized/);
  assert(!decodedResponses(harness).some(({ payload }) => payload.type === "browser-tool-call" || payload.type === "tool-call"));
  release(); harness.runtime.close();
});

function request(overrides: Partial<GenerateRequest> = {}): GenerateRequest {
  return {
    type: "generate",
    requestId: "request_1",
    prompt: "Reply with a short greeting.",
    history: [],
    provider: {
      kind: "ollama",
      providerId: "ollama",
      modelId: "fixture-model",
      baseUrl: "http://127.0.0.1:11434/v1",
      apiKey: "fixture-secret",
    },
    timeoutMs: 60_000,
    maxOutputTokens: 256,
    ...overrides,
  };
}

type Harness = {
  runtime: NativeRuntimeProtocol;
  outputs: RuntimeOutput[];
  sessionKey: Buffer;
  sessionId: string;
  nextSequence: number;
};

function createHarness(generate: NativeGenerate = async () => ({ text: "unused" }), onEmit?: (output: RuntimeOutput) => void | Promise<void>): Harness {
  const bootstrapSecret = randomBytes(32);
  const outputs: RuntimeOutput[] = [];
  const runtime = new NativeRuntimeProtocol(bootstrapSecret, generate, (output) => { outputs.push(output); return onEmit?.(output); });
  runtime.start();
  const challenge = outputs[0];
  assert.equal(challenge?.type, "challenge");
  const childNonce = String(challenge?.childNonce);
  const clientNonce = randomBytes(32).toString("base64url");
  const authRequestId = "auth_1";
  runtime.receive(JSON.stringify({
    protocol: NATIVE_RUNTIME_PROTOCOL,
    version: NATIVE_RUNTIME_VERSION,
    type: "authenticate",
    requestId: authRequestId,
    clientNonce,
    proof: createAuthenticationProof(bootstrapSecret, authRequestId, childNonce, clientNonce),
  }));
  const sessionKey = deriveSessionKey(bootstrapSecret, childNonce, clientNonce);
  const readyFrame = outputs[1];
  assert.equal(readyFrame?.type, "response");
  const sessionId = String(readyFrame?.sessionId);
  const ready = decodeAuthenticatedResponseFrame(sessionKey, sessionId, readyFrame);
  assert.equal(ready.sequence, 1);
  assert.equal(ready.payload.type, "ready");
  return { runtime, outputs, sessionKey, sessionId, nextSequence: 1 };
}

function send(harness: Harness, payload: Record<string, unknown>) {
  const frame = createAuthenticatedRequestFrame(
    harness.sessionKey,
    harness.sessionId,
    harness.nextSequence,
    payload,
  );
  harness.nextSequence += 1;
  harness.runtime.receive(JSON.stringify(frame));
  return frame;
}

function decodedResponses(harness: Harness) {
  return harness.outputs
    .filter((output) => output.type === "response")
    .map((output) => decodeAuthenticatedResponseFrame(
      harness.sessionKey,
      harness.sessionId,
      output,
    ));
}

function waitForPayload(
  harness: Harness,
  predicate: (payload: Record<string, unknown>) => boolean,
  timeoutMs = 2_000,
) {
  return new Promise<Record<string, unknown>>((resolve, reject) => {
    const deadline = Date.now() + timeoutMs;
    const poll = () => {
      const match = decodedResponses(harness).find(({ payload }) => predicate(payload));
      if (match) return resolve(match.payload);
      if (Date.now() >= deadline) return reject(new Error("Timed out waiting for protocol output"));
      setTimeout(poll, 5);
    };
    poll();
  });
}

test("74D llama.cpp keeps a long active reasoning stream admitted under the real context reserve", { timeout: 12_000 }, async context => {
  const thought = "Synthetic reasoning. ".repeat(4_000);
  const chunks = Array.from({ length: 6 }, (_, index) => thought.slice(index * 14_000, (index + 1) * 14_000));
  let requestBudget: number | undefined;
  const server = createServer(async (incoming, response) => {
    const body: Buffer[] = [];
    for await (const piece of incoming) body.push(piece);
    requestBudget = JSON.parse(Buffer.concat(body).toString()).max_tokens;
    response.writeHead(200, { "content-type": "text/event-stream" });
    const write = (choices: unknown[]) => response.write(`data: ${JSON.stringify({
      id: "llamacpp-74d", object: "chat.completion.chunk", created: 1, model: "qwen-74d-fixture", choices,
    })}\n\n`);
    for (const chunk of chunks) {
      if (response.destroyed) return;
      response.write(": keepalive\n\n");
      write([]);
      write([{ index: 0, delta: { reasoning_content: chunk }, finish_reason: null }]);
      await delay(270);
    }
    if (response.destroyed) return;
    write([{ index: 0, delta: { content: "Answer." }, finish_reason: "stop" }]);
    response.end("data: [DONE]\n\n");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  const harness = createHarness(generateNativeLocalResponse);
  context.after(() => harness.runtime.close());
  send(harness, request({ provider: { kind: "llamacpp", providerId: "llamacpp", modelId: "qwen-74d-fixture",
    baseUrl: `http://127.0.0.1:${address.port}/v1` }, timeoutMs: 1_000, maxOutputTokens: 32_768,
    maxTurnOutputTokens: 65_536, contextPolicy: { ...localWorkerPolicy, capacityTokens: 131_072, outputReserveTokens: 32_768 } }));
  const result = await waitForPayload(harness, payload => payload.type === "result" || payload.type === "failure", 8_000);
  assert.equal(result.type, "result", JSON.stringify(result));
  assert.equal(requestBudget, undefined);
  assert.equal(result.text, "Answer.");
  assert.equal(decodedResponses(harness).filter(x => x.payload.type === "reasoning-delta").map(x => x.payload.text).join(""), thought);
});

test("74D ordinary context generation renews its idle window with real tokens", async context => {
  const harness = createHarness(async (_request, signal, delta, _workspace, _browser, _progress, settle) => {
    for (const text of ["one ", "two ", "three ", "four"]) {
      await delay(350, undefined, { signal });
      await delta(text);
    }
    await settle?.([]);
    return { text: "one two three four", finishReason: "stop" };
  });
  context.after(() => harness.runtime.close());
  send(harness, request({ contextPolicy: localWorkerPolicy, timeoutMs: 1_000 }));
  const result = await waitForPayload(harness, payload => payload.type === "result" || payload.type === "failure", 4_000);
  assert.equal(result.type, "result", JSON.stringify(result));
});

test("74D llama.cpp SSE keep-alives and empty choices never renew the idle window", { timeout: 8_000 }, async context => {
  let connected = false;
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.on("end", () => {
      connected = true;
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.flushHeaders();
      const ticker = setInterval(() => response.write(": keepalive\n\ndata: {\"choices\":[]}\n\n"), 60);
      response.on("close", () => clearInterval(ticker));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  const harness = createHarness(generateNativeLocalResponse);
  context.after(() => harness.runtime.close());
  send(harness, request({ provider: { kind: "llamacpp", providerId: "llamacpp", modelId: "qwen-74d-fixture",
    baseUrl: `http://127.0.0.1:${address.port}/v1` }, contextPolicy: localWorkerPolicy, timeoutMs: 1_000 }));
  const result = await waitForPayload(harness, payload => payload.type === "result" || payload.type === "failure", 5_000);
  assert(connected);
  assert.equal(result.code, "timeout", JSON.stringify(result));
  assert(!decodedResponses(harness).some(x => ["delta", "reasoning-delta", "model-progress"].includes(String(x.payload.type))));
});

test("74D llama.cpp gets createFile only with the write grant and can continue after its receipt", async context => {
  const budgets: number[] = [];
  const offeredWrite: boolean[] = [];
  const server = createServer(async (incoming, response) => {
    const raw: Buffer[] = [];
    for await (const part of incoming) raw.push(part);
    const body = JSON.parse(Buffer.concat(raw).toString());
    const tool = body.tools?.some((value: { function?: { name?: string } }) => value.function?.name === "createFile") === true;
    const receipt = body.messages.some((value: { role: string }) => value.role === "tool");
    offeredWrite.push(tool);
    budgets.push(body.max_tokens);
    assert.equal(body.stream_options?.include_usage, true);
    const chunk = (delta: unknown, reason: string | null, usage = undefined as unknown) => `data: ${JSON.stringify({
      id: "write-fixture", object: "chat.completion.chunk", created: 1, model: "qwen-74d-fixture",
      choices: [{ index: 0, delta, finish_reason: reason }], usage,
    })}\n\n`;
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (tool && !receipt) {
      const fragments = ['{"path"', ':"hello.txt"', ',"text"', ':"hello"}'];
      for (const [index, fragment] of fragments.entries()) {
        if (response.destroyed) return;
        const tool = index === 0 ? { index, id: "qa-create-file", type: "function",
          function: { name: "createFile", arguments: fragment } } : { index: 0, function: { arguments: fragment } };
        response.write(chunk({ tool_calls: [tool] }, null));
        await delay(275);
      }
      response.write(chunk({}, "tool_calls", { prompt_tokens: 50, completion_tokens: 20, total_tokens: 70 }));
    } else {
      response.write(chunk({ content: receipt ? "Created hello.txt." : "The current grant allows reading." }, "stop",
        { prompt_tokens: 50, completion_tokens: 20, total_tokens: 70 }));
    }
    response.end("data: [DONE]\n\n");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  const harness = createHarness(generateNativeLocalResponse);
  context.after(() => harness.runtime.close());
  const config = { provider: { kind: "llamacpp" as const, providerId: "llamacpp", modelId: "qwen-74d-fixture",
    baseUrl: `http://127.0.0.1:${address.port}/v1` }, timeoutMs: 1_000, maxOutputTokens: 32_768,
    maxTurnOutputTokens: 32_768, contextPolicy: { ...localWorkerPolicy, capacityTokens: 131_072, outputReserveTokens: 32_768 } };
  send(harness, request({ ...config, requestId: "qa_read", workspace }));
  const read = await waitForPayload(harness, p => p.requestId === "qa_read" && (p.type === "result" || p.type === "failure"));
  assert.equal(read.type, "result", JSON.stringify(read));
  // The result emission can settle its frame asynchronously after it is visible to the test host.
  await flushMicrotasks();
  send(harness, request({ ...config, requestId: "qa_write", workspace: mutationWorkspace }));
  const write = await waitForPayload(harness, p => p.requestId === "qa_write" && p.type === "tool-call");
  assert.equal(write.toolName, "createFile");
  assert.deepEqual(write.arguments, { path: "hello.txt", text: "hello" });
  send(harness, { type: "tool-result", requestId: write.requestId, callId: write.callId,
    grantId: write.grantId, success: true, output: "Created hello.txt." });
  const written = await waitForPayload(harness, p => p.requestId === "qa_write" && (p.type === "result" || p.type === "failure"));
  assert.equal(written.type, "result", JSON.stringify(written));
  assert.equal(written.text, "Created hello.txt.");
  assert(decodedResponses(harness).filter(x => x.payload.requestId === "qa_write" && x.payload.type === "model-progress").length >= 3);
  assert.deepEqual(offeredWrite, [false, true, true]);
  assert.deepEqual(budgets, [undefined, undefined, undefined]);
});

test("bootstrap secret requires one canonical 32-byte base64url value", () => {
  const value = randomBytes(32).toString("base64url");
  assert.deepEqual(parseBootstrapSecret(value), Buffer.from(value, "base64url"));
  assert.throws(() => parseBootstrapSecret(undefined));
  assert.throws(() => parseBootstrapSecret("short"));
  assert.throws(() => parseBootstrapSecret(`${value}=`));
});

test("runtime reveals only a random challenge before successful authentication", () => {
  let generated = false;
  const secret = randomBytes(32);
  const outputs: RuntimeOutput[] = [];
  const runtime = new NativeRuntimeProtocol(secret, async () => {
    generated = true;
    return { text: "should not run" };
  }, (output) => { outputs.push(output); });
  runtime.start();
  assert.equal(outputs.length, 1);
  assert.equal(outputs[0]?.type, "challenge");
  assert.equal(outputs[0]?.algorithm, "HMAC-SHA256");
  assert.equal("capabilities" in (outputs[0] ?? {}), false);
  assert.equal("limits" in (outputs[0] ?? {}), false);

  runtime.receive(JSON.stringify(request()));
  assert.equal(outputs[1]?.type, "handshake-failure");
  assert.equal(outputs[1]?.code, "authentication-required");
  assert.equal(JSON.stringify(outputs[1]).includes("fixture-secret"), false);
  assert.equal(generated, false);
  assert.equal(runtime.isRejected, true);
});

test("invalid HMAC authentication fails closed without ready or capabilities", () => {
  const outputs: RuntimeOutput[] = [];
  const runtime = new NativeRuntimeProtocol(randomBytes(32), async () => ({ text: "unused" }), (output) => { outputs.push(output); });
  runtime.start();
  runtime.receive(JSON.stringify({
    protocol: NATIVE_RUNTIME_PROTOCOL,
    version: NATIVE_RUNTIME_VERSION,
    type: "authenticate",
    requestId: "auth_bad",
    clientNonce: randomBytes(32).toString("base64url"),
    proof: randomBytes(32).toString("base64url"),
  }));
  assert.equal(outputs[1]?.type, "handshake-failure");
  assert.equal(outputs[1]?.code, "authentication-failed");
  assert.equal(outputs.some((output) => output.type === "response"), false);
  assert.equal(runtime.isRejected, true);
});

test("successful authentication emits a signed least-authority ready payload", () => {
  const harness = createHarness();
  const ready = decodedResponses(harness)[0];
  assert.deepEqual(ready?.payload.capabilities, {
    generate: true,
    cancel: true,
    tools: true,
    filesystem: false,
    workspaceTools: workspaceCapabilities,
    browserTools: browserCapabilities,
    memoryTools: memoryCapabilities,
    extensionTools: { version: 1, maximumCallsPerTurn: 8, maximumResultUTF8Bytes: 16384 },
    toolNames: ["proposeNativeFile"],
    fileProposals: { version: 1, modes: ["create", "replace"], maximumTextUTF8Bytes: 16384, maximumProposalsPerTurn: 1 },
  });
  assert.deepEqual(ready?.payload.limits, RUNTIME_LIMITS);
  assert.deepEqual((ready?.payload.limits as Record<string, unknown>).criticalStateWitness, { version: 1 });
  assert.equal((ready?.payload.limits as Record<string, unknown>).maxHistoryMessages, 60);
  assert.deepEqual((ready?.payload.limits as Record<string, unknown>).contextPolicy, {
    version: 1,
    accountingPolicy: "estimated-openai-compatible-body-v1",
  });
  assert.equal("contextPolicy" in (ready?.payload.capabilities as Record<string, unknown>), false);
});

test("critical state witness requires an owned assistant history row and emits only fixed signed fields", async () => {
  const expectation = { version: 1 as const, historyIndex: 0, receiptCount: 14 };
  const history = [{ role: "assistant" as const, content: "Synthetic critical tool states." }];
  const accepted = createHarness(async (_request, _signal, delta, _workspace, _browser, _progress, settle, witness) => {
    await witness?.(1, 14);
    await delta("Ready");
    await settle([], true);
    return { text: "Ready", finishReason: "stop" };
  });
  send(accepted, request({ history, contextPolicy: localWorkerPolicy, criticalStateExpectation: expectation }));
  const terminal = await waitForPayload(accepted, payload => payload.type === "result" || payload.type === "failure");
  assert.equal(terminal.type, "result", JSON.stringify(terminal));
  assert.deepEqual(decodedResponses(accepted).filter(({ payload }) => payload.type === "request-witness")
    .map(({ payload }) => payload), [{ type: "request-witness", requestId: "request_1", version: 1,
      stage: "transport-responded", invocation: 1, receiptCount: 14, copies: 1 }]);
  for (const invalid of [
    { ...expectation, receiptCount: 0 }, { ...expectation, receiptCount: 513 },
    { ...expectation, historyIndex: 1 }, { ...expectation, extra: "secret" },
  ]) {
    const harness = createHarness();
    send(harness, request({ history, contextPolicy: localWorkerPolicy,
      criticalStateExpectation: invalid as typeof expectation }));
    assert.equal((await waitForPayload(harness, payload => payload.type === "failure")).code, "invalid-request");
  }
  const wrongRole = createHarness();
  send(wrongRole, request({ history: [{ role: "user", content: history[0].content }],
    contextPolicy: localWorkerPolicy, criticalStateExpectation: expectation }));
  assert.equal((await waitForPayload(wrongRole, payload => payload.type === "failure")).code, "invalid-request");
  const noPolicy = createHarness();
  send(noPolicy, request({ history, criticalStateExpectation: expectation }));
  assert.equal((await waitForPayload(noPolicy, payload => payload.type === "failure")).code, "invalid-request");
  for (const inferenceProfile of ["context-summary", "local-worker"] as const) {
    const harness = createHarness();
    send(harness, request({ history, contextPolicy: localWorkerPolicy, criticalStateExpectation: expectation,
      inferenceProfile }));
    assert.equal((await waitForPayload(harness, payload => payload.type === "failure")).code, "invalid-request");
  }
  const unrequested = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, _settle, witness) => {
    await witness?.(1, 14);
    return { text: "" };
  });
  send(unrequested, request({ history }));
  assert.equal((await waitForPayload(unrequested, payload => payload.type === "failure")).code,
    "provider-critical-state-unverified");
  assert.equal(decodedResponses(unrequested).some(({ payload }) => payload.type === "request-witness"), false);
});

test("model route diagnostic crosses the authenticated channel without route identifiers", async () => {
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, _settle, _witness, route) => {
    await route?.({ path: "Home", trigger: "saved-home" });
    return { text: "", finishReason: "stop" };
  });
  send(harness, request({ provider: { kind: "litellm", providerId: "litellm", modelId: "example-legacy-qwen3.8:27b",
    baseUrl: "http://127.0.0.1:11434/v1", apiKey: "fixture-secret",
    networkRoute: { path: "home", gatewayMAC: "02:11:22:33:44:55" } } }));
  await waitForPayload(harness, payload => payload.type === "result");
  const routes = decodedResponses(harness).filter(({ payload }) => payload.type === "model-route").map(({ payload }) => payload);
  assert.deepEqual(routes, [{ type: "model-route", requestId: "request_1", path: "Home", trigger: "saved-home" }]);
  assert.ok(!JSON.stringify(routes).includes("fixture-secret"));
  assert.ok(!JSON.stringify(routes).includes("02:11:22:33:44:55"));
  harness.runtime.close();
});

test("inference profiles are authenticated and reject incompatible capabilities or unknown values", async () => {
  let received: GenerateRequest | undefined;
  const accepted = createHarness(async (candidate, _signal, onTextDelta) => {
    received = candidate;
    await onTextDelta("summary");
    return { text: "summary", finishReason: "stop" };
  });
  send(accepted, request({ inferenceProfile: "context-summary", maxOutputTokens: 768 }));
  await waitForPayload(accepted, payload => payload.type === "result");
  assert.equal(received?.inferenceProfile, "context-summary");
  assert.equal(received?.maxOutputTokens, 768);

  let workerReceived: GenerateRequest | undefined;
  const workerAccepted = createHarness(async (candidate, _signal, onTextDelta, _workspace, _browser, _progress, settle) => {
    workerReceived = candidate;
    await onTextDelta("worker");
    await settle([]);
    return { text: "worker", finishReason: "stop" };
  });
  send(workerAccepted, request({ inferenceProfile: "local-worker", contextPolicy: localWorkerPolicy, workspace }));
  await waitForPayload(workerAccepted, payload => payload.type === "result");
  assert.equal(workerReceived?.inferenceProfile, "local-worker");
  assert.equal(workerReceived?.workspace?.version, 1,
    "a commandless worker keeps a separate authenticated worker identity");

  for (const candidate of [
    { inferenceProfile: "unknown" },
    { inferenceProfile: "context-summary", workspace },
    { inferenceProfile: "context-summary", fileAssistance: fileContext },
    { inferenceProfile: "context-summary", browser: { version: 1, grantId: workspace.grantId,
      origin: "https://example.com", tools: ["browser_snapshot"] } },
    { inferenceProfile: "context-summary", maxOutputTokens: 2_049 },
    { inferenceProfile: "local-worker" },
    { inferenceProfile: "local-worker", workspace },
    { inferenceProfile: "local-worker", workspace, history: [{ role: "user", content: "old" }] },
    { inferenceProfile: "local-worker", workspace, fileAssistance: fileContext },
    { inferenceProfile: "local-worker", workspace, browser: { version: 1, grantId: workspace.grantId,
      origin: "https://example.com", tools: ["browser_snapshot"] } },
    { inferenceProfile: "local-worker", contextPolicy: localWorkerPolicy,
      workspace: { ...workspace, tools: ["readFile", "runCommand"] } },
    { workspace: localWorkerWorkspace },
  ]) {
    const rejected = createHarness();
    send(rejected, request(candidate as Partial<GenerateRequest>));
    assert.equal((await waitForPayload(rejected, payload => payload.type === "failure")).code, "invalid-request");
  }
});

test("authenticated request replay is rejected and closes the session", () => {
  const harness = createHarness();
  const frame = send(harness, { type: "ping", requestId: "ping_1" });
  harness.runtime.receive(JSON.stringify(frame));
  const responses = decodedResponses(harness);
  assert.equal(responses[1]?.payload.type, "pong");
  assert.equal(responses[2]?.payload.code, "replayed-request");
  assert.equal(harness.runtime.isRejected, true);
});

test("invalid request MAC and sequence gaps fail closed", () => {
  const invalidMac = createHarness();
  const badFrame = {
    ...createAuthenticatedRequestFrame(invalidMac.sessionKey, invalidMac.sessionId, 1, {
      type: "ping",
      requestId: "ping_bad",
    }),
    mac: randomBytes(32).toString("base64url"),
  };
  invalidMac.runtime.receive(JSON.stringify(badFrame));
  assert.equal(decodedResponses(invalidMac)[1]?.payload.code, "authentication-failed");
  assert.equal(invalidMac.runtime.isRejected, true);

  const sequenceGap = createHarness();
  sequenceGap.runtime.receive(JSON.stringify(createAuthenticatedRequestFrame(
    sequenceGap.sessionKey,
    sequenceGap.sessionId,
    2,
    { type: "ping", requestId: "ping_gap" },
  )));
  assert.equal(decodedResponses(sequenceGap)[1]?.payload.code, "invalid-sequence");
  assert.equal(sequenceGap.runtime.isRejected, true);
});

test("private model endpoints accept localhost and numeric private addresses only", () => {
  for (const [value, normalized = value] of [
    ["http://localhost:11434/v1"],
    ["http://model.localhost:11434/v1"],
    ["http://127.0.0.1:11434/v1"],
    ["http://10.168.1.146:31031/v1"],
    ["http://100.64.1.2:11434/v1"],
    ["http://[::1]:11434/v1"],
    ["https://[fd00::1]:443/v1", "https://[fd00::1]/v1"],
  ] as const) {
    assert.equal(validatePrivateModelBaseUrl(value), normalized);
  }
});

test("DNS names, public addresses, and credential-bearing endpoints are rejected", () => {
  for (const value of [
    "http://example-compute-5:8080/v1",
    "https://example-compute-5.local/v1",
    "https://example-compute-5.tailnet.ts.net/v1",
    "https://api.openai.com/v1",
    "http://8.8.8.8/v1",
    "file:///tmp/model",
    "http://user:secret@127.0.0.1/v1",
    "http://127.0.0.1/v1?token=secret",
    "http://127.0.0.1/v1#secret",
  ]) {
    assert.throws(() => validatePrivateModelBaseUrl(value));
  }
});

test("authenticated hosted generations accept only pinned endpoints without private network routes", async () => {
  for (const [kind, endpoint] of [["openai", "https://api.openai.com/v1"],
    ["openrouter", "https://openrouter.ai/api/v1"], ["anthropic", "https://api.anthropic.com/v1"]] as const) {
    const valid = createHarness(async (incoming, _signal, onText) => {
      assert.equal(incoming.provider.baseUrl, endpoint);
      assert.equal(incoming.provider.kind, kind);
      assert.equal(incoming.provider.apiKey, "fixture-secret");
      await onText("Ready");
      return { text: "Ready", finishReason: "stop" };
    });
    const provider = { ...request().provider, kind, providerId: kind, baseUrl: endpoint };
    send(valid, request({ provider }));
    assert.equal((await waitForPayload(valid, value => value.type === "result")).text, "Ready");
    valid.runtime.close();
    for (const rejected of [{ ...provider, networkRoute: { path: "tailscale" } },
      { ...provider, baseUrl: "http://127.0.0.1:1/v1" },
      { ...provider, baseUrl: `${endpoint}/` }]) {
      let generated = false;
      const harness = createHarness(async () => { generated = true; return { text: "unexpected" }; });
      send(harness, request({ provider: rejected as GenerateRequest["provider"] }));
      assert.equal((await waitForPayload(harness, value => value.type === "failure")).code, "invalid-endpoint");
      assert.equal(generated, false);
      harness.runtime.close();
    }
  }
});

test("authenticated Anthropic generation requires a nonempty key before dispatch", async () => {
  for (const apiKey of [undefined, "   "]) {
    let generated = false;
    const harness = createHarness(async () => { generated = true; return { text: "unexpected" }; });
    send(harness, request({ provider: { ...request().provider, kind: "anthropic", providerId: "anthropic",
      baseUrl: "https://api.anthropic.com/v1", apiKey } }));
    assert.equal((await waitForPayload(harness, value => value.type === "failure")).code, "invalid-request");
    assert.equal(generated, false);
    harness.runtime.close();
  }
});

test("authenticated named generation preserves the connection marker and refuses a foreign route", async () => {
  const provider = { kind: "anthropic", namedAdapter: "anthropic-compatible",
    providerId: "0cf53ecd-7002-4ef8-a37a-4a388d4c8b32", modelId: "fixture",
    baseUrl: "http://127.0.0.1:31442/v1" } as const;
  const valid = createHarness(async (incoming, _signal, onText) => {
    assert.deepEqual(incoming.provider, provider);
    await onText("Fixture ready.");
    return { text: "Fixture ready.", finishReason: "stop" };
  });
  send(valid, request({ provider }));
  assert.equal((await waitForPayload(valid, value => value.type === "result")).text, "Fixture ready.");
  valid.runtime.close();
  for (const [forged, code] of [
    [{ ...provider, providerId: "anthropic" }, "invalid-request"],
    [{ ...provider, namedAdapter: "openai-compatible" }, "invalid-request"],
    [{ ...provider, baseUrl: "http://outer.example.test/v1" }, "invalid-endpoint"],
    [{ ...provider, networkRoute: { path: "home", gatewayMAC: "00:11:22:33:44:55",
      fallbackBaseURL: "http://100.64.0.30/v1" } }, "invalid-request"],
  ] as const) {
    const rejected = createHarness(async () => {
      assert.fail("Invalid named route reached dispatch.");
    });
    send(rejected, { ...request(), provider: forged });
    assert.equal((await waitForPayload(rejected, value => value.type === "failure")).code, code);
    rejected.runtime.close();
  }
});

test("bounded decoder discards an oversized frame and recovers at the next newline", () => {
  const decoder = new BoundedJsonLineDecoder(8);
  assert.deepEqual(decoder.feed("12345"), []);
  assert.deepEqual(decoder.feed("67890"), [{ type: "frame-too-large" }]);
  assert.deepEqual(decoder.feed("discarded\nok\n"), [{ type: "line", value: "ok" }]);
});

test("runtime accepts one generation, returns bounded text, and rejects concurrent work", async () => {
  let resolveGeneration!: (value: {
    text: string;
    finishReason: string;
    usage: { inputTokens: number; outputTokens: number; totalTokens: number };
  }) => void;
  let resolveStarted!: () => void;
  let pushDelta!: (text: string) => Promise<void>;
  const generation = new Promise<{
    text: string;
    finishReason: string;
    usage: { inputTokens: number; outputTokens: number; totalTokens: number };
  }>((resolve) => {
    resolveGeneration = resolve;
  });
  const started = new Promise<void>((resolve) => { resolveStarted = resolve; });
  const harness = createHarness((_request, _signal, onTextDelta) => {
    pushDelta = onTextDelta;
    resolveStarted();
    return generation;
  });
  send(harness, request());
  send(harness, request({ requestId: "request_2" }));
  assert.equal(decodedResponses(harness)[1]?.payload.type, "accepted");
  assert.equal(decodedResponses(harness)[2]?.payload.code, "busy");

  await started;
  await pushDelta("");
  await pushDelta("Hello from ");
  const delta = decodedResponses(harness).find(({ payload }) => payload.type === "delta");
  assert.equal(delta?.payload.text, "Hello from ");
  assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
  await pushDelta("the fixture.");
  resolveGeneration({
    text: "Hello from the fixture.",
    finishReason: "stop",
    usage: { inputTokens: 12, outputTokens: 7, totalTokens: 19 },
  });
  const result = await waitForPayload(harness, (payload) => payload.type === "result");
  assert.equal(result.requestId, "request_1");
  assert.equal(result.text, "Hello from the fixture.");
  assert.equal(result.finishReason, "stop");
  assert.deepEqual(result.usage, { inputTokens: 12, outputTokens: 7, totalTokens: 19 });
});

test("usage preserves zero, omission, partial counts, and provider-reported total independently", async () => {
  for (const [requestId, generated, expected, hasUsage] of [
    [
      "usage_zero",
      { text: "zero", usage: { inputTokens: 0, outputTokens: 0, totalTokens: 0 } },
      { inputTokens: 0, outputTokens: 0, totalTokens: 0 },
      true,
    ],
    ["usage_absent", { text: "absent" }, undefined, false],
    [
      "usage_partial",
      { text: "partial", usage: { outputTokens: 7 } },
      { outputTokens: 7 },
      true,
    ],
    [
      "usage_independent_total",
      { text: "reported", usage: { inputTokens: 12, outputTokens: 7, totalTokens: 42 } },
      { inputTokens: 12, outputTokens: 7, totalTokens: 42 },
      true,
    ],
    [
      "usage_maximum",
      { text: "maximum", usage: { totalTokens: RUNTIME_LIMITS.maximumTokenCount } },
      { totalTokens: RUNTIME_LIMITS.maximumTokenCount },
      true,
    ],
  ] as const) {
    const harness = createHarness(async (_request, _signal, onTextDelta) => {
      await onTextDelta(generated.text);
      return generated;
    });
    send(harness, request({ requestId }));
    const result = await waitForPayload(harness, (payload) => payload.type === "result");
    assert.equal("usage" in result, hasUsage, requestId);
    assert.deepEqual(result.usage, expected, requestId);
  }
});

test("malformed usage fails closed before an authenticated result is emitted", async () => {
  const invalidUsages: Array<[string, unknown]> = [
    ["null", null],
    ["empty", {}],
    ["unknown-key", { inputTokens: 1, cachedTokens: 1 }],
    ["negative", { inputTokens: -1 }],
    ["fractional", { outputTokens: 1.5 }],
    ["nan", { totalTokens: Number.NaN }],
    ["infinite", { totalTokens: Number.POSITIVE_INFINITY }],
    ["overflow", { totalTokens: RUNTIME_LIMITS.maximumTokenCount + 1 }],
  ];
  for (const [name, usage] of invalidUsages) {
    const harness = createHarness(async () => ({ text: "invalid", usage } as never));
    send(harness, request({ requestId: `usage_${name}` }));
    const failure = await waitForPayload(harness, (payload) => payload.code === "provider-failure");
    assert.equal(failure.requestId, `usage_${name}`);
    assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
  }
});

test("finish reason is trimmed and bounded by safe UTF-8 bytes and Unicode scalars", async () => {
  for (const [requestId, finishReason, expected] of [
    ["finish_trim", "  stop  ", "stop"],
    ["finish_80_bytes", "x".repeat(80), "x".repeat(80)],
    ["finish_absent", undefined, undefined],
    ["finish_whitespace", "  \t  ", undefined],
  ] as const) {
    const harness = createHarness(async (_request, _signal, onTextDelta) => {
      await onTextDelta("done");
      return { text: "done", finishReason };
    });
    send(harness, request({ requestId }));
    const result = await waitForPayload(harness, (payload) => payload.type === "result");
    assert.equal(result.finishReason, expected);
    assert.equal("finishReason" in result, expected !== undefined);
  }

  for (const [requestId, finishReason] of [
    ["finish_ascii_overflow", "x".repeat(81)],
    ["finish_utf8_overflow", "🙂".repeat(21)],
    ["finish_control", "stop\nnow"],
    ["finish_format", "stop\u200Dnow"],
    ["finish_null", null],
  ] as const) {
    const harness = createHarness(async () => ({ text: "invalid", finishReason } as never));
    send(harness, request({ requestId }));
    await waitForPayload(harness, (payload) => payload.code === "provider-failure");
    assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
  }
});

test("cancel aborts only the matching active request", async () => {
  let observedAbort = false;
  const harness = createHarness((_request, signal, onTextDelta) => new Promise((_resolve, reject) => {
    signal.addEventListener("abort", () => {
      observedAbort = true;
      reject(signal.reason);
    }, { once: true });
    void onTextDelta("partial text").catch(reject);
  }));
  send(harness, request());
  await waitForPayload(harness, (payload) => payload.type === "delta");
  send(harness, { type: "cancel", requestId: "cancel_1", targetRequestId: "request_1" });

  const failure = await waitForPayload(harness, (payload) => payload.code === "cancelled");
  assert.equal(observedAbort, true);
  assert.equal(decodedResponses(harness).find(({ payload }) => payload.type === "cancel-acknowledged")?.payload.accepted, true);
  assert.equal(failure.requestId, "request_1");
  assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
});

test("request deadline aborts a stalled provider and returns a typed timeout", async () => {
  const harness = createHarness((_request, signal) => new Promise((_resolve, reject) => {
    signal.addEventListener("abort", () => reject(signal.reason), { once: true });
  }));
  send(harness, request({ timeoutMs: 1_000 }));
  const failure = await waitForPayload(harness, (payload) => payload.code === "timeout", 1_500);
  assert.equal(failure.requestId, "request_1");
  assert.equal(failure.message, "Generation timed out.");
  assert.equal(failure.providerOutputObserved, false, "Timeout before any provider output remains an explicit same-chat retry");
});

test("provider failures are typed and never echo provider secrets", async () => {
  const harness = createHarness(async (_request, _signal, onTextDelta) => {
    await onTextDelta("partial provider text");
    throw new Error("fixture-secret must never escape");
  });
  send(harness, request());
  const failure = await waitForPayload(harness, (payload) => payload.code === "provider-failure");
  assert.equal(JSON.stringify(failure).includes("fixture-secret"), false);
  assert.equal(failure.message, "The local model provider could not complete this request.");
  assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
});

test("74W failure proof distinguishes no output, reasoning and incomplete tool activity", async () => {
  for (const activity of ["none", "answer", "reasoning", "tool"] as const) {
    const harness = createHarness(async (_request, _signal, delta, _workspace, _browser, _progress,
      _settled, _witness, _route, _memory, _extension, modelProgress) => {
      if (activity === "answer") await delta("partial");
      if (activity === "reasoning") await delta("thinking", "reasoning");
      if (activity === "tool") await modelProgress?.();
      throw new Error("FIXTURE_PRIVATE_74W");
    });
    send(harness, request());
    const failure = await waitForPayload(harness, payload => payload.type === "failure");
    assert.equal(failure.providerOutputObserved, activity !== "none", activity);
    assert.equal(JSON.stringify(failure).includes("FIXTURE_PRIVATE_74W"), false);
    harness.runtime.close();
  }
});

test("authenticated failure frames preserve safe provider classifications instead of raw errors", async () => {
  for (const [error, code] of [[{ statusCode: 403 }, "provider-authentication"], [{ cause: { code: "ECONNREFUSED" } }, "provider-unreachable"]] as const) {
    const harness = createHarness(async () => { throw Object.assign(new Error("fixture-secret request and key"), error); });
    send(harness, request());
    const failure = await waitForPayload(harness, payload => payload.type === "failure");
    assert.equal(failure.code, code);
    assert(!JSON.stringify(failure).includes("fixture-secret"));
    assert(!decodedResponses(harness).some(({ payload }) => payload.type === "result"));
    harness.runtime.close();
  }
});

test("HTTP failure keeps its status when its provider code echoes the API key", async () => {
  const apiKey = "invalid_request_error";
  const harness = createHarness(async () => {
    throw { statusCode: 400, data: { error: { code: apiKey, message: `Private body: ${apiKey}` } } };
  });
  const value = request();
  send(harness, { ...value, provider: { ...value.provider, apiKey } });
  const failure = await waitForPayload(harness, payload => payload.type === "failure");
  assert.equal(failure.code, "provider-request-rejected");
  assert.equal(failure.httpStatus, 400);
  assert.equal(failure.providerCode, undefined);
  assert.equal(JSON.stringify(failure).includes(apiKey), false);
});

test("oversized cumulative deltas fail closed rather than returning a final answer", async () => {
  const harness = createHarness(async (_request, _signal, onTextDelta) => {
    await onTextDelta("x".repeat(RUNTIME_LIMITS.maxOutputCharacters));
    await onTextDelta("x");
    return { text: "unreachable" };
  });
  send(harness, request());
  const failure = await waitForPayload(harness, (payload) => payload.code === "output-too-large");
  assert.equal(failure.requestId, "request_1");
  const deltas = decodedResponses(harness).filter(({ payload }) => payload.type === "delta");
  assert.equal(deltas.length, 1);
  assert.equal(String(deltas[0]?.payload.text).length, RUNTIME_LIMITS.maxOutputCharacters);
  assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
});

test("JSON escaping cannot inflate a result beyond the native response frame", async () => {
  const harness = createHarness(async (_request, _signal, onTextDelta) => {
    await onTextDelta("\u0000".repeat(RUNTIME_LIMITS.maxOutputCharacters));
    return { text: "unreachable" };
  });
  send(harness, request());
  await waitForPayload(harness, (payload) => payload.code === "output-too-large");
  assert.equal(decodedResponses(harness).some(({ payload }) => payload.type === "result"), false);
});

test("Unicode deltas preserve exact text at the cumulative character limit and fail at plus one", async () => {
  const exactText = "🙂".repeat(RUNTIME_LIMITS.maxOutputCharacters / 2);
  const exact = createHarness(async (_request, _signal, onTextDelta) => {
    await onTextDelta(exactText.slice(0, 32_768));
    await onTextDelta(exactText.slice(32_768));
    return { text: exactText, finishReason: "stop" };
  });
  send(exact, request());
  const result = await waitForPayload(exact, (payload) => payload.type === "result");
  assert.equal(result.text, exactText);
  assert.equal(String(result.text).length, RUNTIME_LIMITS.maxOutputCharacters);

  const plusOne = createHarness(async (_request, _signal, onTextDelta) => {
    await onTextDelta(exactText);
    await onTextDelta("x");
    return { text: "unreachable" };
  });
  send(plusOne, request({ requestId: "unicode_plus_one" }));
  const failure = await waitForPayload(plusOne, (payload) => payload.code === "output-too-large");
  assert.equal(failure.requestId, "unicode_plus_one");
  assert.equal(decodedResponses(plusOne).some(({ payload }) => payload.type === "result"), false);
});

const commandCall = { ...workspaceCall, toolName: "runCommand" as const, arguments: { path: ".", command: "printf test", timeoutSeconds: 120 } };
const commandWorkspace = { ...workspace, tools: ["runCommand" as const] };
const executionFrame = (call: Record<string, unknown>, state = "started") => ({ ...approvalFrame(call), type: "tool-execution", state });
const commandReceipt = (output = "test", exitCode = 0) => JSON.stringify({ status: "completed", output, exitCode, truncated: false, timedOut: false, cancelled: false, launched: true, cleanupIncomplete: false, workspaceChanged: false, message: "Command finished." });

test("command execution pauses the remaining generation budget for120sec with an independent125sec deadline", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let now = 0; t.mock.method(performance, "now", () => now);
  let drained = false;
  const harness = createHarness(async (_request, signal, _delta, execute) => {
    await execute(commandCall);
    await new Promise<void>((_, reject) => signal.addEventListener("abort", () => { drained = true; reject(signal.reason); }));
    return { text: "" };
  });
  send(harness, request({ workspace: commandWorkspace, timeoutMs: 60000 })); await flushMicrotasks();
  const call = decodedResponses(harness).find(({ payload }) => payload.type === "tool-call")!.payload;
  now += 10000; t.mock.timers.tick(10000);
  send(harness, approvalFrame(call)); now += 300000; t.mock.timers.tick(300000);
  send(harness, approvalFrame(call, "resumed"));
  now += 10000; t.mock.timers.tick(10000);
  send(harness, executionFrame(call)); now += 120000; t.mock.timers.tick(120000); await flushMicrotasks();
  assert(!decodedResponses(harness).some(({ payload }) => payload.type === "failure"));
  send(harness, executionFrame(call, "finished"));
  send(harness, { ...approvalFrame(call), type: "tool-result", state: undefined, success: true, output: commandReceipt() });
  await flushMicrotasks(); now += 39999; t.mock.timers.tick(39999); await flushMicrotasks(); assert(!drained);
  now++; t.mock.timers.tick(1); await flushMicrotasks(); assert(drained);
  assert(decodedResponses(harness).some(({ payload }) => payload.code === "timeout")); harness.runtime.close();
});

test("execution phase rejects identities, replay, preapproval, other tools and premature results", async () => {
  for (const mode of ["wrong-call", "wrong-grant", "wrong-run", "duplicate", "finish-first", "before-approval", "other-tool", "result-running"]) {
    const harness = createHarness(async (_request, _signal, _delta, execute) => { await execute(mode === "other-tool" ? mutationCall : commandCall); return { text: "" }; });
    send(harness, request({ workspace: mode === "other-tool" ? mutationWorkspace : commandWorkspace }));
    const call = await waitForPayload(harness, payload => payload.type === "tool-call");
    if (mode !== "before-approval") { send(harness, approvalFrame(call)); send(harness, approvalFrame(call, "resumed")); }
    const phase = executionFrame(call);
    if (mode === "wrong-call") phase.callId = "ffffffff-ffff-ffff-ffff-ffffffffffff";
    if (mode === "wrong-grant") phase.grantId = "ffffffff-ffff-ffff-ffff-ffffffffffff";
    if (mode === "wrong-run") phase.requestId = "other";
    if (mode === "finish-first") phase.state = "finished";
    send(harness, phase);
    if (mode === "duplicate") send(harness, phase);
    if (mode === "result-running") send(harness, { type: "tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success: true, output: commandReceipt() });
    assert(harness.runtime.isRejected, mode); harness.runtime.close();
  }
});

test("execution expiry and cancellation drain calls and reject late completion", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] }); t.mock.method(performance, "now", () => 0);
  for (const mode of ["expire", "cancel"]) {
    let drained = false;
    const harness = createHarness(async (_request, _signal, _delta, execute) => { try { await execute(commandCall); } finally { drained = true; } return { text: "" }; });
    send(harness, request({ workspace: commandWorkspace })); await flushMicrotasks();
    const call = decodedResponses(harness).find(({ payload }) => payload.type === "tool-call")!.payload;
    send(harness, approvalFrame(call)); send(harness, approvalFrame(call, "resumed")); send(harness, executionFrame(call));
    if (mode === "expire") { t.mock.timers.tick(604999); await flushMicrotasks(); assert(!drained); t.mock.timers.tick(1); }
    else send(harness, { type: "cancel", requestId: "stop_command", targetRequestId: call.requestId });
    await flushMicrotasks(); assert(drained);
    assert(decodedResponses(harness).some(({ payload }) => payload.code === (mode === "expire" ? "timeout" : "cancelled")));
    send(harness, executionFrame(call, "finished")); assert(harness.runtime.isRejected); harness.runtime.close();
  }
});

test("command receipts admit bounded failed output but reject malformed or oversized bypasses", () => {
  assert.doesNotThrow(() => new NativeWorkspaceResultBudget().accept(commandCall, { success: false, output: commandReceipt("x".repeat(65536), 1) }));
  assert.doesNotThrow(() => new NativeWorkspaceResultBudget().accept(commandCall, { success: true, output: commandReceipt("\u0001".repeat(65536)) }));
  assert.doesNotThrow(() => new NativeWorkspaceResultBudget().accept(commandCall, { success: false, output: commandReceipt("�".repeat(65536), 1) }));
  for (const output of ["x".repeat(4097), commandReceipt("x".repeat(196609), 1), commandReceipt("x", 0), commandReceipt("x", 1).replace('"launched":true', '"launched":null')]) {
    assert.throws(() => new NativeWorkspaceResultBudget().accept(commandCall, { success: false, output }));
  }
  assert.throws(() => new NativeWorkspaceResultBudget().accept(workspaceCall, { success: false, output: commandReceipt("x".repeat(5000), 1) }));
  assert.throws(() => nativeWorkspaceInputSchemas.runCommand.parse({ path: ".", command: "x".repeat(8193) }));
  assert.throws(() => nativeWorkspaceInputSchemas.runCommand.parse({ path: ".", command: "ok", timeoutSeconds: 601 }));
  assert.equal(nativeWorkspaceInputSchemas.runCommand.parse({ path: ".", command: "ok" }).timeoutSeconds, undefined);
});


test("local workspace generation continues past two minutes with a bounded ten-minute deadline", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let aborted = false;
  const harness = createHarness(async (_request, signal) => {
    await new Promise<void>((_, reject) => signal.addEventListener("abort", () => { aborted = true; reject(signal.reason); }));
    return { text: "" };
  });
  send(harness, request({ workspace, timeoutMs: 600000 }));
  await flushMicrotasks();
  assert(decodedResponses(harness).some(({ payload }) => payload.type === "accepted"));
  t.mock.timers.tick(120001); await flushMicrotasks();
  assert.equal(aborted, false, "a valid multi-step coding run must survive the old deadline");
  t.mock.timers.tick(479998); await flushMicrotasks(); assert.equal(aborted, false);
  t.mock.timers.tick(1); await flushMicrotasks(); assert.equal(aborted, true);
  assert(decodedResponses(harness).some(({ payload }) => payload.code === "timeout"));
  harness.runtime.close();
});

test("long workspace budgets preserve explicit cancellation and reject ungranted expansion", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const candidate of [{ timeoutMs: 120001 }, { workspace, timeoutMs: 600001 }]) {
    let generated = false;
    const harness = createHarness(async () => { generated = true; return { text: "" }; });
    send(harness, request(candidate)); await flushMicrotasks();
    assert.equal(generated, false);
    assert(decodedResponses(harness).some(({ payload }) => payload.code === "invalid-request"));
    harness.runtime.close();
  }
  let aborted = false;
  const harness = createHarness(async (_request, signal) => {
    await new Promise<void>((_, reject) => signal.addEventListener("abort", () => { aborted = true; reject(signal.reason); }));
    return { text: "" };
  });
  send(harness, request({ workspace, timeoutMs: 600000 })); await flushMicrotasks();
  t.mock.timers.tick(120001); await flushMicrotasks(); assert.equal(aborted, false);
  send(harness, { type: "cancel", requestId: "cancel-long-workspace", targetRequestId: "request_1" });
  await flushMicrotasks();
  assert.equal(aborted, true);
  assert(decodedResponses(harness).some(({ payload }) => payload.code === "cancelled"));
  harness.runtime.close();
});


test("local output reservation accepts8192 and rejects8193 before generation", async () => {
  for (const maxOutputTokens of [8192, 8193]) {
    let calls = 0;
    const harness = createHarness(async req => {
      calls++; assert.equal(req.maxOutputTokens, 8192);
      return { text: "", finishReason: "stop" };
    });
    send(harness, request({ maxOutputTokens }));
    await waitForPayload(harness, payload => payload.type === (maxOutputTokens === 8192 ? "result" : "failure"));
    assert.equal(calls, maxOutputTokens === 8192 ? 1 : 0);
    harness.runtime.close();
  }
});

test("protocol generate accepts 60 valid short history messages", async () => {
  let calls = 0;
  const harness = createHarness(async (req, _signal, onTextDelta) => {
    calls++;
    assert.equal(req.history.length, 60);
    await onTextDelta("accepted-60-history");
    return { text: "accepted-60-history", finishReason: "stop" };
  });
  const valid60 = Array.from({ length: 60 }, (_, i) => ({
    role: i % 2 === 0 ? ("user" as const) : ("assistant" as const),
    content: `turn-${i}`,
  }));
  send(harness, request({ history: valid60 }));
  const payload = await waitForPayload(harness, (p) => p.type === "result" || p.type === "failure");
  assert.equal(payload.type, "result");
  assert.equal(payload.text, "accepted-60-history");
  assert.equal(calls, 1);
  harness.runtime.close();
});

test("protocol generate rejects 61 history messages", async () => {
  let rejectedCalls = 0;
  const harness = createHarness(async () => {
    rejectedCalls++;
    return { text: "unexpected", finishReason: "stop" };
  });
  const invalid61 = Array.from({ length: 61 }, (_, i) => ({
    role: i % 2 === 0 ? ("user" as const) : ("assistant" as const),
    content: `turn-${i}`,
  }));
  send(harness, request({ history: invalid61 }));
  const failure = await waitForPayload(harness, (p) => p.type === "failure");
  assert.equal(failure.code, "invalid-request");
  assert.equal(rejectedCalls, 0);
  harness.runtime.close();
});

test("protocol generate retains conversation byte and request frame refusal at 60 message scale", async () => {
  // 1. Oversized conversation characters: 60 messages * 1200 chars = 72,000 chars > 65,536 limit
  let byteCalls = 0;
  const byteHarness = createHarness(async () => {
    byteCalls++;
    return { text: "unexpected", finishReason: "stop" };
  });
  const oversized60 = Array.from({ length: 60 }, (_, i) => ({
    role: i % 2 === 0 ? ("user" as const) : ("assistant" as const),
    content: "x".repeat(1200),
  }));
  send(byteHarness, request({ history: oversized60 }));
  const byteFailure = await waitForPayload(byteHarness, (p) => p.type === "failure");
  assert.equal(byteFailure.code, "invalid-request");
  assert.equal(byteCalls, 0);
  byteHarness.runtime.close();

  // 2. 60-message request inflating frame beyond 64KiB is refused before generation
  let frame60Calls = 0;
  const frame60Harness = createHarness(async () => {
    frame60Calls++;
    return { text: "unexpected", finishReason: "stop" };
  });
  const frame60History = Array.from({ length: 60 }, (_, i) => ({
    role: i % 2 === 0 ? ("user" as const) : ("assistant" as const),
    content: "y".repeat(700),
  }));
  send(frame60Harness, request({ prompt: "z".repeat(15_000), history: frame60History }));
  const frame60Failure = await waitForPayload(frame60Harness, (p) => p.type === "failure");
  assert.equal(frame60Failure.code, "frame-too-large");
  assert.equal(frame60Calls, 0);
  frame60Harness.runtime.close();
});

test("turn output allowance is authenticated, optional, bounded and separate from per-call tokens", async () => {
  for (const allowance of [undefined, 64, 32_768, 65_536, null, 63, 65_537, 100.5, "128"]) {
    const valid = allowance === undefined || (typeof allowance === "number" && Number.isInteger(allowance) && allowance >= 64 && allowance <= 65_536);
    let calls = 0;
    const harness = createHarness(async (value, _signal, onTextDelta) => {
      calls++;
      assert.equal(value.maxTurnOutputTokens, allowance);
      assert.equal(value.maxOutputTokens, 256);
      await onTextDelta("synthetic");
      return { text: "synthetic", finishReason: "stop" };
    });
    const ready = decodedResponses(harness)[0].payload;
    assert.deepEqual((ready.limits as Record<string, unknown>).turnOutputBudget,
      { version: 1, minimumTokens: 64, maximumTokens: 65_536 });
    send(harness, { ...request(), ...(allowance === undefined ? {} : { maxTurnOutputTokens: allowance }) });
    await waitForPayload(harness, payload => payload.type === (valid ? "result" : "failure"));
    assert.equal(calls, valid ? 1 : 0);
    harness.runtime.close();
  }
});

test("memory-only grant sends an authenticated scoped call without workspace or browser access", async () => {
  const memory = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
    tools: ["memory_inspect", "memory_read", "memory_write"] as ("memory_inspect" | "memory_read" | "memory_write")[] };
  const harness = createHarness(async (received, _signal, delta, _workspace, _browser, _progress, _settled, _witness, _route, executeMemory) => {
    assert.deepEqual(received.memory, memory);
    assert.equal(received.memoryContext, "MEMORY VAULT pinned synthetic");
    assert.equal(received.workspace, undefined);
    assert.equal(received.browser, undefined);
    assert(executeMemory);
    const result = await executeMemory({ callId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", grantId: memory.grantId,
      toolName: "memory_write", arguments: { relativePath: "test.md", text: "synthetic", destination: "handoffs" } });
    assert.equal(result.success, true);
    await delta("saved");
    return { text: "saved", finishReason: "stop" };
  });
  send(harness, request({ memory, memoryContext: "MEMORY VAULT pinned synthetic" }));
  const call = await waitForPayload(harness, payload => payload.type === "memory-tool-call");
  assert.equal(call.toolName, "memory_write");
  assert.equal(call.grantId, memory.grantId);
  assert.deepEqual(call.arguments, { relativePath: "test.md", text: "synthetic", destination: "handoffs" });
  send(harness, { type: "memory-tool-result", requestId: call.requestId, callId: call.callId,
    grantId: call.grantId, success: true, output: JSON.stringify({ path: "handoffs/test.md", text: "synthetic", hash: "a".repeat(64) }) });
  assert.equal((await waitForPayload(harness, payload => payload.type === "result")).text, "saved");
  harness.runtime.close();
});

test("extension tool call uses authenticated host broker and ignores provider call identity", async () => {
  const extensions = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", skills: [], tools: [{
    serverId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", serverName: "demo-server", toolName: "issues/list.v1",
    description: "List issues", inputSchema: { type: "object", properties: { project: { type: "string" } } },
  }] };
  const harness = createHarness(async (_request, _signal, delta, _workspace, _browser, _progress, _settled, _witness, _route, _memory, executeExtension) => {
    assert(executeExtension);
    const result = await executeExtension({ callId: "provider-controlled", grantId: extensions.grantId,
      serverId: extensions.tools[0].serverId, toolName: extensions.tools[0].toolName, arguments: { project: "alpha" } });
    assert.deepEqual(result, { success: true, output: "one issue" });
    await delta("Found one issue");
    return { text: "Found one issue", finishReason: "stop" };
  });
  send(harness, request({ extensions }));
  const call = await waitForPayload(harness, value => value.type === "extension-tool-call");
  assert.equal(call.grantId, extensions.grantId);
  assert.equal(call.serverId, extensions.tools[0].serverId);
  assert.equal(call.toolName, extensions.tools[0].toolName);
  assert.notEqual(call.callId, "provider-controlled");
  send(harness, { type: "extension-tool-result", requestId: call.requestId, callId: call.callId,
    grantId: call.grantId, success: true, output: "one issue" });
  assert.equal((await waitForPayload(harness, value => value.type === "result")).text, "Found one issue");
  harness.runtime.close();
});

test("a loaded skill may be long, a refused one says why, and an extension keeps its smaller limit", async () => {
  const extensions = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", skills: [], tools: [{
    serverId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", serverName: "demo-server", toolName: "list",
    description: "List", inputSchema: { type: "object" },
  }], loadable: [{ id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd", name: "house-tone", description: "Any text" }] };
  const long = "\u65e5".repeat(40_000);
  const harness = createHarness(async (_request, _signal, delta, _workspace, _browser, _progress, _settled, _witness, _route, _memory, executeExtension) => {
    const load = () => executeExtension!({ callId: "provider", grantId: extensions.grantId, serverId: extensions.grantId,
      toolName: "useSkill", arguments: { name: "house-tone" } });
    assert.deepEqual(await load(), { success: true, output: long });
    assert.deepEqual(await load(), { success: false, output: "Too long for this model." });
    await load(); await load();
    await assert.rejects(load(), /not authorized/);
    await executeExtension!({ callId: "provider", grantId: extensions.grantId, serverId: extensions.tools[0].serverId, toolName: "list", arguments: {} });
    await delta("unsafe");
    return { text: "unsafe", finishReason: "stop" };
  });
  send(harness, request({ extensions }));
  const seen = new Set<unknown>();
  const answer = async (success: boolean, output: string) => {
    const call = await waitForPayload(harness, value => value.type === "extension-tool-call" && !seen.has(value.callId));
    seen.add(call.callId);
    send(harness, { type: "extension-tool-result", requestId: call.requestId, callId: call.callId, grantId: call.grantId, success, output });
    return call;
  };
  assert.equal((await answer(true, long)).toolName, "useSkill");
  await answer(false, "Too long for this model.");
  await answer(true, "a"); await answer(true, "b");
  assert.equal((await answer(true, "x".repeat(16_385))).toolName, "list");
  assert.equal((await waitForPayload(harness, value => value.type === "failure")).code, "invalid-request");
  harness.runtime.close();
});

test("extension result with a different grant rejects the session", async () => {
  const extensions = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", skills: [], tools: [{
    serverId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", serverName: "demo-server", toolName: "list",
    description: "List", inputSchema: { type: "object" },
  }] };
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, _settled, _witness, _route, _memory, executeExtension) => {
    await executeExtension!({ callId: "provider-controlled", grantId: extensions.grantId,
      serverId: extensions.tools[0].serverId, toolName: "list", arguments: {} });
    return { text: "unsafe", finishReason: "stop" };
  });
  send(harness, request({ extensions }));
  const call = await waitForPayload(harness, value => value.type === "extension-tool-call");
  send(harness, { type: "extension-tool-result", requestId: call.requestId, callId: call.callId,
    grantId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc", success: true, output: "bad" });
  assert.equal((await waitForPayload(harness, value => value.type === "failure")).code, "invalid-request");
  harness.runtime.close();
});

test("extension host failure detail is replaced with a generic tool result", async () => {
  const extensions = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", skills: [], tools: [{
    serverId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", serverName: "demo-server", toolName: "list",
    description: "List", inputSchema: { type: "object" },
  }] };
  const harness = createHarness(async (_request, _signal, delta, _workspace, _browser, _progress, _settled, _witness, _route, _memory, executeExtension) => {
    const result = await executeExtension!({ callId: "provider", grantId: extensions.grantId,
      serverId: extensions.tools[0].serverId, toolName: "list", arguments: {} });
    assert.deepEqual(result, { success: false, output: "Extension tool unavailable." });
    await delta("Unavailable");
    return { text: "Unavailable", finishReason: "stop" };
  });
  send(harness, request({ extensions }));
  const call = await waitForPayload(harness, value => value.type === "extension-tool-call");
  send(harness, { type: "extension-tool-result", requestId: call.requestId, callId: call.callId,
    grantId: call.grantId, success: false, output: "secret endpoint 127.0.0.1" });
  assert.equal((await waitForPayload(harness, value => value.type === "result")).text, "Unavailable");
  harness.runtime.close();
});

test("concurrent extension callbacks cannot dispatch a second host call", async () => {
  const extensions = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", skills: [], tools: [{
    serverId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", serverName: "demo-server", toolName: "list",
    description: "List", inputSchema: { type: "object" },
  }] };
  const harness = createHarness(async (_request, _signal, delta, _workspace, _browser, _progress, _settled, _witness, _route, _memory, executeExtension) => {
    const call = { callId: "provider", grantId: extensions.grantId, serverId: extensions.tools[0].serverId,
      toolName: "list", arguments: {} };
    const [first, second] = await Promise.allSettled([executeExtension!(call), executeExtension!(call)]);
    assert.equal(first.status, "fulfilled");
    assert.equal(second.status, "rejected");
    await delta("Only one call");
    return { text: "Only one call", finishReason: "stop" };
  });
  send(harness, request({ extensions }));
  const call = await waitForPayload(harness, value => value.type === "extension-tool-call");
  send(harness, { type: "extension-tool-result", requestId: call.requestId, callId: call.callId,
    grantId: call.grantId, success: true, output: "ok" });
  assert.equal((await waitForPayload(harness, value => value.type === "result")).text, "Only one call");
  assert.equal(decodedResponses(harness).filter(({ payload }) => payload.type === "extension-tool-call").length, 1);
  harness.runtime.close();
});

test("memory result from another grant cannot settle the outstanding call", async () => {
  const memory = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", tools: ["memory_read"] as "memory_read"[] };
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, _settled, _witness, _route, executeMemory) => {
    await executeMemory!({ callId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", grantId: memory.grantId,
      toolName: "memory_read", arguments: { path: "shared/test.md" } });
    return { text: "unexpected", finishReason: "stop" };
  });
  send(harness, request({ memory }));
  const call = await waitForPayload(harness, payload => payload.type === "memory-tool-call");
  send(harness, { type: "memory-tool-result", requestId: call.requestId, callId: call.callId,
    grantId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc", success: true, output: "{}" });
  assert.equal((await waitForPayload(harness, payload => payload.type === "failure")).code, "invalid-request");
  harness.runtime.close();
});

test("vault-changed memory refusal cancels before another provider round", async () => {
  const memory = { version: 1 as const, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", tools: ["memory_read"] as "memory_read"[] };
  let continued = false;
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, _settled, _witness, _route, executeMemory) => {
    await executeMemory!({ callId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", grantId: memory.grantId,
      toolName: "memory_read", arguments: { path: "shared/note.md" } });
    continued = true;
    return { text: "unsafe", finishReason: "stop" };
  });
  send(harness, request({ memory, memoryContext: "Pinned synthetic note" }));
  const call = await waitForPayload(harness, payload => payload.type === "memory-tool-call");
  send(harness, { type: "memory-tool-result", requestId: call.requestId, callId: call.callId,
    grantId: call.grantId, success: false, output: "Memory vault changed. Retry this action." });
  const failure = await waitForPayload(harness, payload => payload.type === "failure");
  assert.equal(failure.code, "cancelled");
  assert.equal(continued, false);
  harness.runtime.close();
});

test("authenticated reasoning deltas stay separate and share the existing output ceiling", async () => {
  const harness = createHarness(async (_request, _signal, delta) => {
    await delta("Private thought", "reasoning");
    await delta("Answer");
    return { text: "Answer", finishReason: "stop" };
  });
  send(harness, request());
  const result = await waitForPayload(harness, value => value.type === "result");
  assert.equal(result.text, "Answer");
  const events = decodedResponses(harness).map(({ payload }) => payload);
  assert.equal(events.find(value => value.type === "reasoning-delta")?.text, "Private thought");
  assert.equal(events.find(value => value.type === "delta")?.text, "Answer");
  harness.runtime.close();
  const bounded = createHarness(async (_request, _signal, delta) => {
    await delta("x".repeat(RUNTIME_LIMITS.maxOutputCharacters), "reasoning");
    await delta("x");
    return { text: "x" };
  });
  send(bounded, request());
  assert.equal((await waitForPayload(bounded, value => value.type === "failure")).code, "output-too-large");
  assert(!decodedResponses(bounded).some(({ payload }) => payload.type === "result"));
  bounded.runtime.close();
});

test("authenticated composer attachment admission retains relative paths and bytes and refuses unsafe names", async () => {
  let seen: GenerateRequest["attachments"];
  const valid = createHarness(async (input, _signal, delta, _workspace, _browser, _progress, settle) => {
    seen = input.attachments;
    await delta("fixture");
    await settle([], true);
    return { text: "fixture", finishReason: "stop" };
  });
  const fixture = Buffer.from("\uFEFFfixture text\r\n");
  send(valid, {
    ...request({ contextPolicy: localWorkerPolicy, maxOutputTokens: 256 }),
    attachments: [{ name: "project/src/fixture.txt", mediaType: "text/plain", bytes: fixture.toString("base64") }],
  });
  const terminal = await waitForPayload(valid, payload => payload.type === "result" || payload.type === "failure");
  assert.equal(terminal.type, "result", String(terminal.code));
  assert.equal(seen?.[0].name, "project/src/fixture.txt");
  assert.equal(seen?.[0].text, "\uFEFFfixture text\r\n");
  assert.deepEqual(Buffer.from(seen?.[0].bytes ?? []), fixture);
  valid.runtime.close();

  for (const entry of [
    { name: "../fixture.txt", mediaType: "text/plain", bytes: fixture.toString("base64") },
    { name: "project/../fixture.txt", mediaType: "text/plain", bytes: fixture.toString("base64") },
    { name: "/project/fixture.txt", mediaType: "text/plain", bytes: fixture.toString("base64") },
    { name: "project\\fixture.txt", mediaType: "text/plain", bytes: fixture.toString("base64") },
    { name: "fixture.png", mediaType: "image/png", bytes: fixture.toString("base64") },
  ]) {
    const rejected = createHarness(async () => { assert.fail("An invalid attachment entered the engine"); });
    send(rejected, { ...request({ contextPolicy: localWorkerPolicy, maxOutputTokens: 256 }), attachments: [entry] });
    const failure = await waitForPayload(rejected, payload => payload.type === "failure");
    assert.equal(failure.code, "invalid-request");
    rejected.runtime.close();
  }
});

test("tab-scoped browser wire opens without a document and accepts a later cross-origin snapshot", async () => {
  const scoped: NativeBrowser = { ...browser, tabScoped: true, tools: ["browser_open", "browser_snapshot"] };
  const harness = createHarness(async (input, _signal, delta, _execute, executeBrowser) => {
    assert.deepEqual(input.browser, scoped);
    const opened = await executeBrowser({ ...browserCall, toolName: "browser_open", arguments: { text: "coffee shops" } });
    assert.deepEqual(JSON.parse(opened.output), { status: "opened" });
    const inspected = await executeBrowser(browserCall);
    assert.equal(JSON.parse(inspected.output).origin, "https://other.example");
    await delta("Inspected");
    return { text: "Inspected" };
  });
  try {
    send(harness, request({ browser: scoped }));
    const open = await waitForPayload(harness, value => value.type === "browser-tool-call" || value.type === "failure");
    assert.equal(open.type, "browser-tool-call");
    assert.equal(open.toolName, "browser_open");
    assert.deepEqual(open.arguments, { text: "coffee shops" });
    send(harness, browserReply(open, { output: JSON.stringify({ status: "opened" }) }));
    const inspect = await waitForPayload(harness, value => value.type === "browser-tool-call" && value.callId !== open.callId);
    assert.equal(inspect.toolName, "browser_snapshot");
    send(harness, browserReply(inspect, { output: snapshotOutput({ origin: "https://other.example", url: "https://other.example/coffee" }) }));
    const terminal = await waitForPayload(harness, value => value.type === "result" || value.type === "failure");
    assert.equal(terminal.type, "result", JSON.stringify(terminal));
  } finally {
    harness.runtime.close();
  }
});
