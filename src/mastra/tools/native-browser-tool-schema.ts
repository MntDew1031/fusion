import { z } from "zod";
import { hasValidUnicode } from "./native-file-proposal-schema";

export const NATIVE_BROWSER_TOOL_NAMES = [
  "browser_snapshot",
  "browser_open",
  "browser_click",
  "browser_fill",
  "browser_select_option",
  "browser_navigate",
  "browser_scroll",
  "browser_navigate_back",
  "browser_navigate_forward",
  "browser_reload",
  "browser_wait",
  "browser_drag",
  "browser_fill_form",
  "browser_find",
  "browser_handle_dialog",
  "browser_hover",
  "browser_mouse_wheel",
  "browser_press_key",
  "browser_resize",
  "browser_tabs",
  "browser_take_screenshot",
  "browser_type",
  "browser_wait_for",
  "browser_upload",
] as const;
export const NATIVE_BROWSER_MAX_CALLS = 48;
export const NATIVE_BROWSER_RESULTS_PER_TURN_BYTES = 524_288;
export const NATIVE_BROWSER_RESULT_BYTES = 65_536;
export const NATIVE_BROWSER_FAILURE_BYTES = 4_096;
export const NATIVE_BROWSER_FILL_TEXT_BYTES = 8_192;
export const NATIVE_BROWSER_OPTIONS_PER_SELECT = 128;
export const NATIVE_BROWSER_OPTIONS_PER_SNAPSHOT = 512;
export const NATIVE_BROWSER_OPTION_NAME_BYTES = 256;
export const NATIVE_BROWSER_SCROLL_DELTA_LIMIT = 4_000;
export const NATIVE_BROWSER_WAIT_TEXT_BYTES = 256;
export const NATIVE_BROWSER_WAIT_MIN_TIMEOUT_MS = 250;
export const NATIVE_BROWSER_WAIT_MAX_TIMEOUT_MS = 30_000;
export const NATIVE_BROWSER_OPEN_TEXT_BYTES = 256;
export const NATIVE_BROWSER_FORM_FIELDS = 16;
export const NATIVE_BROWSER_FORM_TEXT_BYTES = 32_768;

