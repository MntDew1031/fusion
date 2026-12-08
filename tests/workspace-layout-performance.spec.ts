import { expect, type Page, type Route, type TestInfo } from "@playwright/test";
import { test } from "./local-network-fixture";
import type {
  BrowserPerformanceSample as PerformanceSample,
  BrowserPerformanceSnapshot,
} from "@/lib/browser-performance-diagnostics";
import type {
  RenderCommitDiagnostics,
  RenderDiagnosticSurface as DiagnosticSurface,
} from "@/lib/render-commit-diagnostics";
import type { ChatRenderMetric, ChatStreamPaintMetric } from "@/lib/chat-render-metrics";

type PaneKind = "ide" | "chat" | "browser" | "ide-secondary" | "chat-secondary";
interface BrowserAction {
  readonly action: string;
  readonly x?: number;
  readonly y?: number;
}

interface LayoutResult {
  readonly name: string;
  readonly panes: readonly PaneKind[];
  readonly transitionMs: number;
  readonly browser?: {
    readonly samples: readonly PerformanceSample[];
    readonly p50: BrowserPerformanceSnapshot["p50"];
    readonly p95: BrowserPerformanceSnapshot["p95"];
    readonly directClickP50Ms: number;
    readonly directClickP95Ms: number;
    readonly exactClickMaxErrorPx: number;
  };
  readonly renderDelta: Partial<Record<DiagnosticSurface, number>>;
  readonly cls: number;
}

declare global {
  interface Window {
    __FUSION_BROWSER_PERFORMANCE__?: Record<string, BrowserPerformanceSnapshot>;
    __FUSION_CHAT_RENDER_METRICS__?: ChatRenderMetric[];
    __FUSION_CHAT_STREAM_PAINTS__?: ChatStreamPaintMetric[];
    __fusionCls?: number;
  }
}

const raster = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+Xv5qAAAAAElFTkSuQmCC",
  "base64",
);
const BROWSER_INPUT_ACK_P95_BUDGET_MS = 100;
const BROWSER_INPUT_TO_PAINT_P95_BUDGET_MS = 250;
const EXACT_CLICK_ERROR_BUDGET_PX = 2;
const LAYOUT_SHIFT_BUDGET = 0.1;
const CHAT_INPUT_ACK_BUDGET_MS = 100;
const CHAT_STREAM_EVENT_TO_PAINT_P95_BUDGET_MS = 50;

function percentile(values: readonly number[], ratio: number): number {
  const ordered = [...values].sort((left, right) => left - right);
  if (ordered.length === 0) return 0;
  return ordered[Math.min(ordered.length - 1, Math.max(0, Math.ceil(ordered.length * ratio) - 1))] ?? 0;
}

function browserMetrics(snapshots: Record<string, BrowserPerformanceSnapshot> | undefined): BrowserPerformanceSnapshot {
  const samples = Object.values(snapshots ?? {}).flatMap((snapshot) => snapshot.samples);
  const metrics: PerformanceSample["metric"][] = ["input-ack", "input-to-paint", "frame-ready", "long-task"];
  const p50: BrowserPerformanceSnapshot["p50"] = {};
  const p95: BrowserPerformanceSnapshot["p95"] = {};
  for (const metric of metrics) {
    const values = samples.filter((sample) => sample.metric === metric).map((sample) => sample.valueMs);
    if (values.length > 0) {
      p50[metric] = percentile(values, 0.5);
      p95[metric] = percentile(values, 0.95);
    }
  }
  return { samples, p50, p95 };
}

function commitCounts(diagnostics: RenderCommitDiagnostics | undefined): Partial<Record<DiagnosticSurface, number>> {
  return Object.fromEntries(
    Object.entries(diagnostics?.surfaces ?? {}).map(([surface, entry]) => [surface, entry?.commits ?? 0]),
  );
}

function commitDelta(
  before: Partial<Record<DiagnosticSurface, number>>,
  after: Partial<Record<DiagnosticSurface, number>>,
): Partial<Record<DiagnosticSurface, number>> {
  const surfaces = new Set([...Object.keys(before), ...Object.keys(after)] as DiagnosticSurface[]);
  return Object.fromEntries([...surfaces].map((surface) => [surface, (after[surface] ?? 0) - (before[surface] ?? 0)]));
}

