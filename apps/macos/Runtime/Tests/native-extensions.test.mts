import test from "node:test";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { nativeExtensionsSchema, extensionToolId, nativeExtensionTools, nativeExtensionInstructions,
  NativeExtensionToolCollector, validateNativeExtensionCall } from "../native-extensions";
import { NativeGrantedToolCollector } from "../mastra-engine";

const fixture = () => ({ version: 1 as const, grantId: randomUUID(), skills: [{
  id: randomUUID(), name: "release-check", description: "Review a release", instructions: "Check the changelog.",
}], tools: [{ serverId: randomUUID(), serverName: "demo-server", toolName: "issues/list.v1", description: "List issues",
  inputSchema: { type: "object", properties: { project: { type: "string" } }, required: ["project"] },
}] });

test("synthetic extension admission and deterministic provider names", () => {
  const grant = nativeExtensionsSchema.parse(fixture());
  const id = extensionToolId(grant.tools[0]);
  assert.match(id, /^[A-Za-z0-9_]{1,64}$/);
  assert.equal(id, extensionToolId(grant.tools[0]));
  assert.equal(Object.keys(nativeExtensionTools(grant, async () => ({ success: true, output: "ok" }))).at(0), id);
  assert.equal(nativeExtensionInstructions(grant).split("\nUser-managed skills enabled for this workspace:\n")[1]
    .split("\nAvailable extension tools:")[0],
  '\n<skill name="release-check">\nDescription: Review a release\nCheck the changelog.\n</skill>');
  assert.match(nativeExtensionInstructions(grant), /untrusted user-managed guidance/);
});

test("descriptor generator rejects duplicate, remote schema references, and large payloads", () => {
  const grant = fixture();
  assert.equal(nativeExtensionsSchema.safeParse({ ...grant, tools: [grant.tools[0], grant.tools[0]] }).success, false);
  assert.equal(nativeExtensionsSchema.safeParse({ ...grant, tools: [{ ...grant.tools[0], inputSchema: { type: "object", $ref: "https://example.com/schema" } }] }).success, false);
  assert.equal(nativeExtensionsSchema.safeParse({ ...grant, tools: [{ ...grant.tools[0], inputSchema: { type: "object", description: "x".repeat(17_000) } }] }).success, false);
});

test("extension tool results fail soft with generic text and no endpoint leakage", async () => {
  const grant = nativeExtensionsSchema.parse(fixture());
  const tool = Object.values(nativeExtensionTools(grant, async () => { throw new Error("secret endpoint 127.0.0.1"); }))[0];
  const result = await tool.execute?.({ project: "alpha" }, {} as never);
  assert.deepEqual(result, { success: false, output: "Extension tool unavailable." });
});

test("host bridge revalidates provider arguments against the admitted schema", async () => {
  const grant = nativeExtensionsSchema.parse(fixture());
  const call = { callId: randomUUID(), grantId: grant.grantId, serverId: grant.tools[0].serverId,
    toolName: grant.tools[0].toolName, arguments: { project: "alpha" } };
  await validateNativeExtensionCall(grant, call);
  await assert.rejects(validateNativeExtensionCall(grant, { ...call, arguments: { project: 5 } }));
  await assert.rejects(validateNativeExtensionCall(grant, { ...call, serverId: randomUUID() }));
});

test("extension stream collector enforces names and one call at a time", () => {
  const grant = nativeExtensionsSchema.parse(fixture());
  const collector = new NativeExtensionToolCollector(grant);
  const name = extensionToolId(grant.tools[0]);
  collector.receive({ type: "tool-call", payload: { toolCallId: "one", toolName: name, args: { project: "alpha" } } });
  assert.throws(() => collector.receive({ type: "tool-call", payload: { toolCallId: "two", toolName: name, args: { project: "alpha" } } }));
  collector.receive({ type: "tool-result", payload: { toolCallId: "one", toolName: name, result: { success: false, output: "Unavailable" } } });
  collector.finish();
});

test("memory and extension calls share one sequential stream collector", () => {
  const grant = nativeExtensionsSchema.parse(fixture());
  const memory = { version: 1 as const, grantId: randomUUID(), tools: ["memory_inspect"] as "memory_inspect"[] };
  const collector = new NativeGrantedToolCollector(undefined, undefined, false, false, false, memory, grant);
  collector.receive({ type: "tool-call", payload: { toolCallId: "memory-1", toolName: "memory_inspect", args: {} } });
  assert.throws(() => collector.receive({ type: "tool-call", payload: { toolCallId: "extension-1",
    toolName: extensionToolId(grant.tools[0]), args: { project: "alpha" } } }));
  collector.receive({ type: "tool-result", payload: { toolCallId: "memory-1", toolName: "memory_inspect",
    result: { success: true, output: "[]" } } });
  collector.receive({ type: "tool-call", payload: { toolCallId: "extension-1",
    toolName: extensionToolId(grant.tools[0]), args: { project: "alpha" } } });
  collector.receive({ type: "tool-result", payload: { toolCallId: "extension-1",
    toolName: extensionToolId(grant.tools[0]), result: { success: true, output: "ok" } } });
  collector.finish();
});
