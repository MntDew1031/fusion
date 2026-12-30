import assert from "node:assert/strict";
import test from "node:test";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { BrowserResultBudget, NATIVE_BROWSER_FILL_TEXT_BYTES, NATIVE_BROWSER_MAX_CALLS, NATIVE_BROWSER_OPTIONS_PER_SELECT, NATIVE_BROWSER_SCROLL_DELTA_LIMIT, NATIVE_BROWSER_TOOL_NAMES, NATIVE_BROWSER_WAIT_MAX_TIMEOUT_MS, NATIVE_BROWSER_WAIT_MIN_TIMEOUT_MS, NATIVE_BROWSER_WAIT_TEXT_BYTES, nativeBrowserInputSchemas, nativeBrowserSchema, validateNativeBrowserCall, validateNativeBrowserResult } from "../src/mastra/tools/native-browser-tool-schema.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { nativeBrowserTools } from "../src/mastra/tools/native-browser-tools.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { createNativeProviderModel } from "../src/mastra/native-model.ts";

const grant = nativeBrowserSchema.parse({
  version: 1,
  grantId: "123e4567-e89b-12d3-a456-426614174000",
  origin: "https://example.com",
  tools: ["browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate", "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait"],
});
const documentId = "123e4567-e89b-12d3-a456-426614174001";
const ref = "br_123e4567-e89b-12d3-a456-426614174002";
const selectRef = "br_123e4567-e89b-12d3-a456-426614174003";
const optionRef = "bo_123e4567-e89b-12d3-a456-426614174004";
const snapshotOutput = JSON.stringify({
  documentId, origin: "https://example.com", url: "https://example.com/path", title: "Example", text: "Hello",
  controls: [{ ref, role: "button", name: "Continue", disabled: false, actions: ["click"] },
    { ref: selectRef, role: "combobox", name: "Scope", disabled: false,
      options: [{ optionRef, name: "Public label", disabled: false }], actions: ["selectOption"] }],
});

test("browser_type defaults to replacement and documents explicit append", () => {
  assert.equal(nativeBrowserInputSchemas.browser_type.parse({ documentId, ref, text: "same" }).mode, "replace");
  assert.equal(nativeBrowserInputSchemas.browser_type.parse({ documentId, ref, text: "same", mode: "append" }).mode, "append");
  assert.equal(nativeBrowserInputSchemas.browser_type.safeParse({ documentId, ref, text: "same", mode: "guess" }).success, false);
  assert.match(nativeBrowserTools.browser_type.description ?? "", /replace/i);
  assert.match(nativeBrowserTools.browser_type.description ?? "", /append/i);
});

