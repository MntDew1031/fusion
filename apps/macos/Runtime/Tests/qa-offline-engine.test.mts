import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import type { NativeWorkspaceCall, NativeWorkspaceExecute, NativeWorkspaceResult } from "../../../../src/mastra/tools/native-workspace-tool-schema";
import type { GenerateRequest, NativeContextCharge } from "../protocol";
import {
  QA_INVOICE_FIXED, QA_INVOICE_INITIAL, QA_OUTPUTS, QA_PROMPTS, QA_TEST_INVOICE,
  generateNativeLocalResponse,
} from "../qa-offline-engine";

const grantId = "12345678-1234-4234-8234-123456789abc";
const policy = {
  version: 1, capacityTokens: 8192, capacityProvenance: "manual", outputReserveTokens: 256,
  accountingPolicy: "estimated-openai-compatible-body-v1",
} as const;

function request(prompt: string, history: GenerateRequest["history"] = [], tools: GenerateRequest["workspace"] = undefined): GenerateRequest {
  return {
    type: "generate", requestId: "qa_fixture", prompt, history,
    provider: { kind: "custom", providerId: "custom", modelId: "fusion-offline-fixture", baseUrl: "http://127.0.0.1:1/v1" },
    timeoutMs: 60_000, maxOutputTokens: 256, contextPolicy: policy, workspace: tools,
  };
}

function grant(...tools: NativeWorkspaceCall["toolName"][]): GenerateRequest["workspace"] {
  return { version: 1, grantId, tools };
}

function readOutput(path: string, text: string): NativeWorkspaceResult {
  return { success: true, output: JSON.stringify({
    path, text, byteCount: Buffer.byteLength(text, "utf8"), sha256: createHash("sha256").update(text).digest("hex"),
  }) };
}

function commandOutput(exitCode: 0 | 1): NativeWorkspaceResult {
  return { success: exitCode === 0, output: JSON.stringify({
    status: "completed", output: exitCode === 0 ? "PASS: 2 invoice checks\n"
      : "Traceback (most recent call last):\n  File \"test_invoice.py\", line 3\nAssertionError\n",
    exitCode, truncated: false, timedOut: false, cancelled: false, launched: true,
    cleanupIncomplete: false, workspaceChanged: false, message: "Command finished.",
  }) };
}

function host(startingInvoice = QA_INVOICE_INITIAL) {
  const calls: NativeWorkspaceCall[] = [];
  let invoice = startingInvoice;
  const execute: NativeWorkspaceExecute = async call => {
    calls.push(call);
    if (call.toolName === "readFile") {
      const path = call.arguments.path;
      assert(path === "invoice.py" || path === "test_invoice.py");
      return readOutput(path, path === "invoice.py" ? invoice : QA_TEST_INVOICE);
    }
    if (call.toolName === "editFile") {
      assert.deepEqual(call.arguments, {
        path: "invoice.py", expectedHash: createHash("sha256").update(QA_INVOICE_INITIAL).digest("hex"),
        oldText: "return sum(items) + 1", newText: "return sum(items)",
      });
      assert.equal(invoice, QA_INVOICE_INITIAL);
      invoice = QA_INVOICE_FIXED;
      return { success: true, output: "Saved and verified." };
    }
    assert.equal(call.toolName, "runCommand");
    assert.deepEqual(call.arguments, { path: ".", command: "python3 -B test_invoice.py", timeoutSeconds: 10 });
    return commandOutput(invoice === QA_INVOICE_INITIAL ? 1 : 0);
  };
  return { calls, execute, invoice: () => invoice };
}

async function generate(value: GenerateRequest, execute: NativeWorkspaceExecute, signal = new AbortController().signal) {
  const deltas: string[] = [];
  const settled: { charges: readonly NativeContextCharge[]; cleanupConfirmed?: boolean }[] = [];
  const result = await generateNativeLocalResponse(value, signal, async text => { deltas.push(text); },
    execute, async () => { throw new Error("Unexpected browser call."); },
    async () => { throw new Error("Unexpected context summary."); },
    async (charges, cleanupConfirmed) => { settled.push({ charges, cleanupConfirmed }); });
  return { result, deltas, settled };
}

const inspectHistory = [
  { role: "user" as const, content: QA_PROMPTS.inspect },
  { role: "assistant" as const, content: QA_OUTPUTS.inspect },
];
const fixHistory = [
  ...inspectHistory,
  { role: "user" as const, content: QA_PROMPTS.fix },
  { role: "assistant" as const, content: QA_OUTPUTS.fix },
];
const verifyHistory = [
  { role: "user" as const, content: QA_PROMPTS.verify },
  { role: "assistant" as const, content: QA_OUTPUTS.verify },
];