async function waitForRenderCommitQuiet(
  page: Page,
  surfaces: readonly DiagnosticSurface[],
  quietWindowMs = 750,
  timeoutMs = 8_000,
): Promise<void> {
  const startedAt = Date.now();
  let stableSince = Date.now();
  let previous = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));

  while (Date.now() - startedAt < timeoutMs) {
    await page.waitForTimeout(50);
    const current = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
    const changed = surfaces.some((surface) => (current[surface] ?? 0) !== (previous[surface] ?? 0));
    if (changed) {
      stableSince = Date.now();
      previous = current;
      continue;
    }
    if (Date.now() - stableSince >= quietWindowMs) return;
  }

  throw new Error(`Render commits did not settle for ${surfaces.join(", ")}`);
}

async function installBrowserFixture(page: Page, actions: BrowserAction[]): Promise<void> {
  let revision = 1;
  const viewport = { width: 1_280, height: 720 };
  await page.route("**/api/browser**", async (route: Route) => {
    const request = route.request();
    const url = new URL(request.url());
    const view = url.searchParams.get("view");

    if (url.pathname.endsWith("/audit")) {
      await route.fulfill({
        contentType: "application/json",
        body: JSON.stringify({
          events: [],
          limits: { retentionDays: 30, maxEventsPerOwner: 500 },
          replayMode: "read-only",
          redaction: "Content-free test fixture",
        }),
      });
      return;
    }

    if (request.method() === "POST") {
      const action = request.postDataJSON() as BrowserAction;
      actions.push(action);
      revision += 1;
      await new Promise((resolve) => setTimeout(resolve, 8));
      await route.fulfill({
        contentType: "application/json",
        body: JSON.stringify({
          ok: true,
          deferred: true,
          updatedAt: new Date().toISOString(),
          control: { mode: "shared", expiresAt: null, remainingSeconds: 0 },
        }),
      });
      return;
    }

    if (view === "stream") {
      await route.fulfill({ status: 503, contentType: "application/json", body: JSON.stringify({ error: "Fixture uses recovery frames." }) });
      return;
    }

    if (view === "frame") {
      await new Promise((resolve) => setTimeout(resolve, 12));
      await route.fulfill({
        contentType: "image/png",
        headers: {
          "Cache-Control": "private, no-store",
          "X-Fusion-Frame-Revision": String(revision),
          "X-Fusion-Viewport-Width": String(viewport.width),
          "X-Fusion-Viewport-Height": String(viewport.height),
        },
        body: raster,
      });
      return;
    }

    if (view === "receipt") {
      await route.fulfill({
        contentType: "application/json",
        body: JSON.stringify({
          receipt: {
            id: url.searchParams.get("actionId") ?? "fixture",
            kind: "click-point",
            status: "succeeded",
            queuedAt: new Date().toISOString(),
            startedAt: new Date().toISOString(),
            completedAt: new Date().toISOString(),
            queueDepth: 0,
            coalescedCount: 0,
            error: null,
          },
        }),
      });
      return;
    }

    const state = {
      title: "Performance fixture",
      url: "https://example.com/",
      screenshot: view === "metadata" ? undefined : `data:image/png;base64,${raster.toString("base64")}`,
      viewport: view === "metadata" ? undefined : viewport,
      frameRevision: revision,
      updatedAt: new Date().toISOString(),
      control: { mode: "shared", expiresAt: null, remainingSeconds: 0 },
      tabs: [{ index: 0, active: true, title: "Performance fixture", url: "https://example.com/" }],
      targets: [],
    };
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(state) });
  });
}

