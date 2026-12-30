import assert from "node:assert/strict";
import { test } from "node:test";
import type { ProcessLLMRequestArgs } from "@mastra/core/processors";
import { deduplicateNativeBrowserSnapshotText } from "../browser-snapshot-context";
import { NativeContextCoordinator } from "../../../../src/mastra/native-context-coordinator";
import type { NativeBrowser } from "../../../../src/mastra/tools/native-browser-tool-schema";

type Prompt = ProcessLLMRequestArgs["prompt"];
const grant: NativeBrowser = { version: 1, grantId: "87654321-4321-4321-4321-cba987654321",
  origin: "https://example.com", tools: ["browser_snapshot"] };
const documentId = "11111111-2222-3333-4444-555555555555";
const content = "Full page café 🚀. ".repeat(1000);
function snapshot(id: string, text: string, extra: Record<string, unknown> = {}): Prompt[number] {
  return { role: "tool", content: [{ type: "tool-result", toolCallId: id, toolName: "browser_snapshot",
    output: { type: "json", value: { success: true, output: JSON.stringify({ documentId,
      origin: grant.origin, url: `${grant.origin}/${id}`, title: id, text,
      controls: [{ ref: "br_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", role: "button", name: id, disabled: false, actions: ["click"] }], ...extra }) } } }] };
}
function body(prompt: Prompt, index: number): Record<string, unknown> {
  const message = prompt[index]; assert.equal(message.role, "tool");
  if (message.role !== "tool") throw new Error("wrong role");
  const output = message.content[0].output; assert.equal(output.type, "json");
  const result: unknown = JSON.parse((output.value as { output: string }).output);
  assert(result !== null && typeof result === "object" && !Array.isArray(result));
  return result as Record<string, unknown>;
}
function deepFreeze<T>(value: T): T {
  if (value && typeof value === "object") { Object.freeze(value); for (const item of Object.values(value)) deepFreeze(item); }
  return value;
}

test("repeated Unicode page text resolves directly to latest full observation without changing originals", () => {
  const prompt: Prompt = deepFreeze([
    { role: "system", content: "Keep project instructions." },
    { role: "user", content: [{ type: "text", text: "Compare the pages." }] },
    snapshot("first", content, { headings: [{ level: 1, text: "First title" }] }),
    snapshot("unique", "Entire other page.".repeat(100)),
    snapshot("middle", content, { headings: [{ level: 2, text: "Section title" }] }),
    snapshot("last", content, { headings: [{ level: 1, text: "Current title" }] }),
  ]);
  const before = JSON.stringify(prompt);
  const result = deduplicateNativeBrowserSnapshotText(prompt, grant);
  assert.equal(JSON.stringify(prompt), before);
  assert.equal(result[0], prompt[0]); assert.equal(result[1], prompt[1]);
  assert.equal(body(result, 5).text, content);
  assert.equal(body(result, 3).text, body(prompt, 3).text);
  for (const index of [2, 4]) {
    const original = body(prompt, index), repeated = body(result, index);
    assert.deepEqual(repeated.textReference, { kind: "identical-browser-snapshot-text", toolCallId: "last", utf8Bytes: Buffer.byteLength(content) });
    for (const key of ["documentId", "origin", "url", "title", "controls", "headings"]) assert.deepEqual(repeated[key], original[key]);
    assert.equal(body(result, 5).text, original.text);
  }
  assert(Buffer.byteLength(JSON.stringify(result)) < Buffer.byteLength(before) - Buffer.byteLength(content));
  assert.deepEqual(deduplicateNativeBrowserSnapshotText(result, grant), result, "already referenced output is unchanged");
});

test("differing final scalar, short observations, and nongranted snapshots are preserved", () => {
  for (const text of [content + "different", content.slice(0, -1) + "終", "short"]) {
    const prompt = [snapshot("a", content), snapshot("b", text)];
    assert.equal(deduplicateNativeBrowserSnapshotText(prompt, grant), prompt);
  }
  const prompt = [snapshot("a", content), snapshot("b", content)];
  assert.equal(deduplicateNativeBrowserSnapshotText(prompt, { ...grant, tools: ["browser_click"] }), prompt);
});

test("every growing prompt prefix retains a full direct target for every repeated observation", () => {
  const observations = [content, content, content + "changed", content, content + "changed", content];
  const all = observations.map((text, i) => snapshot(`snapshot-${i}`, text));
  for (let length = 1; length <= all.length; length++) {
    const original = all.slice(0, length);
    const result = deduplicateNativeBrowserSnapshotText(original, grant);
    for (let i = 0; i < length; i++) {
      const visible = body(result, i);
      if (!visible.textReference) {
        assert.equal(visible.text, observations[i]);
        continue;
      }
      const target = observations.slice(0, length).lastIndexOf(observations[i]);
      assert(target > i);
      assert(typeof visible.textReference === "object" && "toolCallId" in visible.textReference);
      assert.equal(visible.textReference.toolCallId, `snapshot-${target}`);
      assert.equal(body(result, target).text, observations[i]);
      assert.equal(body(result, target).textReference, undefined);
    }
    assert.deepEqual(original.map((_, i) => body(original, i).text), observations.slice(0, length));
  }
});

