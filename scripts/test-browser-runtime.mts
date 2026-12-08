import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { BrowserActionQueue, BrowserActionQueueFullError } from "../src/lib/browser-action-queue";

process.env.FUSION_BROWSER_MCP_URL = "http://127.0.0.1:8931/mcp";

const {
  browserMcpServerDefinition,
  browserAgentRunTools,
  browserRuntimeStatus,
  browserSessionExpiryReason,
  FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST,
  FUSION_BROWSER_TOOL_ALLOWLIST,
  guardBrowserToolsForNetwork,
  isRecoverableBrowserTransportError,
  resetBrowserMcpSession,
  selectSafeBrowserTools,
} = await import("../src/lib/browser-mcp-runtime");

const status = browserRuntimeStatus();
assert.equal(status.enabled, true);
assert.equal(status.isolation, "identity-chat-workspace-dedicated-worker");
assert.equal(status.approval, "always");
assert.deepEqual(status.limits, {
  maxSessionsPerOwner: 3,
  maxSessionsTotal: 24,
  idleMinutes: 20,
  maxSessionMinutes: 240,
});
assert.equal(status.tools.includes("browser_navigate"), true);
assert.equal(status.tools.includes("browser_snapshot"), true);
assert.equal(status.tools.includes("browser_mouse_wheel"), true);
assert.equal(status.tools.includes("browser_run_code_unsafe"), false);
assert.equal(status.tools.includes("browser_evaluate"), false);
assert.equal(status.tools.includes("browser_file_upload"), false);
assert.equal(status.tools.includes("browser_mouse_click_xy"), false);
assert.equal(FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST.has("browser_mouse_click_xy"), true);
assert.equal(FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST.has("browser_mouse_move_xy"), true);
assert.equal(FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST.has("browser_mouse_down"), true);
assert.equal(FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST.has("browser_mouse_up"), true);
assert.equal(FUSION_BROWSER_TOOL_ALLOWLIST.has("browser_mouse_move_xy"), false);

const definition = browserMcpServerDefinition();
assert.ok(definition);
assert.deepEqual(definition.allowedHosts, ["127.0.0.1:8931"]);
assert.equal(definition.requireToolApproval, true);
assert.equal(definition.forwardInstructions, false);

const placeholderTool = {} as never;
const selected = selectSafeBrowserTools({
  mcp_browser_browser_navigate: placeholderTool,
  mcp_browser_browser_snapshot: placeholderTool,
  mcp_browser_browser_mouse_wheel: placeholderTool,
  mcp_browser_browser_mouse_click_xy: placeholderTool,
  mcp_browser_browser_run_code_unsafe: placeholderTool,
  mcp_browser_browser_evaluate: placeholderTool,
  mcp_browser_browser_file_upload: placeholderTool,
  unrelated_browser_navigate: placeholderTool,
});
assert.deepEqual(Object.keys(selected).sort(), [
  "mcp_browser_browser_mouse_wheel",
  "mcp_browser_browser_navigate",
  "mcp_browser_browser_snapshot",
]);
assert.equal(FUSION_BROWSER_TOOL_ALLOWLIST.size, 17);
assert.equal(FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST.size, 21);
assert.equal(isRecoverableBrowserTransportError(new Error("Connection closed")), true);
assert.equal(isRecoverableBrowserTransportError(new Error("MCP client was disconnected while recovering the failed transport")), true);
assert.equal(isRecoverableBrowserTransportError(new Error("Browser control is held by the user")), false);

const lifecycleStart = Date.parse("2026-08-15T10:00:00.000Z");
assert.equal(browserSessionExpiryReason({ createdAt: lifecycleStart, usedAt: lifecycleStart }, lifecycleStart + 19 * 60_000), null);
assert.equal(browserSessionExpiryReason({ createdAt: lifecycleStart, usedAt: lifecycleStart }, lifecycleStart + 20 * 60_000), "idle");
assert.equal(browserSessionExpiryReason({ createdAt: lifecycleStart, usedAt: lifecycleStart + 239 * 60_000 }, lifecycleStart + 240 * 60_000), "max-age");