async function installStreamingChatFixture(page: Page): Promise<void> {
  await page.addInitScript(() => {
    window.__FUSION_CHAT_RENDER_METRICS__ = [];
    window.__FUSION_CHAT_STREAM_PAINTS__ = [];
    window.addEventListener("fusion:chat-render-metric", (event) => {
      window.__FUSION_CHAT_RENDER_METRICS__?.push((event as CustomEvent<ChatRenderMetric>).detail);
    });
    window.addEventListener("fusion:chat-stream-paint", (event) => {
      window.__FUSION_CHAT_STREAM_PAINTS__?.push((event as CustomEvent<ChatStreamPaintMetric>).detail);
    });
    const nativeFetch = window.fetch.bind(window);
    window.fetch = async (input, init) => {
      const requestUrl = typeof input === "string"
        ? input
        : input instanceof URL
          ? input.toString()
          : input.url;
      const method = (init?.method ?? (input instanceof Request ? input.method : "GET")).toUpperCase();
      if (!requestUrl.endsWith("/api/chat") || method !== "POST") return nativeFetch(input, init);

      const encoder = new TextEncoder();
      const stream = new ReadableStream<Uint8Array>({
        start(controller) {
          const push = (event: unknown) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
          push({ type: "start", messageId: "stream-isolation-assistant" });
          push({ type: "text-start", id: "answer" });
          let index = 0;
          const timer = window.setInterval(() => {
            push({ type: "text-delta", id: "answer", delta: `stream-${String(index).padStart(2, "0")}\n\n` });
            index += 1;
            if (index < 80) return;
            window.clearInterval(timer);
            push({ type: "text-end", id: "answer" });
            push({ type: "finish", finishReason: "stop" });
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            controller.close();
          }, 30);
        },
      });
      return new Response(stream, {
        status: 200,
        headers: {
          "content-type": "text/event-stream",
          "x-vercel-ai-ui-message-stream": "v1",
        },
      });
    };
  });
}

async function chooseLayout(page: Page, label: RegExp, expectedPanes: readonly PaneKind[]): Promise<number> {
  await page.getByLabel("Arrange workspace panes").click();
  const menu = page.getByRole("dialog", { name: "Workspace pane layout" });
  const target = menu.getByRole("button", { name: label });
  const transitionMs = await target.evaluate((button, panes) => new Promise<number>((resolve, reject) => {
    const startedAt = performance.now();
    const surface = document.querySelector<HTMLElement>(".workspace-surface");
    if (!surface) {
      reject(new Error("Workspace surface is missing"));
      return;
    }
    const settled = () => {
      const rendered = [...surface.querySelectorAll<HTMLElement>("[data-pane-kind]")]
        .map((pane) => pane.dataset.paneKind)
        .filter(Boolean);
      return rendered.length === panes.length && panes.every((pane) => rendered.includes(pane));
    };
    const observer = new MutationObserver(() => {
      if (!settled()) return;
      observer.disconnect();
      clearTimeout(timer);
      resolve(Math.round(performance.now() - startedAt));
    });
    const timer = window.setTimeout(() => {
      observer.disconnect();
      reject(new Error(`Layout did not settle on ${panes.join(", ")}`));
    }, 4_000);
    observer.observe(surface, { childList: true, subtree: true, attributes: true, attributeFilter: ["class", "style"] });
    (button as HTMLButtonElement).click();
    if (settled()) {
      observer.disconnect();
      clearTimeout(timer);
      resolve(Math.round(performance.now() - startedAt));
    }
  }), [...expectedPanes]);
  await expect(page.locator(".workspace-surface")).toHaveAttribute("class", new RegExp(`pane-count-${expectedPanes.length}`));
  for (const kind of expectedPanes) await expect(page.locator(`[data-pane-kind='${kind}']`)).toBeVisible();
  return transitionMs;
}