test("exact prompts request failure, edit, pass, and read-only follow-up stages", async () => {
  const fixture = host();
  const inspect = await generate(request(QA_PROMPTS.inspect, [], grant("readFile", "runCommand")), fixture.execute);
  assert.deepEqual(inspect, { result: { text: QA_OUTPUTS.inspect, finishReason: "stop" },
    deltas: [QA_OUTPUTS.inspect], settled: [{ charges: [], cleanupConfirmed: undefined }] });
  assert.deepEqual(fixture.calls.map(call => call.toolName), ["readFile", "readFile", "runCommand"]);
  assert.equal(fixture.invoice(), QA_INVOICE_INITIAL);

  const fixRequest = request(QA_PROMPTS.fix, inspectHistory, grant("readFile", "editFile", "runCommand"));
  const originalHistory = structuredClone(fixRequest.history);
  const fix = await generate(fixRequest, fixture.execute);
  assert.deepEqual(fix.result, { text: QA_OUTPUTS.fix, finishReason: "stop" });
  assert.deepEqual(fix.deltas, [QA_OUTPUTS.fix]);
  assert.deepEqual(fix.settled, [{ charges: [], cleanupConfirmed: undefined }]);
  assert.deepEqual(fixRequest.history, originalHistory);
  assert.deepEqual(fixture.calls.slice(3).map(call => call.toolName),
    ["readFile", "readFile", "editFile", "readFile", "readFile", "runCommand"]);
  assert.equal(fixture.invoice(), QA_INVOICE_FIXED);

  const beforeFollowUp = fixture.calls.length;
  const followUp = await generate(request(QA_PROMPTS.followUp, fixHistory, grant("readFile")), fixture.execute);
  assert.deepEqual(followUp.result, { text: QA_OUTPUTS.followUp, finishReason: "stop" });
  assert.deepEqual(fixture.calls.slice(beforeFollowUp).map(call => call.toolName), ["readFile", "readFile"]);
  assert.equal(fixture.invoice(), QA_INVOICE_FIXED);

  const beforeReplay = fixture.calls.length;
  await assert.rejects(generate(fixRequest, fixture.execute), /content differs/);
  assert.deepEqual(fixture.calls.slice(beforeReplay).map(call => call.toolName), ["readFile"]);
});

test("fresh recovery verifies saved correction with one command and read-only follow-up", async () => {
  const fixture = host(QA_INVOICE_FIXED);
  const verified = await generate(request(QA_PROMPTS.verify, [], grant("readFile", "runCommand")), fixture.execute);
  assert.deepEqual(verified, { result: { text: QA_OUTPUTS.verify, finishReason: "stop" },
    deltas: [QA_OUTPUTS.verify], settled: [{ charges: [], cleanupConfirmed: undefined }] });
  assert.deepEqual(fixture.calls.map(call => call.toolName), ["readFile", "readFile", "runCommand"]);
  assert.equal(fixture.invoice(), QA_INVOICE_FIXED);

  const beforeFollowUp = fixture.calls.length;
  const followUp = await generate(request(QA_PROMPTS.followUp, verifyHistory, grant("readFile")), fixture.execute);
  assert.equal(followUp.result.text, QA_OUTPUTS.followUp);
  assert.deepEqual(fixture.calls.slice(beforeFollowUp).map(call => call.toolName), ["readFile", "readFile"]);
});

test("recovery refuses unsaved correction, failed command, and stale histories", async () => {
  const initial = host();
  await assert.rejects(generate(request(QA_PROMPTS.verify, [], grant("readFile", "runCommand")), initial.execute),
    /content differs/);
  assert.deepEqual(initial.calls.map(call => call.toolName), ["readFile"]);

  const changedTest = host(QA_INVOICE_FIXED);
  await assert.rejects(generate(request(QA_PROMPTS.verify, [], grant("readFile", "runCommand")), async call => {
    const result = await changedTest.execute(call);
    return call.toolName === "readFile" && call.arguments.path === "test_invoice.py"
      ? readOutput("test_invoice.py", "unexpected test content\n") : result;
  }), /content differs/);
  assert.deepEqual(changedTest.calls.map(call => call.toolName), ["readFile", "readFile"]);

  const failed = host(QA_INVOICE_FIXED);
  await assert.rejects(generate(request(QA_PROMPTS.verify, [], grant("readFile", "runCommand")), async call => {
    const result = await failed.execute(call);
    return call.toolName === "runCommand" ? commandOutput(1) : result;
  }), /expected real test result/);
  assert.deepEqual(failed.calls.map(call => call.toolName), ["readFile", "readFile", "runCommand"]);

  const stale = host(QA_INVOICE_FIXED);
  await assert.rejects(generate(request(QA_PROMPTS.verify, inspectHistory, grant("readFile", "runCommand")), stale.execute),
    /history does not match/);
  await assert.rejects(generate(request(QA_PROMPTS.followUp, [
    { role: "user", content: QA_PROMPTS.verify },
    { role: "assistant", content: "An unverified answer" },
  ], grant("readFile")), stale.execute), /history does not match/);
  assert.equal(stale.calls.length, 0);
});