process.env.FUSION_BROWSER_MAX_SESSIONS_PER_OWNER = "99";
process.env.FUSION_BROWSER_MAX_SESSIONS_TOTAL = "1";
process.env.FUSION_BROWSER_IDLE_MINUTES = "1";
process.env.FUSION_BROWSER_MAX_SESSION_MINUTES = "9999";
assert.deepEqual(browserRuntimeStatus().limits, {
  maxSessionsPerOwner: 8,
  maxSessionsTotal: 8,
  idleMinutes: 5,
  maxSessionMinutes: 1_440,
});
delete process.env.FUSION_BROWSER_MAX_SESSIONS_PER_OWNER;
delete process.env.FUSION_BROWSER_MAX_SESSIONS_TOTAL;
delete process.env.FUSION_BROWSER_IDLE_MINUTES;
delete process.env.FUSION_BROWSER_MAX_SESSION_MINUTES;
process.env.FUSION_BROWSER_IDLE_MINUTES = "20minutes";
assert.equal(browserRuntimeStatus().limits.idleMinutes, 20);
delete process.env.FUSION_BROWSER_IDLE_MINUTES;

let executions = 0;
const networkGuarded = guardBrowserToolsForNetwork({
  mcp_browser_browser_navigate: {
    id: "browser_navigate",
    description: "navigate",
    execute: async () => { executions += 1; return { navigated: true }; },
  } as never,
});
await assert.rejects(
  () => (networkGuarded.mcp_browser_browser_navigate as { execute: (input: unknown, context: unknown) => Promise<unknown> }).execute({ url: "http://127.0.0.1/admin" }, {}),
  /blocked.*private and reserved/i,
);
assert.equal(executions, 0);
await (networkGuarded.mcp_browser_browser_navigate as { execute: (input: unknown, context: unknown) => Promise<unknown> }).execute({ url: "https://example.com" }, {});
assert.equal(executions, 1);

const boundedQueue = new BrowserActionQueue({ maxDepth: 2, receiptTtlMs: 5_000 });
let releaseBounded!: () => void;
const boundedGate = new Promise<void>((resolve) => { releaseBounded = resolve; });
const coalescedActions: unknown[] = [];
const boundedFirst = boundedQueue.enqueue("session", { kind: "click-point", x: 10, y: 10 }, async (action) => {
  coalescedActions.push(action);
  await boundedGate;
});
const boundedScroll = boundedQueue.enqueue("session", { kind: "scroll", deltaX: 0, deltaY: 120 }, async (action) => {
  coalescedActions.push(action);
});
const mergedScroll = boundedQueue.enqueue("session", { kind: "scroll", deltaX: 40, deltaY: 180 }, async (action) => {
  coalescedActions.push(action);
});
assert.equal(mergedScroll.receipt.id, boundedScroll.receipt.id, "pending wheel gestures share one receipt");
assert.equal(mergedScroll.receipt.coalescedCount, 2);
assert.equal(boundedQueue.depth("session"), 2);
assert.throws(
  () => boundedQueue.enqueue("session", { kind: "click-point", x: 20, y: 20 }, async () => undefined),
  BrowserActionQueueFullError,
);
releaseBounded();
await Promise.all([boundedFirst.completion, mergedScroll.completion]);
assert.deepEqual(coalescedActions.at(-1), { kind: "scroll", deltaX: 40, deltaY: 300 });
assert.equal(boundedQueue.receipt("session", mergedScroll.receipt.id)?.status, "succeeded");

let releaseResize!: () => void;
const resizeGate = new Promise<void>((resolve) => { releaseResize = resolve; });
const resizeActions: unknown[] = [];
const resizeBlocker = boundedQueue.enqueue("resize-session", { kind: "click-point", x: 1, y: 1 }, async () => resizeGate);
const firstResize = boundedQueue.enqueue("resize-session", { kind: "resize", width: 800, height: 600 }, async (action) => {
  resizeActions.push(action);
});
const latestResize = boundedQueue.enqueue("resize-session", { kind: "resize", width: 1_280, height: 720 }, async (action) => {
  resizeActions.push(action);
});
assert.equal(latestResize.receipt.id, firstResize.receipt.id, "pending resizes retain only the latest viewport");
releaseResize();
await Promise.all([resizeBlocker.completion, latestResize.completion]);
assert.deepEqual(resizeActions, [{ kind: "resize", width: 1_280, height: 720 }]);
assert.equal(boundedQueue.receipt("resize-session", latestResize.receipt.id, Date.now() + 6_000), null, "settled receipts expire");