async function exerciseBrowserLayout(
  page: Page,
  actions: BrowserAction[],
  name: string,
  panes: readonly PaneKind[],
  label: RegExp,
): Promise<LayoutResult> {
  const transitionMs = await chooseLayout(page, label, panes);
  const browser = page.getByLabel("Shared agent browser");
  const rasterImage = browser.getByRole("img", { name: /Live browser view/ });
  await expect(rasterImage).toBeVisible();
  await expect.poll(async () => rasterImage.evaluate((image) => (image as HTMLImageElement).naturalWidth)).toBeGreaterThan(0);
  // Mounting or resizing a browser pane intentionally emits one viewport
  // action and recovery paint. Keep that layout work outside the direct-input
  // window so its frame cannot be mistaken for click latency.
  const settleSurfaces: DiagnosticSurface[] = ["workspace-root", "browser"];
  const siblingSurfaces: DiagnosticSurface[] = [];
  if (panes.includes("chat")) siblingSurfaces.push("primary-chat");
  if (panes.includes("ide")) {
    siblingSurfaces.push(
      "primary-ide-activity",
      "primary-ide-explorer",
      "primary-ide-source-control",
      "primary-ide-header",
      "primary-ide-problems",
      "primary-ide-status",
      "primary-ide-terminal",
      "primary-editor",
    );
  }
  await waitForRenderCommitQuiet(page, [...settleSurfaces, ...siblingSurfaces]);
  // The preset click intentionally replaces and resizes panes. Measure CLS
  // only after that requested transition has settled so the budget captures
  // unstable browser input/rendering, not the layout change itself.
  await page.evaluate(() => {
    window.__FUSION_BROWSER_PERFORMANCE__ = {};
    window.__fusionCls = 0;
  });
  const before = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
  const actionStart = actions.length;
  const clickStart = actions.filter((action) => action.action === "click-point").length;

  const clickFractions = [0.18, 0.31, 0.44, 0.57, 0.69, 0.76, 0.38, 0.63] as const;
  for (const [index, fraction] of clickFractions.entries()) {
    const bounds = await rasterImage.boundingBox();
    if (!bounds) throw new Error(`${name} browser raster has no bounds`);
    const x = bounds.width * fraction;
    const y = bounds.height * (0.24 + (index % 4) * 0.14);
    await rasterImage.click({ position: { x, y } });
    await expect.poll(
      () => actions.filter((action) => action.action === "click-point").length,
      { timeout: 4_000 },
    ).toBeGreaterThan(clickStart + index);
    await expect.poll(async () => {
      const ledger = await page.evaluate(() => window.__FUSION_BROWSER_PERFORMANCE__);
      return browserMetrics(ledger).samples.filter((sample) => sample.metric === "input-to-paint" && sample.kind === "click-point").length;
    }, { timeout: 4_000 }).toBeGreaterThan(index);
    await expect.poll(async () => {
      const ledger = await page.evaluate(() => window.__FUSION_BROWSER_PERFORMANCE__);
      return browserMetrics(ledger).samples.filter((sample) => sample.metric === "input-ack" && sample.kind === "click-point").length;
    }, { timeout: 4_000 }).toBeGreaterThan(index);
  }

  const snapshots = await page.evaluate(() => window.__FUSION_BROWSER_PERFORMANCE__);
  const metrics = browserMetrics(snapshots);
  const after = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
  const clicks = actions.slice(actionStart).filter((action) => action.action === "click-point");
  const bounds = await rasterImage.boundingBox();
  if (!bounds) throw new Error(`${name} browser raster disappeared`);
  const errors = clicks.map((action, index) => {
    const fraction = clickFractions[index] ?? 0;
    const expectedX = Math.round(1_280 * fraction);
    const expectedY = Math.round(720 * (0.24 + (index % 4) * 0.14));
    return Math.max(Math.abs((action.x ?? 0) - expectedX), Math.abs((action.y ?? 0) - expectedY));
  });
  const exactClickMaxErrorPx = Math.max(0, ...errors);
  const directClickPaintValues = metrics.samples
    .filter((sample) => sample.metric === "input-to-paint" && sample.kind === "click-point")
    .map((sample) => sample.valueMs);
  const directClickP50Ms = percentile(directClickPaintValues, 0.5);
  const directClickP95Ms = percentile(directClickPaintValues, 0.95);

  expect(metrics.samples.filter((sample) => sample.metric === "input-ack" && sample.kind === "click-point")).toHaveLength(clickFractions.length);
  expect(directClickPaintValues).toHaveLength(clickFractions.length);
  expect(metrics.p95["input-ack"] ?? Number.POSITIVE_INFINITY).toBeLessThanOrEqual(BROWSER_INPUT_ACK_P95_BUDGET_MS);
  expect(directClickP95Ms).toBeLessThanOrEqual(BROWSER_INPUT_TO_PAINT_P95_BUDGET_MS);
  expect(exactClickMaxErrorPx).toBeLessThanOrEqual(EXACT_CLICK_ERROR_BUDGET_PX);

  const renderDelta = commitDelta(before, after);
  for (const surface of siblingSurfaces) {
    expect(renderDelta[surface] ?? 0, `${name} browser input rerendered ${surface}`).toBe(0);
  }

  return {
    name,
    panes,
    transitionMs,
    browser: {
      samples: metrics.samples,
      p50: metrics.p50,
      p95: metrics.p95,
      directClickP50Ms,
      directClickP95Ms,
      exactClickMaxErrorPx,
    },
    renderDelta,
    cls: await page.evaluate(() => window.__fusionCls ?? 0),
  };
}