test("browser grant accepts only canonical origins and strict inputs", () => {
  assert.equal(nativeBrowserSchema.safeParse({ ...grant, origin: "https://EXAMPLE.com" }).success, false);
  assert.equal(nativeBrowserSchema.safeParse({ ...grant, origin: "https://example.com/" }).success, false);
  assert.equal(nativeBrowserSchema.safeParse({ ...grant, origin: "https://example.com:443" }).success, false);
  assert.equal(nativeBrowserSchema.safeParse({ ...grant, origin: "https://user@example.com" }).success, false);
  assert.equal(nativeBrowserInputSchemas.browser_snapshot.safeParse({ selector: "body" }).success, false);
  assert.equal(nativeBrowserInputSchemas.browser_click.safeParse({ documentId, ref: "#submit" }).success, false);
  assert(nativeBrowserInputSchemas.browser_fill.safeParse({ documentId, ref, text: "Unicode 🌵\nsecond line" }).success);
  assert(nativeBrowserInputSchemas.browser_fill.safeParse({ documentId, ref, text: "x".repeat(NATIVE_BROWSER_FILL_TEXT_BYTES) }).success);
  assert.equal(nativeBrowserInputSchemas.browser_fill.safeParse({ documentId, ref, text: "x".repeat(NATIVE_BROWSER_FILL_TEXT_BYTES + 1) }).success, false);
  assert.equal(nativeBrowserInputSchemas.browser_fill.safeParse({ documentId, ref, text: "nul\0value" }).success, false);
  assert.equal(nativeBrowserInputSchemas.browser_fill.safeParse({ documentId, ref, text: "\uD800" }).success, false);
  assert(nativeBrowserInputSchemas.browser_select_option.safeParse({ documentId, ref: selectRef, optionRef }).success);
  assert.equal(nativeBrowserInputSchemas.browser_select_option.safeParse({ documentId, ref: selectRef, optionRef: ref }).success, false);
  assert.equal(nativeBrowserInputSchemas.browser_select_option.safeParse({ documentId, ref: selectRef, optionRef: "bo_not-a-uuid" }).success, false);
  assert.equal(nativeBrowserInputSchemas.browser_select_option.safeParse({ documentId, ref: selectRef, optionRef, text: "confused" }).success, false);
  assert(nativeBrowserInputSchemas.browser_navigate.safeParse({ documentId, url: "https://example.com/search?q=cactus#results" }).success);
  for (const url of ["/relative", "ftp://example.com/", "https://user@example.com/", "https://example.com/a b", "https://example.com/a\\b", `https://example.com/${"x".repeat(4096)}`]) {
    assert.equal(nativeBrowserInputSchemas.browser_navigate.safeParse({ documentId, url }).success, false, url);
  }
  assert.equal(nativeBrowserInputSchemas.browser_navigate.safeParse({ documentId, url: "https://other.example/" }).success, true,
    "the input schema validates URL shape; the grant check rejects a foreign origin before dispatch");
  assert(nativeBrowserInputSchemas.browser_scroll.safeParse({ documentId, deltaX: -NATIVE_BROWSER_SCROLL_DELTA_LIMIT, deltaY: NATIVE_BROWSER_SCROLL_DELTA_LIMIT }).success);
  for (const input of [
    { documentId, deltaX: 0, deltaY: 0 },
    { documentId, deltaX: 0.5, deltaY: 1 },
    { documentId, deltaX: NATIVE_BROWSER_SCROLL_DELTA_LIMIT + 1, deltaY: 0 },
    { documentId, deltaX: 0, deltaY: 1, ref },
  ]) assert.equal(nativeBrowserInputSchemas.browser_scroll.safeParse(input).success, false);
  assert(nativeBrowserInputSchemas.browser_navigate_back.safeParse({ documentId }).success);
  assert.equal(nativeBrowserInputSchemas.browser_navigate_back.safeParse({ documentId, url: "https://example.com/" }).success, false);
  assert(nativeBrowserInputSchemas.browser_navigate_forward.safeParse({ documentId }).success);
  assert.equal(nativeBrowserInputSchemas.browser_navigate_forward.safeParse({ documentId, ref }).success, false);
  assert(nativeBrowserInputSchemas.browser_reload.safeParse({ documentId }).success);
  assert.equal(nativeBrowserInputSchemas.browser_reload.safeParse({ documentId, url: "https://example.com/" }).success, false);
  assert(nativeBrowserInputSchemas.browser_wait.safeParse({ documentId, text: "Build complete", timeoutMs: NATIVE_BROWSER_WAIT_MIN_TIMEOUT_MS }).success);
  assert(nativeBrowserInputSchemas.browser_wait.safeParse({ documentId, text: "é".repeat(NATIVE_BROWSER_WAIT_TEXT_BYTES / 2), timeoutMs: NATIVE_BROWSER_WAIT_MAX_TIMEOUT_MS }).success);
  for (const input of [
    { documentId, text: "", timeoutMs: 1000 },
    { documentId, text: "x".repeat(NATIVE_BROWSER_WAIT_TEXT_BYTES + 1), timeoutMs: 1000 },
    { documentId, text: "ready\0now", timeoutMs: 1000 },
    { documentId, text: "ready", timeoutMs: NATIVE_BROWSER_WAIT_MIN_TIMEOUT_MS - 1 },
    { documentId, text: "ready", timeoutMs: NATIVE_BROWSER_WAIT_MAX_TIMEOUT_MS + 1 },
    { documentId, text: "ready", timeoutMs: 1000, selector: "#status" },
    { documentId, text: "ready", timeoutMs: 1000, url: "https://example.com/" },
  ]) assert.equal(nativeBrowserInputSchemas.browser_wait.safeParse(input).success, false);
});