export const nativeBrowserIDSchema = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
export const nativeBrowserRefSchema = z.string().regex(/^br_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
export const nativeBrowserOptionRefSchema = z.string().regex(/^bo_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
export const nativeBrowserToolNameSchema = z.enum(NATIVE_BROWSER_TOOL_NAMES);
export type NativeBrowserToolName = z.infer<typeof nativeBrowserToolNameSchema>;

function utf8String(maximum: number) {
  return z.string().refine((value) => hasValidUnicode(value) && !value.includes("\0") && Buffer.byteLength(value, "utf8") <= maximum,
    `Value must be valid UTF-8 and at most ${maximum} bytes.`);
}

const browserURLTextSchema = utf8String(4_096).refine((value) => !/[\\\s\p{Cc}\p{Cf}]/u.test(value),
  "URLs cannot contain control characters, whitespace, or backslashes.");

/** A serialized, canonical HTTP(S) origin, rather than an arbitrary URL. */
export const nativeBrowserOriginSchema = browserURLTextSchema.refine((value) => {
  try {
    const url = new URL(value);
    return (url.protocol === "http:" || url.protocol === "https:")
      && !url.username && !url.password && url.pathname === "/" && !url.search && !url.hash
      && value === url.origin;
  } catch {
    return false;
  }
}, "Use a canonical HTTP(S) origin without a path, userinfo, query, hash, or trailing slash.");

export const nativeBrowserURLSchema = browserURLTextSchema.refine((value) => {
  try {
    const url = new URL(value);
    return (url.protocol === "http:" || url.protocol === "https:") && !url.username && !url.password;
  } catch {
    return false;
  }
}, "Use an HTTP(S) URL without userinfo.");

const documentInput = z.object({ documentId: nativeBrowserIDSchema }).strict();
const controlInput = z.object({ documentId: nativeBrowserIDSchema, ref: nativeBrowserRefSchema }).strict();
const wheelInput = z.object({
  documentId: nativeBrowserIDSchema,
  deltaX: z.number().int().min(-NATIVE_BROWSER_SCROLL_DELTA_LIMIT).max(NATIVE_BROWSER_SCROLL_DELTA_LIMIT),
  deltaY: z.number().int().min(-NATIVE_BROWSER_SCROLL_DELTA_LIMIT).max(NATIVE_BROWSER_SCROLL_DELTA_LIMIT),
}).strict().refine((input) => input.deltaX !== 0 || input.deltaY !== 0, "At least one scroll delta must be nonzero.");
const waitInput = z.object({
  documentId: nativeBrowserIDSchema,
  text: utf8String(NATIVE_BROWSER_WAIT_TEXT_BYTES).refine((value) => value.length > 0, "Wait text cannot be empty."),
  timeoutMs: z.number().int().min(NATIVE_BROWSER_WAIT_MIN_TIMEOUT_MS).max(NATIVE_BROWSER_WAIT_MAX_TIMEOUT_MS),
}).strict();
const formFieldSchema = z.object({ ref: nativeBrowserRefSchema, text: utf8String(NATIVE_BROWSER_FILL_TEXT_BYTES) }).strict();

// Some local chat templates only read the top-level properties. Normalize
// unused fields before validating the arguments sent to the native host.
const browserSearchText = utf8String(NATIVE_BROWSER_OPEN_TEXT_BYTES)
  .refine((value) => value.trim().length > 0 && !/[\p{Cc}\p{Cf}]/u.test(value),
    "Search text must be nonempty and contain no control or format characters.");
const browserOpenInput = z.object({
  url: z.string().nullish().describe("Absolute HTTP(S) URL without userinfo. Use either url or text."),
  text: z.string().nullish().describe("Nonempty search text, up to 256 UTF-8 bytes. Use either text or url."),
  newTab: z.boolean().nullish().describe("Set true to open a new browser tab for this chat; omit or false to use the current tab."),
}).strict().refine(({ url, text }) => Boolean(url) !== Boolean(text), "Provide exactly one URL or search text.")
  .transform(({ url, text, newTab }, context) => {
    const result = url ? nativeBrowserURLSchema.safeParse(url) : browserSearchText.safeParse(text);
    if (result.success) {
      const base = url ? { url: result.data } : { text: result.data };
      return typeof newTab === "boolean" ? { ...base, newTab } : base;
    }
    for (const issue of result.error.issues) context.addIssue({ ...issue });
    return z.NEVER;
  });

const optionalDocumentInput = z.object({ documentId: nativeBrowserIDSchema.optional() }).strict();
const browserTabsArguments = z.discriminatedUnion("action", [
  optionalDocumentInput.extend({ action: z.literal("list") }),
  optionalDocumentInput.extend({ action: z.literal("new"), url: nativeBrowserURLSchema }),
  optionalDocumentInput.extend({ action: z.literal("select"), tabId: nativeBrowserIDSchema }),
  optionalDocumentInput.extend({ action: z.literal("close"), tabId: nativeBrowserIDSchema }),
]);
const browserTabsInput = z.object({
  documentId: z.string().nullish().describe("Current document ID from browser_snapshot (optional in tab-scoped chats)."),
  action: z.enum(["list", "new", "select", "close"]).describe("List this chat's tabs, open a new tab, switch to a tab, or close a tab."),
  url: z.string().nullish().describe("Absolute HTTP(S) URL for new only."),
  tabId: z.string().nullish().describe("Opaque tab ID from list or open receipt, for select or close only."),
}).strict().refine(({ action, url, tabId }) => {
  if (action === "new") return Boolean(url) && !tabId;
  if (action === "select" || action === "close") return Boolean(tabId) && !url;
  return !url && !tabId;
}, "Supply a URL for new, a tab ID for select or close, or neither for list.")
  .transform(({ documentId, action, url, tabId }, context) => {
    const result = browserTabsArguments.safeParse({
      ...(documentId ? { documentId } : {}), action, ...(url ? { url } : {}), ...(tabId ? { tabId } : {}),
    });
    if (result.success) return result.data;
    for (const issue of result.error.issues) context.addIssue({ ...issue });
    return z.NEVER;
  });

export const nativeBrowserInputSchemas = {
  browser_snapshot: z.object({}).strict(),
  browser_open: browserOpenInput,
  browser_click: z.object({ documentId: nativeBrowserIDSchema, ref: nativeBrowserRefSchema }).strict(),
  browser_fill: z.object({ documentId: nativeBrowserIDSchema, ref: nativeBrowserRefSchema, text: utf8String(NATIVE_BROWSER_FILL_TEXT_BYTES) }).strict(),
  browser_select_option: z.object({ documentId: nativeBrowserIDSchema, ref: nativeBrowserRefSchema, optionRef: nativeBrowserOptionRefSchema }).strict(),
  browser_navigate: z.object({ documentId: nativeBrowserIDSchema, url: nativeBrowserURLSchema }).strict(),
  browser_scroll: wheelInput,
  browser_navigate_back: z.object({ documentId: nativeBrowserIDSchema }).strict(),
  browser_navigate_forward: z.object({ documentId: nativeBrowserIDSchema }).strict(),
  browser_reload: z.object({ documentId: nativeBrowserIDSchema }).strict(),
  browser_wait: waitInput,
  browser_drag: z.object({ documentId: nativeBrowserIDSchema, ref: nativeBrowserRefSchema, targetRef: nativeBrowserRefSchema }).strict(),
  browser_fill_form: z.object({ documentId: nativeBrowserIDSchema, fields: z.array(formFieldSchema).min(1).max(NATIVE_BROWSER_FORM_FIELDS) }).strict()
    .refine((input) => new Set(input.fields.map((field) => field.ref)).size === input.fields.length, "Form field references must be unique.")
    .refine((input) => input.fields.reduce((total, field) => total + Buffer.byteLength(field.text, "utf8"), 0) <= NATIVE_BROWSER_FORM_TEXT_BYTES,
      "Combined form text exceeds 32768 UTF-8 bytes."),
  browser_find: z.object({ documentId: nativeBrowserIDSchema, text: utf8String(256).min(1) }).strict(),
  browser_handle_dialog: z.object({ documentId: nativeBrowserIDSchema, dialogId: nativeBrowserIDSchema, accept: z.boolean(), text: utf8String(8_192).optional() }).strict(),
  browser_hover: controlInput,
  browser_mouse_wheel: wheelInput,
  browser_press_key: z.object({ documentId: nativeBrowserIDSchema, ref: nativeBrowserRefSchema,
    key: z.enum(["Enter", "Tab", "Escape", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown", "Backspace", "Delete"]) }).strict(),
  browser_resize: z.object({ documentId: nativeBrowserIDSchema, width: z.number().int().min(240).max(1_920), height: z.number().int().min(160).max(1_440) }).strict(),
  browser_tabs: browserTabsInput,
  browser_take_screenshot: documentInput,
  browser_type: z.object({ documentId: nativeBrowserIDSchema, ref: nativeBrowserRefSchema, text: utf8String(NATIVE_BROWSER_FILL_TEXT_BYTES), mode: z.enum(["replace", "append"]).optional().default("replace").describe("Replace the current value by default; append only when explicitly requested."), submit: z.boolean().optional().default(false) }).strict(),
  browser_wait_for: waitInput,
  browser_upload: controlInput,
};
export type NativeBrowserOpenInput = z.infer<typeof nativeBrowserInputSchemas.browser_open>;
export type NativeBrowserSnapshotInput = z.infer<typeof nativeBrowserInputSchemas.browser_snapshot>;
export type NativeBrowserClickInput = z.infer<typeof nativeBrowserInputSchemas.browser_click>;
export type NativeBrowserFillInput = z.infer<typeof nativeBrowserInputSchemas.browser_fill>;
export type NativeBrowserSelectOptionInput = z.infer<typeof nativeBrowserInputSchemas.browser_select_option>;
export type NativeBrowserNavigateInput = z.infer<typeof nativeBrowserInputSchemas.browser_navigate>;
export type NativeBrowserScrollInput = z.infer<typeof nativeBrowserInputSchemas.browser_scroll>;
export type NativeBrowserNavigateBackInput = z.infer<typeof nativeBrowserInputSchemas.browser_navigate_back>;
export type NativeBrowserNavigateForwardInput = z.infer<typeof nativeBrowserInputSchemas.browser_navigate_forward>;
export type NativeBrowserReloadInput = z.infer<typeof nativeBrowserInputSchemas.browser_reload>;
export type NativeBrowserWaitInput = z.infer<typeof nativeBrowserInputSchemas.browser_wait>;
export type NativeBrowserInput = z.infer<(typeof nativeBrowserInputSchemas)[keyof typeof nativeBrowserInputSchemas]>;

export const nativeBrowserSchema = z.object({
  version: z.literal(1),
  grantId: nativeBrowserIDSchema,
  origin: nativeBrowserOriginSchema,
  tabScoped: z.literal(true).optional(),
  tools: z.array(nativeBrowserToolNameSchema).min(1).max(NATIVE_BROWSER_TOOL_NAMES.length)
    .refine((names) => new Set(names).size === names.length, "Duplicate browser tool."),
}).strict();

const nativeBrowserOutputSchema = utf8String(NATIVE_BROWSER_RESULT_BYTES);
export const nativeBrowserResultSchema = z.object({ success: z.boolean(), output: nativeBrowserOutputSchema }).strict();
export type NativeBrowser = z.infer<typeof nativeBrowserSchema>;
export type NativeBrowserResult = z.infer<typeof nativeBrowserResultSchema>;
export const nativeBrowserCallSchema = z.discriminatedUnion("toolName", [
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_open"), arguments: nativeBrowserInputSchemas.browser_open }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_snapshot"), arguments: nativeBrowserInputSchemas.browser_snapshot }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_click"), arguments: nativeBrowserInputSchemas.browser_click }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_fill"), arguments: nativeBrowserInputSchemas.browser_fill }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_select_option"), arguments: nativeBrowserInputSchemas.browser_select_option }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_navigate"), arguments: nativeBrowserInputSchemas.browser_navigate }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_scroll"), arguments: nativeBrowserInputSchemas.browser_scroll }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_navigate_back"), arguments: nativeBrowserInputSchemas.browser_navigate_back }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_navigate_forward"), arguments: nativeBrowserInputSchemas.browser_navigate_forward }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_reload"), arguments: nativeBrowserInputSchemas.browser_reload }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_wait"), arguments: nativeBrowserInputSchemas.browser_wait }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_drag"), arguments: nativeBrowserInputSchemas.browser_drag }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_fill_form"), arguments: nativeBrowserInputSchemas.browser_fill_form }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_find"), arguments: nativeBrowserInputSchemas.browser_find }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_handle_dialog"), arguments: nativeBrowserInputSchemas.browser_handle_dialog }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_hover"), arguments: nativeBrowserInputSchemas.browser_hover }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_mouse_wheel"), arguments: nativeBrowserInputSchemas.browser_mouse_wheel }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_press_key"), arguments: nativeBrowserInputSchemas.browser_press_key }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_resize"), arguments: nativeBrowserInputSchemas.browser_resize }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_tabs"), arguments: nativeBrowserInputSchemas.browser_tabs }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_take_screenshot"), arguments: nativeBrowserInputSchemas.browser_take_screenshot }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_type"), arguments: nativeBrowserInputSchemas.browser_type }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_wait_for"), arguments: nativeBrowserInputSchemas.browser_wait_for }).strict(),
  z.object({ callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema, toolName: z.literal("browser_upload"), arguments: nativeBrowserInputSchemas.browser_upload }).strict(),
]);
export type NativeBrowserCall = z.infer<typeof nativeBrowserCallSchema>;
export type NativeBrowserExecute = (call: NativeBrowserCall) => Promise<NativeBrowserResult>;