test("records browser latency, exact clicks, and sibling isolation across all six required layouts", async ({ page }, testInfo: TestInfo) => {
  const actions: BrowserAction[] = [];
  await installBrowserFixture(page, actions);
  await page.setViewportSize({ width: 1_440, height: 900 });
  await page.addInitScript(() => {
    window.__fusionCls = 0;
    new PerformanceObserver((list) => {
      for (const entry of list.getEntries() as Array<PerformanceEntry & { value: number; hadRecentInput: boolean }>) {
        if (!entry.hadRecentInput) window.__fusionCls = (window.__fusionCls ?? 0) + entry.value;
      }
    }).observe({ type: "layout-shift", buffered: true });
  });
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toBeVisible();

  const results: LayoutResult[] = [];
  results.push(await exerciseBrowserLayout(page, actions, "Browser only", ["browser"], /Full-width research/));
  results.push(await exerciseBrowserLayout(page, actions, "Browser + Chat", ["chat", "browser"], /Browser \+ chat/));
  results.push(await exerciseBrowserLayout(page, actions, "Browser + IDE", ["ide", "browser"], /Code \+ browser/));
  results.push(await exerciseBrowserLayout(page, actions, "All three", ["ide", "chat", "browser"], /All three/));

  const twoChatsMs = await chooseLayout(page, /Two chats/, ["chat", "chat-secondary"]);
  await waitForRenderCommitQuiet(page, ["workspace-root", "primary-chat", "secondary-chat"]);
  await page.evaluate(() => { window.__fusionCls = 0; });
  const twoChatsBefore = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
  const secondaryChat = page.getByRole("textbox", { name: "Message second Fusion chat" });
  await secondaryChat.fill("render isolation probe");
  await secondaryChat.press("ControlOrMeta+A");
  await secondaryChat.press("Backspace");
  const twoChatsAfter = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
  results.push({
    name: "Two Chats",
    panes: ["chat", "chat-secondary"],
    transitionMs: twoChatsMs,
    renderDelta: commitDelta(twoChatsBefore, twoChatsAfter),
    cls: await page.evaluate(() => window.__fusionCls ?? 0),
  });

  const twoEditorsMs = await chooseLayout(page, /Two editors/, ["ide", "ide-secondary"]);
  await waitForRenderCommitQuiet(page, ["workspace-root", "primary-editor", "secondary-editor"]);
  await page.evaluate(() => { window.__fusionCls = 0; });
  const twoEditorsBefore = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
  await page.getByLabel("Second IDE pane").click();
  const twoEditorsAfter = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
  results.push({
    name: "Two IDEs",
    panes: ["ide", "ide-secondary"],
    transitionMs: twoEditorsMs,
    renderDelta: commitDelta(twoEditorsBefore, twoEditorsAfter),
    cls: await page.evaluate(() => window.__fusionCls ?? 0),
  });

  for (const result of results) {
    expect(result.transitionMs, `${result.name} layout transition exceeded immediate feedback budget`).toBeLessThanOrEqual(100);
    expect(result.cls, `${result.name} cumulative layout shift exceeded budget`).toBeLessThanOrEqual(LAYOUT_SHIFT_BUDGET);
  }

  await testInfo.attach("workspace-layout-performance.json", {
    body: JSON.stringify({
      budgets: {
        browserInputAckP95Ms: BROWSER_INPUT_ACK_P95_BUDGET_MS,
        browserInputToPaintP95Ms: BROWSER_INPUT_TO_PAINT_P95_BUDGET_MS,
        exactClickErrorPx: EXACT_CLICK_ERROR_BUDGET_PX,
        cumulativeLayoutShift: LAYOUT_SHIFT_BUDGET,
        layoutTransitionMs: 100,
      },
      results,
    }, null, 2),
    contentType: "application/json",
  });
});