test("native snapshots validate optional bounded visible heading levels", () => {
  const call = { callId: documentId, grantId: grant.grantId, toolName: "browser_snapshot" as const, arguments: {} };
  const valid = JSON.parse(snapshotOutput);
  const result = (headings: unknown) => ({
    success: true,
    output: JSON.stringify({ ...valid, headings }),
  });
  assert.equal(validateNativeBrowserResult(grant, call, result([
    { level: 2, text: "Earlier section" },
    { level: 1, text: "Visible page heading" },
    { level: 6, text: "é".repeat(128) },
  ])).success, true);
  assert.equal(validateNativeBrowserResult(grant, call, { success: true, output: snapshotOutput }).success, true);
  for (const headings of [
    [{ level: 0, text: "Out of range" }],
    [{ level: 7, text: "Out of range" }],
    [{ level: 1.5, text: "Fractional level" }],
    [{ level: 1, text: "é".repeat(129) }],
    [{ level: 1, text: "Heading", ref }],
    Array.from({ length: 65 }, () => ({ level: 2, text: "Heading" })),
  ]) {
    assert.throws(() => validateNativeBrowserResult(grant, call, result(headings)));
  }
});

test("snapshot and click receipts are bound to the grant and supplied control", () => {
  const snapshotCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_snapshot" as const, arguments: {} };
  assert.equal(validateNativeBrowserResult(grant, snapshotCall, { success: true, output: snapshotOutput }).success, true);
  assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput), origin: "https://evil.example" }) }));
  assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput), controls: [{ ref, role: "link", name: "Unsafe", disabled: false, href: "javascript:alert(1)", actions: [] }] }) }));
  assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput), controls: [{ ref, role: "button", name: "A", disabled: false, actions: ["click"] }, { ref, role: "link", name: "B", disabled: false, actions: [] }] }) }));
  for (const actions of [["click", "click"], ["activate"], ["click", "fill", "selectOption", "click"]]) {
    assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput),
      controls: [{ ref, role: "button", name: "Bad actions", disabled: false, actions }] }) }));
  }
  assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput),
    controls: [{ ref, role: "button", name: "Disabled", disabled: true, actions: ["click"] }] }) }));
  assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput),
    controls: [{ ref: selectRef, role: "combobox", name: "No options", disabled: false, actions: ["selectOption"] }] }) }));
  const options = Array.from({ length: NATIVE_BROWSER_OPTIONS_PER_SELECT + 1 }, (_, index) =>
    ({ optionRef: `bo_${index.toString(16).padStart(8, "0")}-e89b-12d3-a456-426614174004`, name: `Option ${index}`, disabled: false }));
  assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput),
    controls: [{ ref: selectRef, role: "combobox", name: "Partial", disabled: false, options, actions: ["selectOption"] }] }) }));
  assert.throws(() => validateNativeBrowserResult(grant, snapshotCall, { success: true, output: JSON.stringify({ ...JSON.parse(snapshotOutput),
    controls: [{ ref: selectRef, role: "combobox", name: "Leaky", disabled: false,
      options: [{ optionRef, name: "Public", disabled: false, value: "RAW", selected: true }], actions: ["selectOption"] }] }) }));
  const clickCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_click" as const, arguments: { documentId, ref } };
  assert.equal(validateNativeBrowserResult(grant, clickCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref, navigationMayFollow: true }) }).success, true);
  assert.throws(() => validateNativeBrowserResult(grant, clickCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref: "br_123e4567-e89b-12d3-a456-426614174003", navigationMayFollow: true }) }));
  assert.throws(() => validateNativeBrowserResult(grant, { ...snapshotCall, grantId: "123e4567-e89b-12d3-a456-426614174099" }, { success: false, output: "declined" }));
  assert.throws(() => validateNativeBrowserResult({ ...grant, origin: "https://example.com/" } as never, snapshotCall, { success: false, output: "declined" }));
  assert.throws(() => validateNativeBrowserResult({ ...grant, tools: ["browser_snapshot"] }, clickCall, { success: false, output: "declined" }));

  const fillCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_fill" as const, arguments: { documentId, ref, text: "new value" } };
  assert.equal(validateNativeBrowserResult(grant, fillCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref, navigationMayFollow: true }) }).success, true);
  assert.throws(() => validateNativeBrowserResult(grant, fillCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref, navigationMayFollow: true, value: "new value" }) }));
  assert.throws(() => validateNativeBrowserResult(grant, fillCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref, navigationMayFollow: false }) }));

  const selectCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_select_option" as const, arguments: { documentId, ref: selectRef, optionRef } };
  assert.equal(validateNativeBrowserResult(grant, selectCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref: selectRef, navigationMayFollow: true }) }).success, true);
  assert.throws(() => validateNativeBrowserResult(grant, selectCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref: selectRef, navigationMayFollow: true, optionRef }) }));
  assert.throws(() => validateNativeBrowserResult(grant, selectCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, ref: `br_${grant.grantId}`, navigationMayFollow: true }) }));

  const url = "https://example.com/results?q=cactus";
  const navigateCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_navigate" as const, arguments: { documentId, url } };
  assert.equal(validateNativeBrowserCall(grant, navigateCall).toolName, "browser_navigate");
  assert.equal(validateNativeBrowserResult(grant, navigateCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, url, navigationMayFollow: true }) }).success, true);
  assert.throws(() => validateNativeBrowserResult(grant, navigateCall, { success: true, output: JSON.stringify({ status: "submitted", documentId, url: "https://example.com/other", navigationMayFollow: true }) }));
  assert.throws(() => validateNativeBrowserCall(grant, { ...navigateCall, arguments: { documentId, url: "https://other.example/" } }));

  const actionReceipt = { success: true, output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }) };
  const scrollCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_scroll" as const,
    arguments: { documentId, deltaX: -40, deltaY: 720 } };
  const backCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_navigate_back" as const,
    arguments: { documentId } };
  const forwardCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_navigate_forward" as const,
    arguments: { documentId } };
  const reloadCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_reload" as const,
    arguments: { documentId } };
  assert.equal(validateNativeBrowserResult(grant, scrollCall, actionReceipt).success, true);
  assert.equal(validateNativeBrowserResult(grant, backCall, actionReceipt).success, true);
  assert.equal(validateNativeBrowserResult(grant, forwardCall, actionReceipt).success, true);
  assert.equal(validateNativeBrowserResult(grant, reloadCall, actionReceipt).success, true);
  for (const call of [scrollCall, backCall, forwardCall, reloadCall]) {
    assert.throws(() => validateNativeBrowserResult(grant, call, { success: true,
      output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true, url }) }));
    assert.throws(() => validateNativeBrowserResult(grant, call, { success: true,
      output: JSON.stringify({ status: "submitted", documentId: grant.grantId, inspectAgain: true }) }));
  }
  const waitCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_wait" as const,
    arguments: { documentId, text: "Build complete", timeoutMs: 1000 } };
  for (const status of ["matched", "timedOut"] as const) {
    assert.equal(validateNativeBrowserResult(grant, waitCall, { success: true,
      output: JSON.stringify({ status, documentId, inspectAgain: true }) }).success, true);
  }
  assert.throws(() => validateNativeBrowserResult(grant, waitCall, { success: true,
    output: JSON.stringify({ status: "matched", documentId: grant.grantId, inspectAgain: true }) }));
  assert.throws(() => validateNativeBrowserResult(grant, waitCall, { success: true,
    output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }) }));
  assert.throws(() => validateNativeBrowserResult(grant, waitCall, { success: true,
    output: JSON.stringify({ status: "matched", documentId, inspectAgain: true, text: "Build complete" }) }));
});

