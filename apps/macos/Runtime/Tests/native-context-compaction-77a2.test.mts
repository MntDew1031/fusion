import assert from "node:assert/strict";
import { test } from "node:test";
import { accountSerializedProviderBody, newestUserContentExceedsBudget, type ContextBudgetPolicy } from "../../../../src/mastra/native-context-budget";
import { NativeContextCoordinator } from "../../../../src/mastra/native-context-coordinator";
import { inspectOriginalContext, NativeContextError, projectOriginalObservationPayloads } from "../../../../src/mastra/native-context-cycles";
import { historicalTextProjection } from "../../../../src/mastra/native-historical-context";
import { nativeFailureDiagnostic } from "../diagnostics";

const policy: ContextBudgetPolicy = { version: 1, capacityTokens: 4096, outputReserveTokens: 512,
  capacityProvenance: "manual", accountingPolicy: "estimated-openai-compatible-body-v1" };
const body = (messages: unknown[], budget = policy, tools?: unknown[]) => JSON.stringify({
  model: "fixture", max_tokens: budget.outputReserveTokens, messages, ...(tools ? { tools } : {}),
});
function read(id: string, text: string) {
  return [{ role: "assistant", content: "Reading", tool_calls: [{ id, type: "function",
    function: { name: "readFile", arguments: JSON.stringify({ path: `${id}.txt` }) } }] },
  { role: "tool", tool_call_id: id, content: JSON.stringify({ success: true,
    output: JSON.stringify({ path: `${id}.txt`, text, byteCount: Buffer.byteLength(text), sha256: "a".repeat(64) }) }) }];
}
const controls = [{ role: "system", content: "Original instructions" }, { role: "user", content: "Newest request" }];

test("77a2 command projection preserves every non-output outcome field and exact call pairing", () => {
  const command = { status: "timedOut", output: "large output ".repeat(1000), exitCode: 7,
    truncated: true, timedOut: true, cancelled: false, launched: true, cleanupIncomplete: true,
    workspaceChanged: false, message: "Synthetic supervision status", externalEffect: "unknown" };
  const call = { role: "assistant", content: "Running", tool_calls: [{ id: "command", type: "function",
    function: { name: "runCommand", arguments: JSON.stringify({ command: "synthetic-command" }) } }] };
  const output = { role: "tool", tool_call_id: "command", content: JSON.stringify({ success: false, output: JSON.stringify(command) }) };
  const original = body([...controls, call, output]);
  const context = inspectOriginalContext(original, undefined, true);
  const projected = projectOriginalObservationPayloads(context, context.messages, 0);
  assert.deepEqual(projected.at(-2), call);
  assert.equal(projected.at(-1)?.tool_call_id, "command");
  const receipt = JSON.parse(String(projected.at(-1)?.content)).receipt;
  const { output: ignored, ...metadata } = command;
  assert.deepEqual(receipt.observationMetadata, { ...metadata, originalResultSuccess: false });
  assert.equal(receipt.outcome, "uncertain");
  assert.equal(JSON.stringify(context.messages), JSON.stringify(JSON.parse(original).messages));
});

test("77a2 scalar excerpts preserve Unicode and never replace unsupported result shapes", () => {
  const context = inspectOriginalContext(body([...controls, ...read("one", "🙂".repeat(5000))]));
  const projected = projectOriginalObservationPayloads(context, context.messages, 5);
  assert.equal(JSON.parse(String(projected.at(-1)?.content)).excerpt, "🙂");
  const malformed = JSON.parse(body([...controls, ...read("two", "large")])).messages;
  malformed.at(-1).content = "unstructured original result";
  const original = inspectOriginalContext(body(malformed));
  assert.deepEqual(projectOriginalObservationPayloads(original, original.messages, 0), original.messages);
});

test("77a2 no summary-fragment room uses labelled deterministic projection without fabricated charges", async () => {
  const small = { ...policy, capacityTokens: 1000, outputReserveTokens: 128 };
  const raw = body([...controls, ...read("old", "x".repeat(8000)), ...read("new", "latest")], small);
  const coordinator = new NativeContextCoordinator({ policy: small, signal: new AbortController().signal,
    allowObservationProjection: true, summarize: async () => { assert.fail("No summary body can fit"); } });
  try {
    const messages = await coordinator.prepare(raw, undefined);
    assert(accountSerializedProviderBody(JSON.stringify({ ...JSON.parse(raw), messages }), small).isAdmitted);
    assert.match(JSON.stringify(messages), /was not summarized/);
    assert.equal(coordinator.charges.length, 0);
  } finally { await coordinator.close(); }
});