test("unsupported prompt and mismatched history or grant make no tool call", async () => {
  const fixture = host();
  for (const value of [
    request("Fix my invoice", [], grant("readFile", "editFile", "runCommand")),
    request(QA_PROMPTS.fix, [], grant("readFile", "editFile", "runCommand")),
    request(QA_PROMPTS.fix, inspectHistory, grant("readFile", "runCommand", "trashPath")),
    request(QA_PROMPTS.followUp, inspectHistory, grant("readFile")),
  ]) {
    const settlements: (readonly NativeContextCharge[])[] = [];
    await assert.rejects(generateNativeLocalResponse(value, new AbortController().signal, async () => {},
      fixture.execute, async () => { throw new Error("Unexpected browser call."); }, async () => {},
      async charges => { settlements.push(charges); }));
    assert.deepEqual(settlements, [[]]);
  }
  assert.equal(fixture.calls.length, 0);
  const hello = await generate(request(QA_PROMPTS.hello, [], grant("readFile", "editFile")), fixture.execute);
  assert.equal(hello.result.text, QA_OUTPUTS.hello);
  assert.equal(fixture.calls.length, 0);
});

test("wrong provider route and API key are rejected before workspace calls", async () => {
  const fixture = host();
  const valid = request(QA_PROMPTS.inspect, [], grant("readFile", "runCommand"));
  for (const provider of [
    { ...valid.provider, kind: "ollama" as const },
    { ...valid.provider, providerId: "other" },
    { ...valid.provider, modelId: "other" },
    { ...valid.provider, baseUrl: "http://127.0.0.1:2/v1" },
    { ...valid.provider, apiKey: "unwanted" },
  ]) {
    await assert.rejects(generate({ ...valid, provider }, fixture.execute), /provider route is invalid/);
  }
  assert.equal(fixture.calls.length, 0);
});

test("unexpected file bytes, declined edit, and failed verification stop before another action", async () => {
  const badRead: NativeWorkspaceExecute = async call => readOutput(call.arguments.path, "unexpected\n");
  let calls = 0;
  await assert.rejects(generate(request(QA_PROMPTS.inspect, [], grant("readFile", "runCommand")), async call => {
    calls++; return badRead(call);
  }), /content differs/);
  assert.equal(calls, 1);

  const declined = host();
  await assert.rejects(generate(request(QA_PROMPTS.fix, inspectHistory, grant("readFile", "editFile", "runCommand")), async call => {
    if (call.toolName === "editFile") return { success: false, output: "The project change was declined. No write was performed." };
    return declined.execute(call);
  }), /reviewed edit did not complete/);
  assert.deepEqual(declined.calls.map(call => call.toolName), ["readFile", "readFile"]);
  assert.equal(declined.invoice(), QA_INVOICE_INITIAL);

  const failed = host();
  await assert.rejects(generate(request(QA_PROMPTS.fix, inspectHistory, grant("readFile", "editFile", "runCommand")), async call => {
    const result = await failed.execute(call);
    return call.toolName === "runCommand" ? { ...result, output: commandOutput(1).output, success: false } : result;
  }), /expected real test result/);
  assert.deepEqual(failed.calls.map(call => call.toolName),
    ["readFile", "readFile", "editFile", "readFile", "readFile", "runCommand"]);
});

test("Stop cancels the bounded no-tool wait and settles zero context charges", async () => {
  const controller = new AbortController();
  let calls = 0;
  const settlements: (readonly NativeContextCharge[])[] = [];
  const pending = generateNativeLocalResponse(request(QA_PROMPTS.wait), controller.signal, async () => {},
    async () => { calls++; throw new Error("Unexpected workspace call."); },
    async () => { throw new Error("Unexpected browser call."); }, async () => {},
    async charges => { settlements.push(charges); });
  controller.abort(new Error("Stopped by QA"));
  await assert.rejects(pending, /Stopped by QA/);
  assert.equal(calls, 0);
  assert.deepEqual(settlements, [[]]);
});

test("cancellation after a host read prevents the next tool call", async () => {
  const controller = new AbortController();
  const fixture = host();
  await assert.rejects(generate(request(QA_PROMPTS.inspect, [], grant("readFile", "runCommand")), async call => {
    const result = await fixture.execute(call);
    controller.abort(new Error("Stopped during read"));
    return result;
  }, controller.signal), /Stopped during read/);
  assert.deepEqual(fixture.calls.map(call => call.toolName), ["readFile"]);
});