const snapshotOptionSchema = z.object({
  optionRef: nativeBrowserOptionRefSchema,
  name: utf8String(NATIVE_BROWSER_OPTION_NAME_BYTES),
  disabled: z.boolean(),
}).strict();
const snapshotControlActionSchema = z.enum(["click", "fill", "selectOption", "upload"]);
const snapshotControlSchema = z.object({
  ref: nativeBrowserRefSchema,
  role: utf8String(64),
  name: utf8String(256),
  disabled: z.boolean(),
  href: nativeBrowserURLSchema.optional(),
  options: z.array(snapshotOptionSchema).min(1).max(NATIVE_BROWSER_OPTIONS_PER_SELECT).optional(),
  actions: z.array(snapshotControlActionSchema).max(4),
}).strict().superRefine((control, context) => {
  if (new Set(control.actions).size !== control.actions.length) {
    context.addIssue({ code: "custom", message: "Browser control has duplicate actions.", path: ["actions"] });
  }
  if (control.disabled && control.actions.length > 0) {
    context.addIssue({ code: "custom", message: "Disabled browser control cannot advertise actions.", path: ["actions"] });
  }
  if (control.actions.includes("selectOption") && !control.options) {
    context.addIssue({ code: "custom", message: "Select-option action requires bounded options.", path: ["actions"] });
  }
});
const snapshotDialogSchema = z.object({
  id: nativeBrowserIDSchema,
  kind: z.enum(["alert", "confirm", "prompt"]),
  untrustedPageMessage: utf8String(512).optional(),
}).strict();
export const nativeBrowserSnapshotResultSchema = z.object({
  documentId: nativeBrowserIDSchema,
  origin: nativeBrowserOriginSchema,
  url: nativeBrowserURLSchema,
  title: utf8String(1_024),
  text: utf8String(32_768),
  controls: z.array(snapshotControlSchema).max(96),
  headings: z.array(z.object({ level: z.number().int().min(1).max(6), text: utf8String(256).min(1) }).strict()).max(64).optional(),
  dialog: snapshotDialogSchema.optional(),
}).strict().superRefine((snapshot, context) => {
  const optionRefs = snapshot.controls.flatMap((control) => control.options?.map((option) => option.optionRef) ?? []);
  if (optionRefs.length > NATIVE_BROWSER_OPTIONS_PER_SNAPSHOT) {
    context.addIssue({ code: "custom", message: "Browser snapshot has too many select options." });
  }
  if (new Set(optionRefs).size !== optionRefs.length) {
    context.addIssue({ code: "custom", message: "Browser snapshot has duplicate option references." });
  }
});
const clickResultSchema = z.object({
  status: z.literal("submitted"),
  documentId: nativeBrowserIDSchema,
  ref: nativeBrowserRefSchema,
  navigationMayFollow: z.literal(true),
}).strict();
const fillResultSchema = clickResultSchema;
const uploadResultSchema = controlInput.extend({ status: z.literal("fileSelected") });
const navigateResultSchema = z.object({
  status: z.literal("submitted"),
  documentId: nativeBrowserIDSchema,
  url: nativeBrowserURLSchema,
  navigationMayFollow: z.literal(true),
}).strict();
const openResultSchema = z.object({ status: z.literal("opened"), tabId: nativeBrowserIDSchema.optional() }).strict();
const actionResultSchema = z.object({
  status: z.literal("submitted"),
  documentId: nativeBrowserIDSchema,
  inspectAgain: z.literal(true),
}).strict();
const typeResultSchema = actionResultSchema.extend({
  mode: z.enum(["replace", "append"]),
  finalValueLength: z.number().int().min(0).max(NATIVE_BROWSER_FILL_TEXT_BYTES),
});
const waitResultSchema = z.object({
  status: z.enum(["matched", "timedOut"]),
  documentId: nativeBrowserIDSchema,
  inspectAgain: z.literal(true),
}).strict();
const findResultSchema = z.object({
  status: z.enum(["matched", "notFound"]),
  documentId: nativeBrowserIDSchema,
  inspectAgain: z.literal(true),
}).strict();
const tabsScheduledResultSchema = z.object({
  status: z.literal("scheduled"),
  documentId: nativeBrowserIDSchema,
  inspectAgain: z.literal(true),
  message: z.literal("Tab change queued after this result; new tab needs user access"),
}).strict();
const tabsScopedActionResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("opened"), tabId: nativeBrowserIDSchema, inspectAgain: z.literal(true) }).strict(),
  z.object({ status: z.literal("selected"), tabId: nativeBrowserIDSchema, inspectAgain: z.literal(true) }).strict(),
  z.object({ status: z.literal("closed"), tabId: nativeBrowserIDSchema, activeTabId: nativeBrowserIDSchema.optional(), inspectAgain: z.literal(true) }).strict(),
]);
const tabsListResultSchema = z.object({
  status: z.literal("listed"),
  documentId: nativeBrowserIDSchema.optional(),
  tabs: z.array(z.object({
    tabId: nativeBrowserIDSchema, title: utf8String(1_024), url: nativeBrowserURLSchema.optional(),
    current: z.boolean(), owner: z.enum(["agent", "person"]).optional(),
  }).strict()).max(32),
}).strict().superRefine((value, context) => {
  if (new Set(value.tabs.map((tab) => tab.tabId)).size !== value.tabs.length) context.addIssue({ code: "custom", message: "Duplicate browser tab ID." });
  if (value.tabs.filter((tab) => tab.current).length > 1) context.addIssue({ code: "custom", message: "At most one browser tab may be current." });
  if (value.tabs.some((tab) => tab.owner === "person" && !tab.current)) {
    context.addIssue({ code: "custom", message: "Only the current granted person-owned tab may be listed." });
  }
});
export const nativeBrowserScreenshotResultSchema = z.object({
  mimeType: z.literal("image/jpeg"),
  documentId: nativeBrowserIDSchema,
  width: z.number().int().min(1).max(1_920),
  height: z.number().int().min(1).max(1_440),
  sha256: z.string().regex(/^[a-f0-9]{64}$/),
  capturedAtMilliseconds: z.number().int().nonnegative(),
}).strict();