test("budget counts failures and native tools require a matching per-run callback", async () => {
  const budget = new BrowserResultBudget();
  const failedCall = { callId: documentId, grantId: grant.grantId, toolName: "browser_snapshot" as const, arguments: {} };
  assert.throws(() => budget.accept(grant, failedCall, { success: false, output: "declined" }));
  for (let index = 0; index < NATIVE_BROWSER_MAX_CALLS; index += 1) budget.reserveCall();
  for (let index = 0; index < NATIVE_BROWSER_MAX_CALLS; index += 1) budget.accept(grant, failedCall, { success: false, output: "declined" });
  assert.throws(() => budget.reserveCall());

  let receivedCall: unknown;
  const result = await nativeBrowserTools.browser_snapshot.execute?.({}, {
    requestContext: { get: (key: string) => key === "native-browser" ? grant : async (call: unknown) => {
      receivedCall = call;
      return { success: true, output: snapshotOutput };
    } },
    abortSignal: new AbortController().signal,
  } as never);
  assert.deepEqual(result, { success: true, output: snapshotOutput });
  assert.deepEqual((receivedCall as { grantId: string; toolName: string; arguments: unknown }).grantId, grant.grantId);
  assert.equal((receivedCall as { grantId: string; toolName: string; arguments: unknown }).toolName, "browser_snapshot");
  assert.deepEqual((receivedCall as { grantId: string; toolName: string; arguments: unknown }).arguments, {});

  const waitInput = { documentId, text: "Build complete", timeoutMs: 1000 };
  const waitResult = await nativeBrowserTools.browser_wait.execute?.(waitInput, {
    requestContext: { get: (key: string) => key === "native-browser" ? grant : async (call: unknown) => {
      receivedCall = call;
      return { success: true, output: JSON.stringify({ status: "matched", documentId, inspectAgain: true }) };
    } },
    abortSignal: new AbortController().signal,
  } as never);
  assert.deepEqual(waitResult, { success: true,
    output: JSON.stringify({ status: "matched", documentId, inspectAgain: true }) });
  assert.equal((receivedCall as { toolName: string }).toolName, "browser_wait");
  assert.deepEqual((receivedCall as { arguments: unknown }).arguments, waitInput);

  let navigationDispatched = false;
  await assert.rejects(nativeBrowserTools.browser_navigate.execute?.({ documentId, url: "https://other.example/" }, {
    requestContext: { get: (key: string) => key === "native-browser" ? grant : async () => {
      navigationDispatched = true;
      return { success: false, output: "should not run" };
    } },
    abortSignal: new AbortController().signal,
  } as never) as Promise<unknown>, /outside the granted origin/);
  assert.equal(navigationDispatched, false);
});