test("failure, malformed output, wrong-origin and duplicate result identities never become references", () => {
  const failure: Prompt[number] = { role: "tool", content: [{ type: "tool-result", toolCallId: "failed", toolName: "browser_snapshot",
    output: { type: "json", value: { success: false, output: content } } }] };
  for (const candidate of [failure, snapshot("bad", content, { documentId: "bad" }),
    snapshot("foreign", content, { origin: "https://other.example", url: "https://other.example/" }),
    snapshot("first", content)]) {
    const prompt = [snapshot("first", content), candidate];
    assert.equal(deduplicateNativeBrowserSnapshotText(prompt, grant), prompt);
  }
});

test("receipts, assistant tool calls and user data are not rewritten", () => {
  const between: Prompt = [
    { role: "assistant", content: [{ type: "tool-call", toolCallId: "action", toolName: "browser_scroll", input: { deltaY: 1200 } }] },
    { role: "tool", content: [{ type: "tool-result", toolCallId: "action", toolName: "browser_scroll", output: { type: "json", value: { success: true, output: content } } }] },
    { role: "user", content: [{ type: "text", text: content }] },
  ];
  const prompt = [snapshot("first", content), ...between, snapshot("last", content)];
  const result = deduplicateNativeBrowserSnapshotText(prompt, grant);
  assert.deepEqual(result.slice(1, 4), between);
  assert.deepEqual(body(result, 0).controls, body(prompt, 0).controls);
});

test("a deferred tab deduplicates large repeated snapshots on the page actually opened", () => {
  const site = { ...grant, origin: "https://browser.invalid" };
  const tab = { ...site, tabScoped: true } as const;
  const text = "Synthetic text for the same retained page. ".repeat(700);
  const opened = "https://example.com";
  const prompt = Array.from({ length: 10 }, (_, index) =>
    snapshot(`opened-${index}`, text, { origin: opened, url: `${opened}/sample` }));
  prompt.splice(5, 0, snapshot("other-site", text, { origin: "https://another.example", url: "https://another.example/" }));
  const result = deduplicateNativeBrowserSnapshotText(prompt, tab);
  assert.equal(body(result, 0).textReference && (body(result, 0).textReference as { toolCallId: string }).toolCallId, "opened-9");
  assert.equal(body(result, 5).text, text, "A different origin retains its own observation");
  assert.equal(body(result, 10).text, text);
  assert.equal(body(prompt, 0).text, text, "Saved observations remain exact");
  assert(Buffer.byteLength(JSON.stringify(prompt)) - Buffer.byteLength(JSON.stringify(result)) > 260_000);
  assert.equal(deduplicateNativeBrowserSnapshotText(prompt, site), prompt);
});

test("ordinary tab-scoped provider context keeps one copy of big snapshots from the opened origin", async context => {
  const text = "Synthetic text for the same retained page. ".repeat(700);
  const opened = "https://example.com";
  const messages = [
    { role: "system", content: "Use the current browser grant." },
    { role: "user", content: "Tell me the heading from the page." },
    ...Array.from({ length: 11 }, (_, index) => {
      const id = `observation-${index}`;
      return [
        { role: "assistant", content: "", tool_calls: [{ id, type: "function",
          function: { name: "browser_snapshot", arguments: "{}" } }] },
        { role: "tool", tool_call_id: id, content: JSON.stringify({ success: true,
          output: JSON.stringify({ documentId, origin: opened, url: `${opened}/sample`,
            title: "Sample page", text, controls: [] }) }) },
      ];
    }).flat(),
  ];
  const coordinator = new NativeContextCoordinator({
    policy: { version: 1, capacityTokens: 262_144, outputReserveTokens: 128,
      capacityProvenance: "manual", accountingPolicy: "estimated-openai-compatible-body-v1" },
    signal: AbortSignal.timeout(5_000),
    summarize: async () => { throw new Error("Repeated text can stay exact without a summary"); },
    browserOrigin: "https://browser.invalid",
    browserTabScoped: true,
    allowObservationProjection: true,
  });
  try {
    const before = JSON.stringify(messages);
    const prepared = await coordinator.prepare(JSON.stringify({ messages, max_tokens: 128 }), AbortSignal.timeout(5000));
    const after = JSON.stringify(prepared);
    assert.equal(prepared.length, messages.length);
    assert.equal((JSON.parse((prepared.at(-1) as { content: string }).content) as { output: string }).output.includes(text), true);
    const reduced = Buffer.byteLength(before) - Buffer.byteLength(after);
    context.diagnostic(`Eleven synthetic snapshots: ${Buffer.byteLength(before)} bytes before, ${Buffer.byteLength(after)} after`);
    assert(reduced > 280_000, `Only ${reduced} repeated provider-bound bytes were removed`);
  } finally { await coordinator.close(); }
});
