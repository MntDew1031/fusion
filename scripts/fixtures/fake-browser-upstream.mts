import { createServer, type ServerResponse } from "node:http";
import { AsyncLocalStorage } from "node:async_hooks";
import { randomUUID } from "node:crypto";
import { WebSocketServer } from "ws";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { chromium, type Page } from "playwright";
import { z } from "zod";
import { startBrowserTestProxy, stopOnTestNetworkViolation } from "../local-test-network.mjs";

const port = Number(process.env.FUSION_TEST_BROWSER_UPSTREAM_PORT);
if (!Number.isInteger(port) || port <= 0) throw new Error("FUSION_TEST_BROWSER_UPSTREAM_PORT is required.");

const actions: Array<Record<string, unknown>> = [];
const fixtureResponse = new AsyncLocalStorage<ServerResponse>();
let finishLostAction: (() => void) | undefined;
let refuseTerminationOnce = false;
let loseTerminationOnce = false;
const retiredSessions = new Set<string>();
const sessions = new Map<string, StreamableHTTPServerTransport>();
let contextId: string | undefined;
let activeExecutions = 0;
let maximumConcurrentExecutions = 0;
const tabJourney = process.env.FUSION_TEST_BROWSER_TABS === "1";
const origin = `http://127.0.0.1:${port}`;
const tabNames = ["First", "Second"];
let activeTab = 0;
let finishTab: (() => void) | undefined;
let hideNativeTabs = false;
let rejectTabMarker = false;
let tabBrowser: Awaited<ReturnType<typeof chromium.launch>> | undefined;
let tabProxy: Awaited<ReturnType<typeof startBrowserTestProxy>> | undefined;
const pages: Page[] = [];

async function openTabs() {
  if (pages.length) return;
  tabProxy = await startBrowserTestProxy(stopOnTestNetworkViolation);
  tabBrowser = await chromium.launch();
  const context = await tabBrowser.newContext({ proxy: tabProxy.options(origin), viewport: { width: 640, height: 480 } });
  for (let index = 0; index < tabNames.length; index += 1) {
    const page = await context.newPage();
    await page.goto(`${origin}/fixture-tab/${index}`);
    pages.push(page);
  }
}

async function withTrackedExecution<T>(operation: () => Promise<T>) {
  activeExecutions += 1;
  maximumConcurrentExecutions = Math.max(maximumConcurrentExecutions, activeExecutions);
  try {
    await new Promise((resolve) => setTimeout(resolve, 45));
    return await operation();
  } finally {
    activeExecutions -= 1;
  }
}

function textResult(text: string): CallToolResult {
  return { content: [{ type: "text", text }] };
}

function structuredResult(structuredContent: Record<string, unknown>): CallToolResult {
  return { ...textResult(JSON.stringify(structuredContent)), structuredContent };
}