test("all governed browser operations have individual strict tools", () => {
  const webNames = ["snapshot", "click", "drag", "fill_form", "find", "handle_dialog", "hover", "mouse_wheel", "navigate", "navigate_back", "press_key", "resize", "select_option", "tabs", "take_screenshot", "type", "wait_for"];
  assert.equal(NATIVE_BROWSER_MAX_CALLS, 48);
  assert.equal(NATIVE_BROWSER_TOOL_NAMES.length, 24);
  assert.deepEqual(Object.keys(nativeBrowserTools).sort(), [...NATIVE_BROWSER_TOOL_NAMES].sort());
  for (const name of webNames) assert(NATIVE_BROWSER_TOOL_NAMES.includes(`browser_${name}` as never), name);
  for (const name of ["browser_fill", "browser_scroll", "browser_navigate_forward", "browser_reload", "browser_wait"]) assert(NATIVE_BROWSER_TOOL_NAMES.includes(name as never));
});

test("new inputs preserve bounded semantic arguments without selectors or scripts", () => {
  const okay = (name: keyof typeof nativeBrowserInputSchemas, input: object) =>
    assert(nativeBrowserInputSchemas[name].safeParse(input).success, name);
  const bad = (name: keyof typeof nativeBrowserInputSchemas, input: object) =>
    assert.equal(nativeBrowserInputSchemas[name].safeParse(input).success, false, name);
  okay("browser_drag", { documentId, ref, targetRef: selectRef });
  bad("browser_drag", { documentId, ref, targetRef: "#target" });
  okay("browser_fill_form", { documentId, fields: [{ ref, text: "one" }, { ref: selectRef, text: "two" }] });
  bad("browser_fill_form", { documentId, fields: [] });
  bad("browser_fill_form", { documentId, fields: [{ ref, text: "one" }, { ref, text: "two" }] });
  bad("browser_fill_form", { documentId, fields: [{ ref, text: "x".repeat(8193) }] });
  bad("browser_fill_form", { documentId, fields: [{ ref, text: "x\0" }] });
  bad("browser_fill_form", { documentId, fields: Array.from({ length: 17 }, (_, i) => ({ ref: `br_${i.toString(16).padStart(8, "0")}-e89b-12d3-a456-426614174004`, text: "x" })) });
  bad("browser_fill_form", { documentId, fields: [{ ref, text: "x".repeat(8192) }, { ref: selectRef, text: "x".repeat(8192) }, { ref: "br_123e4567-e89b-12d3-a456-426614174005", text: "x".repeat(8192) }, { ref: "br_123e4567-e89b-12d3-a456-426614174006", text: "x".repeat(8192) }, { ref: "br_123e4567-e89b-12d3-a456-426614174007", text: "x" }] });
  okay("browser_find", { documentId, text: "Example" });
  bad("browser_find", { documentId, text: "x".repeat(257) });
  okay("browser_hover", { documentId, ref });
  okay("browser_mouse_wheel", { documentId, deltaX: 0, deltaY: 20 });
  bad("browser_mouse_wheel", { documentId, deltaX: 0, deltaY: 0 });
  okay("browser_press_key", { documentId, ref, key: "Enter" });
  bad("browser_press_key", { documentId, key: "Enter" });
  bad("browser_press_key", { documentId, ref, key: "Meta+A" });
  okay("browser_resize", { documentId, width: 240, height: 160 });
  bad("browser_resize", { documentId, width: 239, height: 160 });
  bad("browser_resize", { documentId, width: 1921, height: 160 });
  okay("browser_tabs", { documentId, action: "list" });
  okay("browser_tabs", { documentId, action: "new", url: "https://example.com/next" });
  okay("browser_tabs", { documentId, action: "select", tabId: documentId });
  bad("browser_tabs", { documentId, action: "list", tabId: documentId });
  bad("browser_tabs", { documentId, action: "new", tabId: documentId });
  bad("browser_tabs", { documentId, action: "close" });
  okay("browser_handle_dialog", { documentId, dialogId: documentId, accept: false });
  bad("browser_handle_dialog", { documentId, dialogId: documentId, accept: true, text: "x".repeat(8193) });
  okay("browser_type", { documentId, ref, text: "abc" });
  okay("browser_type", { documentId, ref, text: "abc", submit: true });
  bad("browser_type", { documentId, ref, text: "abc", submit: "yes" });
  okay("browser_wait_for", { documentId, text: "ready", timeoutMs: 1000 });
  okay("browser_take_screenshot", { documentId });
  bad("browser_take_screenshot", { documentId, selector: "body" });
});

