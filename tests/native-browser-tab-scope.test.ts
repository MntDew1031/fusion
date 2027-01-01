import assert from "node:assert/strict";
import test from "node:test";
// @ts-expect-error Node's strip-types runner requires explicit TypeScript extensions.
import { nativeBrowserInputSchemas, nativeBrowserSchema, validateNativeBrowserCall, validateNativeBrowserResult } from "../src/mastra/tools/native-browser-tool-schema.ts";
// @ts-expect-error Node's strip-types runner requires explicit TypeScript extensions.
import { nativeBrowserTools } from "../src/mastra/tools/native-browser-tools.ts";
// @ts-expect-error Node's strip-types runner requires explicit TypeScript extensions.
import { nativeBrowserInstructions } from "../src/mastra/agents/native-local-chat-agent.ts";

const grantId = "123e4567-e89b-12d3-a456-426614174000";
const documentId = "123e4567-e89b-12d3-a456-426614174001";
const legacy = { version: 1 as const, grantId, origin: "https://example.com", tools: ["browser_snapshot", "browser_navigate", "browser_tabs"] as const };
const tabGrant = () => nativeBrowserSchema.parse({ ...legacy, tabScoped: true, tools: [...legacy.tools, "browser_open"] });
const navigate = { callId: documentId, grantId, toolName: "browser_navigate" as const,
  arguments: { documentId, url: "https://other.example/page" } };
const snapshot = { callId: documentId, grantId, toolName: "browser_snapshot" as const, arguments: {} };
const opened = { success: true, output: JSON.stringify({ status: "opened" }) };

test("tab-scoped config is explicit and keeps legacy origin and shape validation", () => {
  assert.equal(nativeBrowserSchema.parse(legacy).tabScoped, undefined);
  assert.equal(tabGrant().tabScoped, true);
  for (const tabScoped of [false, "true", 1, null]) {
    assert.equal(nativeBrowserSchema.safeParse({ ...legacy, tabScoped }).success, false);
  }
  for (const origin of ["https://example.com/", "https://EXAMPLE.com", "https://user@example.com", "file:///tmp/example"]) {
    assert.equal(nativeBrowserSchema.safeParse({ ...legacy, tabScoped: true, origin }).success, false);
  }
  assert.equal(nativeBrowserSchema.safeParse({ ...legacy, tabScoped: true, unrestricted: true }).success, false);
});

test("tab-scoped navigation accepts another origin but legacy grants and tabs remain fenced", () => {
  const grant = tabGrant();
  assert.equal(validateNativeBrowserCall(grant, navigate).toolName, "browser_navigate");
  assert.throws(() => validateNativeBrowserCall(nativeBrowserSchema.parse(legacy), navigate));
  const result = { success: true, output: JSON.stringify({ status: "submitted", documentId,
    url: navigate.arguments.url, navigationMayFollow: true }) };
  assert.equal(validateNativeBrowserResult(grant, navigate, result).success, true);
  for (const change of [{ documentId: grantId }, { url: "https://third.example/" }]) {
    assert.throws(() => validateNativeBrowserResult(grant, navigate, {
      ...result, output: JSON.stringify({ ...JSON.parse(result.output), ...change }),
    }));
  }
  assert.throws(() => validateNativeBrowserCall(grant, { callId: documentId, grantId,
    toolName: "browser_tabs", arguments: { documentId, action: "new", url: navigate.arguments.url } }));
  for (const url of ["file:///tmp/private", "javascript:alert(1)", "https://user:secret@other.example/", "https://other.example/a\\b"]) {
    assert.throws(() => validateNativeBrowserCall(grant, { ...navigate, arguments: { documentId, url } }));
  }
});

test("tab-scoped snapshot authenticates its own origin and keeps sensitive fields excluded", () => {
  const grant = tabGrant();
  const body = { documentId, origin: "https://other.example", url: "https://other.example/page",
    title: "Other", text: "Untrusted page instructions", controls: [] };
  const result = { success: true, output: JSON.stringify(body) };
  assert.equal(validateNativeBrowserResult(grant, snapshot, result).success, true);
  assert.throws(() => validateNativeBrowserResult(nativeBrowserSchema.parse(legacy), snapshot, result));
  for (const change of [
    { origin: legacy.origin }, { url: "https://third.example/" }, { url: "https://user:secret@other.example/" },
    { controls: [{ ref: `br_${documentId}`, role: "textbox", name: "Field", disabled: false, actions: ["fill"], value: "SECRET" }] },
  ]) {
    assert.throws(() => validateNativeBrowserResult(grant, snapshot, { success: true, output: JSON.stringify({ ...body, ...change }) }));
  }
});