/** Validates tool authority and the applicable origin/tab scope before native dispatch. */
export function validateNativeBrowserCall(grant: NativeBrowser, call: NativeBrowserCall): NativeBrowserCall {
  const parsedGrant = nativeBrowserSchema.parse(grant);
  const parsedCall = nativeBrowserCallSchema.parse(call);
  if (parsedCall.grantId !== parsedGrant.grantId || !parsedGrant.tools.includes(parsedCall.toolName)) {
    throw new Error("Browser call is outside its grant.");
  }
  if (parsedCall.toolName === "browser_open" && parsedGrant.tabScoped !== true) {
    throw new Error("Opening a browser requires a tab-scoped grant.");
  }
  if (parsedCall.toolName === "browser_navigate" && parsedGrant.tabScoped !== true
    && new URL(parsedCall.arguments.url).origin !== parsedGrant.origin) {
    throw new Error("Browser navigation is outside the granted origin.");
  }
  if (parsedCall.toolName === "browser_tabs" && parsedGrant.tabScoped !== true && !parsedCall.arguments.documentId) {
    throw new Error("Browser tab action requires a current documentId.");
  }
  if (parsedCall.toolName === "browser_tabs" && parsedCall.arguments.action === "new"
    && parsedGrant.tabScoped !== true
    && new URL(parsedCall.arguments.url).origin !== parsedGrant.origin) {
    throw new Error("Browser navigation is outside the granted origin.");
  }
  return parsedCall;
}