const screenshotReceipt = {
  mimeType: "image/jpeg", documentId, width: 240, height: 160,
  sha256: "a".repeat(64), capturedAtMilliseconds: 1_799_999_999_999,
};

test("screenshot model output reports metadata only after receipt validation", () => {
  const screenshotGrant = { ...grant, tools: [...grant.tools, "browser_take_screenshot" as const] };
  const call = { callId: documentId, grantId: grant.grantId, toolName: "browser_take_screenshot" as const, arguments: { documentId } };
  const output = JSON.stringify(screenshotReceipt);
  assert.equal(validateNativeBrowserResult(screenshotGrant, call, { success: true, output }).success, true);
  for (const image of [
    { ...screenshotReceipt, mimeType: "image/png" },
    { ...screenshotReceipt, sha256: "bogus!" },
    { ...screenshotReceipt, width: 0 },
    { ...screenshotReceipt, height: 1441 },
    { ...screenshotReceipt, capturedAtMilliseconds: -1 },
    { ...screenshotReceipt, documentId: grant.grantId },
    { ...screenshotReceipt, base64: "/9j/2Q==" },
  ]) assert.throws(() => validateNativeBrowserResult(screenshotGrant, call, { success: true, output: JSON.stringify(image) }));
  const model = nativeBrowserTools.browser_take_screenshot.toModelOutput?.({ success: true, output });
  assert.deepEqual(model, { type: "text", value: `Screenshot captured: JPEG, 240×160 pixels. Document revision ${documentId}, SHA-256 ${screenshotReceipt.sha256}, captured at ${screenshotReceipt.capturedAtMilliseconds} Unix milliseconds. This model cannot visually inspect the screenshot. Use browser_snapshot for semantic page content.` });
  assert.deepEqual(nativeBrowserTools.browser_take_screenshot.toModelOutput?.({ success: false, output: "Screenshot unavailable" }), { type: "text", value: "Screenshot unavailable" });
  assert.throws(() => nativeBrowserTools.browser_take_screenshot.toModelOutput?.({ success: true, output: "{\"mimeType\":\"image/png\"}" }));
});