test("77a2 oversized generated memory is reduced only for ordinary chat and final body still fits", async () => {
  const raw = body([...controls, ...read("old", "x".repeat(20000)), ...read("new", "latest")]);
  for (const allowed of [false, true]) {
    const coordinator = new NativeContextCoordinator({ policy, signal: new AbortController().signal,
      allowObservationProjection: allowed, summarize: async () => ({ text: "Large generated memory ".repeat(1000), finishReason: "stop" }) });
    try {
      if (!allowed) await assert.rejects(coordinator.prepare(raw, undefined), NativeContextError);
      else {
        const messages = await coordinator.prepare(raw, undefined);
        assert(accountSerializedProviderBody(JSON.stringify({ ...JSON.parse(raw), messages }), policy).isAdmitted);
        assert.match(JSON.stringify(messages), /was not summarized/);
      }
    } finally { await coordinator.close(); }
  }
});

test("77a2 historical source roles stay explicit; exact witness and untyped receipt text stay untouched", () => {
  const witness = "Historical critical tool states (fusion.tool-state): exact synthetic receipt";
  const receipt = "Historical native observations fusion.tool-history with original output";
  const history = [{ role: "user" as const, content: "Earlier user claim" },
    { role: "assistant" as const, content: "Earlier assistant claim" },
    { role: "assistant" as const, content: witness }, { role: "user" as const, content: receipt }];
  const original = [controls[0], history[0], { role: "assistant", content: history[1].content + witness }, history[3], controls[1]];
  const projection = historicalTextProjection(original, history, witness)!;
  assert.deepEqual(JSON.parse(projection.source), [
    { originalRole: "user", content: history[0].content }, { originalRole: "assistant", content: history[1].content },
  ]);
  const projected = projection.project(original, "Lossy claims, not execution evidence");
  assert(projected.some(message => message.role === "assistant" && message.content === witness));
  assert(projected.some(message => message.role === "user" && message.content === receipt));
  assert.deepEqual(projected.at(-1), controls[1]);
  assert.equal(historicalTextProjection([{ ...original[1], content: "Changed" }, ...original.slice(2)], history, witness), undefined);
});

test("77a2 fixed system/tools and mandatory receipt excess never blame the newest input", async () => {
  for (const fixed of ["system", "tools"]) {
    const raw = body([{ role: "system", content: fixed === "system" ? "x".repeat(20_000) : "Instructions" }, controls[1]],
      policy, fixed === "tools" ? [{ description: "x".repeat(20_000) }] : undefined);
    const coordinator = new NativeContextCoordinator({ policy, signal: new AbortController().signal,
      allowObservationProjection: true, newestUserInput: { prompt: "Newest request", attachmentCount: 0 },
      summarize: async () => { assert.fail("No compressible history"); } });
    try {
      await assert.rejects(coordinator.prepare(raw, undefined), (error: unknown) =>
        error instanceof NativeContextError && error.code === "context-exceeded");
    } finally { await coordinator.close(); }
  }
});

test("77a2 newest-only accounting includes vision and uses a trusted typed diagnostic", () => {
  assert.equal(newestUserContentExceedsBudget({ role: "user", content: "Small" }, policy, 4), false);
  assert.equal(newestUserContentExceedsBudget({ role: "user", content: "x".repeat(20_000) }, policy, 4), true);
  assert.equal(newestUserContentExceedsBudget({ role: "user", content: [
    { type: "image_url", image_url: { url: "data:image/png;base64,YQ==" } },
  ] }, policy, 4), true);
  assert.equal(nativeFailureDiagnostic(new NativeContextError("newest-input-too-large")).code, "provider-newest-input-too-large");
  assert.notEqual(nativeFailureDiagnostic({ code: "newest-input-too-large" }).code, "provider-newest-input-too-large");
});