assert.equal(await resetBrowserMcpSession("owner-a", "thread-a", "workspace-a"), false);

process.env.FUSION_BROWSER_MCP_URL = "file:///tmp/browser.sock";
assert.throws(() => browserMcpServerDefinition(), /HTTP\(S\)/);

delete process.env.FUSION_BROWSER_MCP_URL;
assert.equal(browserRuntimeStatus().enabled, false);
assert.equal(browserMcpServerDefinition(), null);
assert.deepEqual(await browserAgentRunTools("owner", "thread", "workspace"), {
  state: "disabled",
  tools: {},
});

const runtimeSource = await readFile(new URL("../src/lib/browser-mcp-runtime.ts", import.meta.url), "utf8");
assert.doesNotMatch(runtimeSource, /new BrowserActionQueue/, "the web runtime must not own browser input ordering");
const brokerSource = await readFile(new URL("../browser-broker/server.ts", import.meta.url), "utf8");
assert.match(brokerSource, /new BrowserActionQueue/, "the browser broker must own browser input ordering");
assert.match(brokerSource, /new BrowserFrameBroker/, "the browser broker must own raster single-flight and revisions");
assert.match(brokerSource, /new BrowserFrameFanout/, "one native frame producer must fan out to every UI consumer");
assert.match(brokerSource, /toolName === "browser_tabs" && input\.action !== "list"/, "ordinary browser interaction must not restart the CDP screencast");
assert.match(brokerSource, /encodeBrowserFrameStreamPacket/, "the browser broker must own persistent frame packet production");
assert.match(brokerSource, /response\.once\("drain"/, "the browser broker must stop producing when the client applies backpressure");
assert.match(brokerSource, /wakeFrameStreams\(ticket\.sessionId\)/, "completed input must wake persistent frame consumers");
assert.match(brokerSource, /new BrowserCdpScreencast/, "the browser broker must own native CDP screencast delivery when configured");
assert.match(
  brokerSource,
  /FUSION_BROWSER_STATIC_REFRESH_MS[\s\S]*?captureScreenshot\(\)/,
  "static pages and completed input must force a fresh native raster instead of preserving an obsolete frame",
);
assert.match(brokerSource, /FUSION_BROWSER_NATIVE_STREAM_DISABLED/, "operators must have a bounded native-stream fallback switch");
assert.match(brokerSource, /resolveBrowserCdpTarget/, "native frames must resolve the page through an isolated session marker");
assert.match(brokerSource, /frame\.ack\(\)/, "the browser broker must acknowledge native frames only after downstream acceptance");
const browserInputSource = await readFile(new URL("../src/hooks/use-agent-browser-input-controller.ts", import.meta.url), "utf8");
assert.match(
  browserInputSource,
  /if \(!hasLiveFrame\) return/,
  "the pane must not race a resize action against its first recovery frame",
);
const browserFrameTransportSource = await readFile(new URL("../src/hooks/use-agent-browser-frame-transport.ts", import.meta.url), "utf8");
assert.match(
  browserFrameTransportSource,
  /!frameObjectUrl\.current[\s\S]*\? 240/,
  "an unpainted pane must use a bounded cold-start frame cadence",
);
assert.match(
  browserFrameTransportSource,
  /const visibleFailureAfterMs = frameObjectUrl\.current \? 45_000 : 10_000[\s\S]*failureDurationMs >= visibleFailureAfterMs[\s\S]*setFrameError/,
  "transient frame failures must preserve the last good raster longer than a cold-start failure before showing an error",
);
assert.match(
  browserFrameTransportSource,
  /const knownRevision = frameObjectUrl\.current \? frameRevision\.current : undefined/,
  "a fresh client must request the full recovery raster instead of negotiating an unchanged revision",
);
const pointerClickSource = runtimeSource.match(
  /export async function executeBrowserDirectPointerClick[\s\S]*?\n}/,
)?.[0] ?? "";
assert.match(pointerClickSource, /"browser_mouse_click_xy"/);
assert.doesNotMatch(pointerClickSource, /browser_mouse_(?:move_xy|down|up)/);

console.log("Fusion isolated browser runtime regression passed.");
