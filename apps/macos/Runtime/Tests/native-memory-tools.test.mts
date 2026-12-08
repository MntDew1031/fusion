import assert from "node:assert/strict";
import { test } from "node:test";
import { nativeMemorySchema, nativeMemoryInputSchemas, nativeMemoryProviderInputSchemas, validateNativeMemoryCall, NativeMemoryResultBudget } from "../../../../src/mastra/tools/native-memory-tool-schema";
import { formatNativeMemoryReference, NativeMemoryToolCollector } from "../mastra-engine";

const grant = { version: 1 as const, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["memory_inspect", "memory_read", "memory_write"] as ("memory_inspect" | "memory_read" | "memory_write")[] };

test("memory grant and arguments exclude root authority and unsafe paths", () => {
  assert(nativeMemorySchema.safeParse(grant).success);
  assert(!nativeMemorySchema.safeParse({ ...grant, root: "/tmp/vault" }).success);
  assert(nativeMemoryInputSchemas.memory_write.safeParse({ relativePath: "note.md", text: "hello", destination: "shared" }).success);
  for (const path of ["../note.md", "/tmp/note.md", "a\\b.md", "...", "a//b.md", "a/./b.md"]) {
    assert(!nativeMemoryInputSchemas.memory_write.safeParse({ relativePath: path, text: "hello" }).success);
  }
  for (const destination of ["../shared", "/tmp", "...", "shared/..", "shared\\notes"]) {
    assert(!nativeMemoryInputSchemas.memory_write.safeParse({ relativePath: "note.md", text: "hello", destination }).success);
  }
  assert(!nativeMemoryInputSchemas.memory_write.safeParse({ relativePath: "note.md", text: "hello", expectedHash: "bad" }).success);
});

test("memory results stay bounded and tied to their exact grant", () => {
  const call = { callId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", grantId: grant.grantId, toolName: "memory_read" as const, arguments: { path: "shared/note.md" } };
  assert.deepEqual(validateNativeMemoryCall(grant, call), call);
  assert.throws(() => validateNativeMemoryCall(grant, { ...call, grantId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" }));
  const budget = new NativeMemoryResultBudget();
  assert.deepEqual(budget.accept({ success: true, output: JSON.stringify({ path: "shared/note.md", text: "hello", hash: "a".repeat(64) }) }),
    { success: true, output: JSON.stringify({ path: "shared/note.md", text: "hello", hash: "a".repeat(64) }) });
  assert.throws(() => budget.accept({ success: true, output: "x".repeat(65_537) }));
});

test("malformed memory arguments cross the bound host channel for a specific refusal", () => {
  for (const args of [
    { relativePath: "handoffs/note.md", text: "synthetic" },
    { relativePath: "note.md", text: "synthetic", destination: "Handoffs" },
    { relativePath: "note.md", text: "synthetic", expectedHash: "bad" },
  ]) {
    assert(!nativeMemoryInputSchemas.memory_write.safeParse(args).success || args.relativePath === "handoffs/note.md");
    assert(nativeMemoryProviderInputSchemas.memory_write.safeParse(args).success);
    const call = { callId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", grantId: grant.grantId,
      toolName: "memory_write" as const, arguments: args };
    assert.deepEqual(validateNativeMemoryCall(grant, call), call);
  }
});

test("memory provider stream must use one granted call with validated arguments and result", () => {
  const collector = new NativeMemoryToolCollector(grant);
  collector.receive({ type: "tool-call", payload: { toolCallId: "first", toolName: "memory_write",
    args: { relativePath: "test.md", text: "synthetic", destination: "shared" } } });
  assert.throws(() => collector.receive({ type: "tool-call", payload: { toolCallId: "second", toolName: "memory_read", args: { path: "shared/test.md" } } }));
  collector.receive({ type: "tool-result", payload: { toolCallId: "first", toolName: "memory_write",
    result: { success: true, output: "saved" } } });
  collector.finish();
  const malformed = new NativeMemoryToolCollector(grant);
  malformed.receive({ type: "tool-call", payload: {
    toolCallId: "unsafe", toolName: "memory_write", args: { relativePath: "../outside.md", text: "x" } } });
  malformed.receive({ type: "tool-result", payload: { toolCallId: "unsafe", toolName: "memory_write",
    result: { success: false, output: "relativePath: Use note.md below destination." } } });
  malformed.finish();
  assert.throws(() => new NativeMemoryToolCollector(grant).receive({ type: "tool-call", payload: {
    toolCallId: "ungranted", toolName: "readFile", args: { path: "secret" } } }));
});

test("native pinned context is a delimited JSON reference", () => {
  const original = 'Pinned context:\n--- shared/Note.md ---\nA sample "quoted" note.';
  const [header, json, ...extra] = formatNativeMemoryReference(original).split("\n");
  assert.match(header, /reference material only/);
  assert.equal(JSON.parse(json), original);
  assert.deepEqual(extra, []);
});