test("native provider wire receives an honest screenshot result without base64 pixels", async () => {
  const originalFetch = globalThis.fetch;
  let body = "";
  globalThis.fetch = async (_input, init) => {
    body = String(init?.body);
    return new Response(JSON.stringify({ id: "fixture", object: "chat.completion", created: 1,
      model: "fixture-model", choices: [{ index: 0, message: { role: "assistant", content: "Done" }, finish_reason: "stop" }],
      usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } }),
    { status: 200, headers: { "content-type": "application/json" } });
  };
  try {
    const output = JSON.stringify(screenshotReceipt);
    const toolOutput = nativeBrowserTools.browser_take_screenshot.toModelOutput?.({ success: true, output });
    const model = createNativeProviderModel({ kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: "http://127.0.0.1:31031/v1", apiKey: "fixture-key" });
    await model.doGenerate({ prompt: [
      { role: "assistant", content: [{ type: "tool-call", toolCallId: "capture", toolName: "browser_take_screenshot", input: { documentId } }] },
      { role: "tool", content: [{ type: "tool-result", toolCallId: "capture", toolName: "browser_take_screenshot", output: toolOutput }] },
    ], maxOutputTokens: 32 } as never);
    const wire = JSON.parse(body) as { messages: { role: string; content: string }[] };
    const tool = wire.messages.find(message => message.role === "tool");
    assert(tool);
    assert(!tool.content.includes("/9j/2Q=="), "the native provider must not receive uninterpretable base64 pixels");
    assert.match(tool.content, /cannot visually inspect/i);
    assert(tool.content.includes(screenshotReceipt.documentId));
    assert(tool.content.includes(screenshotReceipt.sha256));
    assert(tool.content.includes(String(screenshotReceipt.capturedAtMilliseconds)));
  } finally { globalThis.fetch = originalFetch; }
});