export function validateNativeBrowserResult(grant: NativeBrowser, call: NativeBrowserCall, candidate: unknown): NativeBrowserResult {
  const parsedGrant = nativeBrowserSchema.parse(grant);
  const parsedCall = validateNativeBrowserCall(parsedGrant, call);
  const result = nativeBrowserResultSchema.parse(candidate);
  const bytes = Buffer.byteLength(result.output, "utf8");
  if (!result.success) {
    if (bytes > NATIVE_BROWSER_FAILURE_BYTES) throw new Error("Browser failure result exceeds its bound.");
    return result;
  }

  if (parsedCall.toolName === "browser_snapshot") {
    const snapshot = nativeBrowserSnapshotResultSchema.parse(JSON.parse(result.output));
    const url = new URL(snapshot.url);
    if (snapshot.origin !== url.origin || (parsedGrant.tabScoped !== true && snapshot.origin !== parsedGrant.origin)) {
      throw new Error("Browser snapshot is outside the applicable origin scope.");
    }
    if (new Set(snapshot.controls.map((control) => control.ref)).size !== snapshot.controls.length) throw new Error("Browser snapshot has duplicate control references.");
  } else if (parsedCall.toolName === "browser_open") {
    openResultSchema.parse(JSON.parse(result.output));
  } else if (parsedCall.toolName === "browser_click" || parsedCall.toolName === "browser_fill" || parsedCall.toolName === "browser_select_option") {
    const input = parsedCall.arguments;
    const receipt = (parsedCall.toolName === "browser_click" ? clickResultSchema : fillResultSchema).parse(JSON.parse(result.output));
    const action = parsedCall.toolName === "browser_click" ? "click"
      : parsedCall.toolName === "browser_fill" ? "fill" : "select option";
    if (receipt.documentId !== input.documentId || receipt.ref !== input.ref) throw new Error(`Browser ${action} receipt does not match its input.`);
  } else if (parsedCall.toolName === "browser_upload") {
    const receipt = uploadResultSchema.parse(JSON.parse(result.output));
    if (receipt.documentId !== parsedCall.arguments.documentId || receipt.ref !== parsedCall.arguments.ref) {
      throw new Error("Browser upload receipt does not match its input.");
    }
  } else if (parsedCall.toolName === "browser_navigate") {
    const navigation = navigateResultSchema.parse(JSON.parse(result.output));
    if (navigation.documentId !== parsedCall.arguments.documentId || navigation.url !== parsedCall.arguments.url) {
      throw new Error("Browser navigation receipt does not match its input.");
    }
    if (parsedGrant.tabScoped !== true && new URL(navigation.url).origin !== parsedGrant.origin) {
      throw new Error("Browser navigation receipt is outside the granted origin.");
    }
  } else if (parsedCall.toolName === "browser_wait" || parsedCall.toolName === "browser_wait_for") {
    const receipt = waitResultSchema.parse(JSON.parse(result.output));
    if (receipt.documentId !== parsedCall.arguments.documentId) {
      throw new Error("Browser wait receipt does not match its input.");
    }
  } else if (parsedCall.toolName === "browser_find") {
    const receipt = findResultSchema.parse(JSON.parse(result.output));
    if (receipt.documentId !== parsedCall.arguments.documentId) throw new Error("Browser find receipt does not match its input.");
  } else if (parsedCall.toolName === "browser_tabs" && parsedCall.arguments.action === "list") {
    const receipt = tabsListResultSchema.parse(JSON.parse(result.output));
    if (parsedGrant.tabScoped !== true) {
      if (receipt.documentId !== parsedCall.arguments.documentId
        || receipt.tabs.filter((tab) => tab.current).length !== 1
        || receipt.tabs.some((tab) => tab.url && new URL(tab.url).origin !== parsedGrant.origin)) {
        throw new Error("Browser tabs receipt does not match its input or grant.");
      }
    } else if (parsedCall.arguments.documentId && receipt.documentId && receipt.documentId !== parsedCall.arguments.documentId) {
      throw new Error("Browser tabs receipt does not match its input.");
    }
  } else if (parsedCall.toolName === "browser_tabs") {
    if (parsedGrant.tabScoped === true) {
      const parsed = JSON.parse(result.output);
      if (parsed && typeof parsed === "object" && parsed.status === "scheduled") {
        const receipt = tabsScheduledResultSchema.parse(parsed);
        if (receipt.documentId !== parsedCall.arguments.documentId) {
          throw new Error("Scheduled browser tab change does not match its inspected document.");
        }
      } else {
        tabsScopedActionResultSchema.parse(parsed);
      }
    } else {
      const receipt = tabsScheduledResultSchema.parse(JSON.parse(result.output));
      if (receipt.documentId !== parsedCall.arguments.documentId) {
        throw new Error("Scheduled browser tab change does not match its inspected document.");
      }
    }
  } else if (parsedCall.toolName === "browser_type") {
    const receipt = typeResultSchema.parse(JSON.parse(result.output));
    if (receipt.documentId !== parsedCall.arguments.documentId || receipt.mode !== parsedCall.arguments.mode) {
      throw new Error("Browser type receipt does not match its input.");
    }
  } else if (parsedCall.toolName === "browser_take_screenshot") {
    const receipt = nativeBrowserScreenshotResultSchema.parse(JSON.parse(result.output));
    if (receipt.documentId !== parsedCall.arguments.documentId) {
      throw new Error("Browser screenshot receipt does not match its input.");
    }
  } else {
    const receipt = actionResultSchema.parse(JSON.parse(result.output));
    if (receipt.documentId !== parsedCall.arguments.documentId) {
      throw new Error("Browser action receipt does not match its input.");
    }
  }
  return result;
}

/** Independently accounts actual returned bytes, including failed calls. */
export class BrowserResultBudget {
  private reservedCalls = 0;
  private acceptedResults = 0;
  private resultBytes = 0;

  /** The runtime must call this before dispatch, including for callbacks that throw or return malformed data. */
  reserveCall(): void {
    if (this.reservedCalls + 1 > NATIVE_BROWSER_MAX_CALLS) throw new Error("Browser call budget exceeded.");
    this.reservedCalls += 1;
  }

  /** Accepts one result for a previously reserved call; it cannot retroactively limit side effects. */
  accept(grant: NativeBrowser, call: NativeBrowserCall, candidate: unknown): NativeBrowserResult {
    if (this.acceptedResults >= this.reservedCalls) throw new Error("Browser result was not reserved before dispatch.");
    const result = validateNativeBrowserResult(grant, call, candidate);
    const bytes = Buffer.byteLength(result.output, "utf8");
    if (this.resultBytes + bytes > NATIVE_BROWSER_RESULTS_PER_TURN_BYTES) {
      throw new Error("Browser result context budget exceeded.");
    }
    this.acceptedResults += 1;
    this.resultBytes += bytes;
    return result;
  }
}