function createFixtureMcpServer() {
  const server = new McpServer({ name: "Fusion test browser upstream", version: "1.0.0" });
  server.registerTool("browser_snapshot", {
    description: "Return a deterministic browser snapshot.",
    inputSchema: z.object({ depth: z.number().optional() }),
    outputSchema: z.object({
      page: z.string(),
      depth: z.number(),
      actions: z.array(z.record(z.string(), z.unknown())),
      maximumConcurrentExecutions: z.number(),
    }),
  }, async ({ depth = 0 }) => withTrackedExecution(async () => structuredResult({
    page: tabJourney ? await pages[activeTab].title() : "fusion-test-page",
    depth,
    actions,
    maximumConcurrentExecutions,
  })));

  server.registerTool("browser_mouse_click_xy", {
    description: "Record a deterministic coordinate click.",
    inputSchema: z.object({ x: z.number(), y: z.number(), button: z.string().optional() }),
    outputSchema: z.object({ clicked: z.boolean() }),
  }, async ({ x, y }) => {
    if (tabJourney) await pages[activeTab].mouse.click(x, y);
    if (x === 901) {
      actions.push({ kind: "slow-start" });
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
    if (x === 1) await new Promise((resolve) => setTimeout(resolve, 120));
    if (x === 13) throw new Error("deterministic click failure");
    actions.push({ kind: "click-point", x, y });
    return structuredResult({ clicked: true });
  });

  server.registerTool("browser_tabs", {
    description: "Return deterministic unstructured tab text.",
    inputSchema: z.object({ action: z.string(), index: z.number().optional() }),
  }, async ({ action, index }) => {
    if (tabJourney && action === "select" && index !== undefined && pages[index]) {
      activeTab = index;
      await new Promise<void>((resolve) => { finishTab = resolve; });
      return textResult(`Selected ${await pages[index].title()}`);
    }
    return textResult("### Open tabs\n- 0: (current) [Fusion test](https://example.com)");
  });

  server.registerTool("browser_mouse_wheel", {
    description: "Record a deterministic scroll.",
    inputSchema: z.object({ deltaX: z.number(), deltaY: z.number() }),
    outputSchema: z.object({ scrolled: z.boolean() }),
  }, async ({ deltaX, deltaY }) => {
    if (deltaY === 1477) {
      refuseTerminationOnce = true;
      loseTerminationOnce = true;
      await new Promise<void>((resolve) => {
        finishLostAction = resolve;
        fixtureResponse.getStore()?.destroy();
      });
      return structuredResult({ scrolled: false });
    }
    actions.push({ kind: "scroll", deltaX, deltaY });
    return structuredResult({ scrolled: true });
  });

  server.registerTool("browser_resize", {
    description: "Record a deterministic viewport resize.",
    inputSchema: z.object({ width: z.number(), height: z.number() }),
    outputSchema: z.object({ resized: z.boolean() }),
  }, async ({ width, height }) => {
    actions.push({ kind: "resize", width, height });
    return structuredResult({ resized: true });
  });

  server.registerTool("browser_take_screenshot", {
    description: "Return a deterministic image frame.",
    inputSchema: z.object({ type: z.string().optional(), scale: z.string().optional() }),
    outputSchema: z.object({
      captured: z.boolean(),
      content: z.array(z.object({ type: z.literal("image"), data: z.string(), mimeType: z.string() })),
    }),
  }, async () => withTrackedExecution(async () => {
    const captured = actions.push({ kind: "screenshot" }) > 0;
    const content = [{
      type: "image" as const,
      data: (tabJourney ? await pages[activeTab].screenshot({ type: "jpeg", quality: 70 }) : Buffer.from([1, 2, 3])).toString("base64"),
      mimeType: "image/jpeg",
    }];
    return { content, structuredContent: { captured, content } };
  }));

  server.registerTool("browser_evaluate", {
    description: "Set the synthetic browser context marker.",
    inputSchema: z.object({ function: z.string() }),
  }, async (input) => {
    const marker = input.function.match(/fusion:[a-f0-9]{64}:\d+/)?.[0] ?? "";
    if (tabJourney) {
      if (rejectTabMarker) throw new Error("Fixture marker rejected.");
      await openTabs();
      await pages[activeTab].evaluate((name) => { window.name = name; }, marker);
    }
    contextId ??= randomUUID();
    return textResult(marker);
  });
  return server;
}

const httpServer = createServer(async (request, response) => {
  const url = new URL(request.url ?? "/", `http://${request.headers.host ?? "localhost"}`);
  if (tabJourney && url.pathname === "/json/list") {
    response.writeHead(200, { "Content-Type": "application/json" });
    response.end(JSON.stringify((hideNativeTabs ? [] : pages).map((_, index) => ({
      id: String(index),
      type: "page",
      webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/page/${index}`,
    }))));
    return;
  }
  if (tabJourney && url.pathname.startsWith("/fixture-tab-frame/")) {
    const page = pages[Number(url.pathname.split("/").at(-1))];
    if (!page) { response.writeHead(404).end(); return; }
    response.writeHead(200, { "Content-Type": "image/jpeg" });
    response.end(await page.screenshot({ type: "jpeg", quality: 70 }));
    return;
  }
  if (tabJourney && url.pathname.startsWith("/fixture-tab/")) {
    const index = Number(url.pathname.split("/").at(-1));
    const title = tabNames[index];
    if (!title) { response.writeHead(404).end(); return; }
    response.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    response.end(`<!doctype html><title>${title}</title><body style="background:${index ? "lightblue" : "lightyellow"}"><button onclick="this.dataset.clicked='true'">${title}</button>`);
    return;
  }
  if (tabJourney && url.pathname === "/fixture-tab-progress") {
    response.writeHead(200, { "Content-Type": "application/json" });
    response.end(JSON.stringify({ waiting: Boolean(finishTab) }));
    return;
  }
  if (tabJourney && url.pathname === "/fixture-finish-tab" && request.method === "POST") {
    hideNativeTabs = url.searchParams.has("hideNative");
    rejectTabMarker = url.searchParams.has("rejectMarker");
    finishTab?.();
    finishTab = undefined;
    response.writeHead(204).end();
    return;
  }
  if (tabJourney && url.pathname === "/fixture-tab-input") {
    const clicked = await Promise.all(pages.map((page) => page.locator("button").getAttribute("data-clicked")));
    response.writeHead(200, { "Content-Type": "application/json" });
    response.end(JSON.stringify(tabNames[clicked.indexOf("true")] ?? null));
    return;
  }
  if (tabJourney && url.pathname === "/fixture-stop-tabs" && request.method === "POST") {
    await tabBrowser?.close();
    await tabProxy?.close();
    response.writeHead(204).end();
    return;
  }
  if (url.pathname === "/json/version") {
    response.writeHead(200, { "Content-Type": "application/json" });
    response.end(JSON.stringify({ webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/browser/fixture` }));
    return;
  }
  if (url.pathname === "/fixture-dispose-context" && request.method === "POST") {
    contextId = undefined;
    finishLostAction?.();
    finishLostAction = undefined;
    response.writeHead(204).end();
    return;
  }
  if (url.pathname === "/healthz") {
    response.writeHead(200, { "Content-Type": "application/json" });
    response.end(JSON.stringify({ ready: true }));
    return;
  }
  if (url.pathname === "/fixture-page") {
    response.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    response.end(`<!doctype html><title>Browser fixture</title><main data-queued-effects="${actions.filter(({ deltaY }) => deltaY === 1337).length}">Fixture page</main>`);
    return;
  }
  if (url.pathname === "/fixture-progress") {
    response.writeHead(200, { "Content-Type": "application/json" });
    response.end(JSON.stringify({ slowStarted: actions.some(({ kind }) => kind === "slow-start") }));
    return;
  }
  if (url.pathname !== "/mcp") {
    response.writeHead(404).end();
    return;
  }
  if (request.method === "DELETE" && refuseTerminationOnce) {
    refuseTerminationOnce = false;
    response.writeHead(405).end();
    return;
  }
  const sessionId = request.headers["mcp-session-id"];
  if (request.method === "DELETE" && typeof sessionId === "string") {
    if (retiredSessions.has(sessionId)) {
      response.writeHead(404).end("Session not found");
      return;
    }
    if (loseTerminationOnce) {
      loseTerminationOnce = false;
      retiredSessions.add(sessionId);
      response.destroy();
      return;
    }
    contextId = undefined;
  }
  let transport = typeof sessionId === "string" ? sessions.get(sessionId) : undefined;
  if (!transport) {
    if (typeof sessionId === "string") {
      response.writeHead(404).end("Session not found");
      return;
    }
    // The recovery journey needs a real upstream session and DELETE acknowledgement.
    const newTransport = new StreamableHTTPServerTransport({
      sessionIdGenerator: randomUUID,
      enableJsonResponse: true,
      onsessioninitialized: (id) => { sessions.set(id, newTransport); },
      onsessionclosed: (id) => { sessions.delete(id); },
    });
    await createFixtureMcpServer().connect(newTransport);
    transport = newTransport;
  }
  await fixtureResponse.run(response, () => transport.handleRequest(request, response));
});

const cdp = new WebSocketServer({ server: httpServer });
cdp.on("connection", (socket, request) => socket.on("message", async (bytes) => {
  const { id, method } = JSON.parse(bytes.toString()) as { id: number; method: string };
  const page = request.url?.startsWith("/devtools/page/") ? pages[Number(request.url.split("/").at(-1))] : undefined;
  try {
    let result: unknown = {};
    if (method === "Target.getBrowserContexts") result = { browserContextIds: contextId ? [contextId] : [] };
    if (page && method === "Runtime.evaluate") result = { result: { value: await page.evaluate(() => window.name) } };
    if (page && method === "Page.captureScreenshot") {
      result = { data: (await page.screenshot({ type: "jpeg", quality: 70 })).toString("base64") };
    }
    if (page && method === "Page.getLayoutMetrics") result = { cssVisualViewport: { clientWidth: 640, clientHeight: 480 } };
    socket.send(JSON.stringify({ id, result }));
  } catch {
    socket.send(JSON.stringify({ id, error: { message: "Fixture page operation failed." } }));
  }
}));

httpServer.listen(port, "127.0.0.1");