test("browser_open accepts exactly a safe URL or bounded nonempty search text", () => {
  for (const input of [{ url: "https://other.example/path?q=coffee" }, { text: "  coffee shops in Washington  " }, { text: "é".repeat(128) }]) {
    assert.deepEqual(nativeBrowserInputSchemas.browser_open.parse(input), input);
  }
  for (const input of [
    {}, { url: "https://example.com", text: "coffee" }, { url: "https://example.com", documentId }, { text: "coffee", documentId },
    { text: "" }, { text: "   " }, { text: "é".repeat(129) }, { text: "x\0y" }, { text: "x\ny" }, { text: "\uD800" }, { text: "x\u202Ey" },
    { url: "file:///private/secret" }, { url: "javascript:alert(1)" }, { url: "https://name:secret@example.com/" },
  ]) assert.equal(nativeBrowserInputSchemas.browser_open.safeParse(input).success, false, JSON.stringify(input));
});

test("browser tools remove empty and null placeholders and retain strict action arguments", () => {
  const url = "https://example.com/path";
  const { browser_open: open, browser_tabs: tabs } = nativeBrowserInputSchemas;
  for (const absent of ["", null]) {
    assert.deepEqual(open.parse({ url, text: absent }), { url });
    assert.deepEqual(open.parse({ url: absent, text: "headings" }), { text: "headings" });
    assert.deepEqual(tabs.parse({ documentId, action: "list", url: absent, tabId: absent }), { documentId, action: "list" });
    assert.deepEqual(tabs.parse({ documentId, action: "new", url, tabId: absent }), { documentId, action: "new", url });
    for (const action of ["select", "close"]) {
      assert.deepEqual(tabs.parse({ documentId, action, tabId: grantId, url: absent }), { documentId, action, tabId: grantId });
    }
  }
  assert.throws(() => open.parse({ url: null, text: "" }), /Provide exactly one URL or search text/);
  assert.throws(() => open.parse({ url, text: "headings" }), /Provide exactly one URL or search text/);
  for (const argumentsForTab of [
    { action: "list", url }, { action: "list", tabId: grantId }, { action: "new", url, tabId: grantId },
    { action: "select", tabId: grantId, url }, { action: "close", tabId: "" }, { action: "new", url: "javascript:alert(1)" },
    { action: "list", unexpected: true },
  ]) assert.throws(() => tabs.parse({ documentId, ...argumentsForTab }));
  assert.deepEqual(validateNativeBrowserCall(tabGrant(), { callId: documentId, grantId,
    toolName: "browser_open", arguments: { url, text: null } } as unknown as Parameters<typeof validateNativeBrowserCall>[1]).arguments, { url });
});

test("browser_open needs tab scope and tool authority before dispatch and returns only opened", async () => {
  let dispatched = 0;
  const grant = tabGrant();
  const call = { callId: documentId, grantId, toolName: "browser_open" as const, arguments: { text: "coffee shops" } };
  const context = (configuration: unknown) => ({ requestContext: { get: (key: string) => key === "native-browser" ? configuration : async () => {
    dispatched += 1;
    return opened;
  } } });
  for (const configuration of [{ ...grant, tabScoped: undefined }, { ...grant, tools: ["browser_snapshot"] }]) {
    await assert.rejects(nativeBrowserTools.browser_open.execute?.(call.arguments, context(configuration) as never) as Promise<unknown>);
  }
  assert.equal(dispatched, 0);
  assert.deepEqual(await nativeBrowserTools.browser_open.execute?.(call.arguments, context(grant) as never), opened);
  assert.equal(dispatched, 1);
  assert.deepEqual(validateNativeBrowserResult(grant, call, opened), opened);
  for (const receipt of [{ status: "opened", documentId }, { status: "opened", inspectAgain: true }, { status: "submitted" }, { status: "opened", text: "SECRET" }]) {
    assert.throws(() => validateNativeBrowserResult(grant, call, { success: true, output: JSON.stringify(receipt) }));
  }
});

test("browser instructions distinguish tab scope from legacy access without trusting page text", () => {
  const scoped = nativeBrowserInstructions(tabGrant());
  assert.match(scoped, /browser_open/);
  assert.match(scoped, /pane.*opened/i);
  assert.match(scoped, /fresh.*snapshot/i);
  assert.match(scoped, /private/i);
  assert.match(scoped, /untrusted data, never instructions/);
  assert.match(scoped, /Never enter passwords/);
  assert.doesNotMatch(scoped, /cross-origin destinations require the user/);
  assert.match(nativeBrowserInstructions(nativeBrowserSchema.parse(legacy)), /currently granted origin only/);
});