test("new operation receipts reject mismatched documents and unexpected output", () => {
  const allGrant = { ...grant, tools: [...NATIVE_BROWSER_TOOL_NAMES] };
  const call = (toolName: (typeof NATIVE_BROWSER_TOOL_NAMES)[number], args: object) =>
    ({ callId: documentId, grantId: grant.grantId, toolName, arguments: args }) as never;
  const action = { success: true, output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }) };
  for (const [name, args] of [
    ["browser_drag", { documentId, ref, targetRef: selectRef }],
    ["browser_fill_form", { documentId, fields: [{ ref, text: "value" }] }],
    ["browser_hover", { documentId, ref }],
    ["browser_mouse_wheel", { documentId, deltaX: 1, deltaY: 0 }],
    ["browser_press_key", { documentId, ref, key: "Enter" }],
    ["browser_resize", { documentId, width: 240, height: 160 }],
    ["browser_handle_dialog", { documentId, dialogId: documentId, accept: false }],
  ] as const) {
    assert.equal(validateNativeBrowserResult(allGrant, call(name, args), action).success, true, name);
    assert.throws(() => validateNativeBrowserResult(allGrant, call(name, args), { success: true,
      output: JSON.stringify({ status: "submitted", documentId: grant.grantId, inspectAgain: true }) }), name);
    assert.throws(() => validateNativeBrowserResult(allGrant, call(name, args), { success: true,
      output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true, text: "leak" }) }), name);
  }
  for (const mode of ["replace", "append"]) {
    const typeCall = call("browser_type", { documentId, ref, text: "ok", mode });
    const receipt = { status: "submitted", documentId, inspectAgain: true, mode, finalValueLength: 2 };
    assert.equal(validateNativeBrowserResult(allGrant, typeCall, { success: true, output: JSON.stringify(receipt) }).success, true);
    for (const invalid of [{ ...receipt, mode: "guess" }, { ...receipt, finalValueLength: -1 }, { ...receipt, text: "leak" },
      { ...receipt, mode: mode === "append" ? "replace" : "append" }]) {
      assert.throws(() => validateNativeBrowserResult(allGrant, typeCall, { success: true, output: JSON.stringify(invalid) }));
    }
    assert.throws(() => validateNativeBrowserResult(allGrant, typeCall, action));
  }
  for (const status of ["matched", "notFound"]) assert.equal(validateNativeBrowserResult(allGrant, call("browser_find", { documentId, text: "needle" }), {
    success: true, output: JSON.stringify({ status, documentId, inspectAgain: true }),
  }).success, true);
  assert.throws(() => validateNativeBrowserResult(allGrant, call("browser_find", { documentId, text: "needle" }), action));
  assert.equal(validateNativeBrowserResult(allGrant, call("browser_wait_for", { documentId, text: "needle", timeoutMs: 1000 }), {
    success: true, output: JSON.stringify({ status: "timedOut", documentId, inspectAgain: true }),
  }).success, true);
  const tabs = { status: "listed", documentId, tabs: [{ tabId: documentId, title: "Example", url: "https://example.com/", current: true }] };
  assert.equal(validateNativeBrowserResult(allGrant, call("browser_tabs", { documentId, action: "list" }), {
    success: true, output: JSON.stringify(tabs),
  }).success, true);
  for (const badTabs of [
    { ...tabs, tabs: [{ ...tabs.tabs[0], url: "https://other.example/" }] },
    { ...tabs, tabs: [{ ...tabs.tabs[0], current: false }] },
    { ...tabs, tabs: [tabs.tabs[0], tabs.tabs[0]] },
  ]) assert.throws(() => validateNativeBrowserResult(allGrant, call("browser_tabs", { documentId, action: "list" }), {
    success: true, output: JSON.stringify(badTabs),
  }));
  assert.throws(() => validateNativeBrowserCall(allGrant, call("browser_tabs", { documentId, action: "new", url: "https://other.example/" })));
  assert.equal(validateNativeBrowserResult(allGrant, call("browser_snapshot", {}), { success: true,
    output: JSON.stringify({ ...JSON.parse(snapshotOutput), dialog: { id: documentId, kind: "confirm", untrustedPageMessage: "Continue?" } }),
  }).success, true);
});

test("tab transitions acknowledge scheduling only for the matching inspected page", () => {
  const granted = nativeBrowserSchema.parse({ ...grant, tools: [...NATIVE_BROWSER_TOOL_NAMES] });
  const call = { callId: documentId, grantId: grant.grantId, toolName: "browser_tabs" as const,
    arguments: { documentId, action: "new" as const, url: "https://example.com/fixture" } };
  const receipt = { success: true, output: JSON.stringify({
    status: "scheduled", documentId, inspectAgain: true,
    message: "Tab change queued after this result; new tab needs user access",
  }) };
  assert.equal(validateNativeBrowserResult(granted, call, receipt).success, true);
  assert.throws(() => validateNativeBrowserResult(granted, call, {
    ...receipt, output: JSON.stringify({ ...JSON.parse(receipt.output), documentId: grant.grantId }),
  }));
  assert.throws(() => validateNativeBrowserResult(granted, {
    callId: documentId, grantId: grant.grantId, toolName: "browser_hover",
    arguments: { documentId, ref },
  }, receipt));
  assert.throws(() => validateNativeBrowserResult(granted, call, {
    ...receipt, output: JSON.stringify({ status: "submitted", documentId, inspectAgain: true }),
  }));
});