test("keeps Monaco and primary IDE chrome isolated during an active chat stream", async ({ page }, testInfo: TestInfo) => {
  await installStreamingChatFixture(page);
  await page.setViewportSize({ width: 1_440, height: 900 });
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toBeVisible();
  await chooseLayout(page, /Code \+ chat/, ["ide", "chat"]);

  const ideSurfaces: DiagnosticSurface[] = [
    "primary-ide-activity",
    "primary-ide-explorer",
    "primary-ide-source-control",
    "primary-ide-header",
    "primary-ide-problems",
    "primary-ide-status",
    "primary-ide-terminal",
    "primary-editor",
  ];
  // Workspace hydration can finish source-control discovery shortly after the
  // pane preset mounts. Keep that independent initialization outside the
  // streaming window so this assertion measures chat-driven invalidation.
  await waitForRenderCommitQuiet(page, ["workspace-root", "primary-chat", ...ideSurfaces], 2_500);
  const before = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));

  const composer = page.getByRole("textbox", { name: "Message Fusion" });
  await composer.fill("Stream without invalidating the editor");
  await composer.press("Enter");
  await expect(page.getByText("stream-10", { exact: false })).toBeVisible();
  await expect(page.getByText("stream-79", { exact: false })).not.toBeVisible();
  const transcript = page.locator(".chat-surface .message-list");
  await expect.poll(async () => transcript.evaluate((element) => element.scrollHeight - element.clientHeight)).toBeGreaterThan(100);
  await transcript.evaluate((element) => {
    element.scrollTop = 0;
    element.dispatchEvent(new Event("scroll", { bubbles: true }));
  });
  const detachedScrollTop = await transcript.evaluate((element) => element.scrollTop);
  const during = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));
  await expect(page.getByText("stream-79", { exact: false })).toBeVisible();
  await expect.poll(async () => transcript.evaluate((element) => element.scrollTop)).toBeLessThanOrEqual(detachedScrollTop + 1);
  const after = commitCounts(await page.evaluate(() => window.__FUSION_RENDER_COMMITS__));

  const duringDelta = commitDelta(before, during);
  const finalDelta = commitDelta(before, after);
  for (const surface of ideSurfaces) {
    expect(duringDelta[surface] ?? 0, `active stream rerendered ${surface}`).toBe(0);
    expect(finalDelta[surface] ?? 0, `completed stream rerendered ${surface}`).toBe(0);
  }
  expect(finalDelta["primary-chat"] ?? 0, "the chat surface should commit while streaming").toBeGreaterThan(0);

  const chatMetrics = await page.evaluate(() => window.__FUSION_CHAT_RENDER_METRICS__ ?? []);
  const streamPaints = await page.evaluate(() => window.__FUSION_CHAT_STREAM_PAINTS__ ?? []);
  const paintedRequest = chatMetrics.findLast((metric) => metric.outcome === "painted");
  expect(paintedRequest?.acknowledgedAt, "chat request did not publish an acknowledgement timestamp").not.toBeNull();
  const inputAckMs = (paintedRequest?.acknowledgedAt ?? Number.POSITIVE_INFINITY) - (paintedRequest?.submittedAt ?? 0);
  expect(inputAckMs, "chat input acknowledgement exceeded budget").toBeLessThanOrEqual(CHAT_INPUT_ACK_BUDGET_MS);
  expect(streamPaints.length, "stream did not publish enough event-to-paint samples").toBeGreaterThanOrEqual(40);
  const streamEventToPaintP95 = percentile(streamPaints.map((sample) => sample.valueMs), 0.95);
  expect(streamEventToPaintP95, "chat stream event-to-paint p95 exceeded budget").toBeLessThanOrEqual(CHAT_STREAM_EVENT_TO_PAINT_P95_BUDGET_MS);

  await testInfo.attach("active-stream-pane-isolation.json", {
    body: JSON.stringify({
      budgets: {
        inputAcknowledgementMs: CHAT_INPUT_ACK_BUDGET_MS,
        streamEventToPaintP95Ms: CHAT_STREAM_EVENT_TO_PAINT_P95_BUDGET_MS,
      },
      inputAckMs,
      streamEventToPaintP95,
      streamPaintSampleCount: streamPaints.length,
      detachedScrollTop,
      duringDelta,
      finalDelta,
    }, null, 2),
    contentType: "application/json",
  });
});
