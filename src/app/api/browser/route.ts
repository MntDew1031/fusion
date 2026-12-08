import { after, NextResponse } from "next/server";
import { z } from "zod";
import {
  executeBrowserDirectPointerClick,
  executeBrowserMcpTool,
  resetBrowserMcpSession,
} from "@/lib/browser-mcp-runtime";
import { BrowserActionQueueFullError, type BrowserQueuedAction } from "@/lib/browser-action-queue";
import {
  BrowserControlBusyError,
  BrowserRecoveryRequiredError,
  readBrokerBrowserControl,
  updateBrokerBrowserControl,
  enqueueBrokerBrowserAction,
  invalidateBrokerBrowserFrame,
  readBrokerBrowserActionReceipt,
  readBrokerBrowserFrame,
  resetBrokerBrowserSession,
} from "@/lib/browser-broker-client";
import { AdminControlError, assertCapabilityAvailable, readIncidentControls } from "@/lib/admin-observability";
import { resolveBrowserNavigation } from "@/lib/browser-navigation";
import { recordBrowserAuditEvent, sanitizeBrowserAuditLocation } from "@/lib/browser-audit";
import { assertBrowserDestinationAllowed } from "@/lib/browser-network-policy";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { browserToolText } from "@/lib/browser-tool-result";
import { browserSessionContinuity, type BrowserSessionIdentity } from "@/lib/browser-session-continuity";
import { ChatServerError, resolveBrowserChatWorkspace } from "@/lib/chat-server-assignment";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";

export const runtime = "nodejs";

const sessionSchema = z.object({
  threadId: z.string().trim().min(1).max(320),
  workspaceKey: z.string().trim().min(1).max(320),
});
const deferredSessionSchema = sessionSchema.extend({ deferState: z.boolean().optional() });
const rasterGestureSchema = deferredSessionSchema.extend({ frameTarget: z.uuid().optional() });

const browserViewSchema = z.enum(["full", "frame", "stream", "metadata", "receipt"]);
const browserActionIdSchema = z.string().trim().regex(/^[a-f0-9]{24}$/);
const receiptWaitSchema = z.coerce.number().int().min(0).max(30_000).catch(0);

const actionSchema = z.discriminatedUnion("action", [
  deferredSessionSchema.extend({ action: z.literal("navigate"), url: z.string().trim().min(1).max(2_048) }),
  deferredSessionSchema.extend({ action: z.literal("back") }),
  deferredSessionSchema.extend({ action: z.literal("forward") }),
  deferredSessionSchema.extend({ action: z.literal("reload") }),
  deferredSessionSchema.extend({ action: z.literal("click"), target: z.string().trim().min(1).max(120) }),
  rasterGestureSchema.extend({ action: z.literal("click-point"), x: z.number().int().min(0).max(16_384), y: z.number().int().min(0).max(16_384) }),
  deferredSessionSchema.extend({ action: z.literal("type"), target: z.string().trim().min(1).max(120), text: z.string().max(20_000), submit: z.boolean().default(false) }),
  deferredSessionSchema.extend({ action: z.literal("press"), key: z.string().trim().min(1).max(80) }),
  rasterGestureSchema.extend({ action: z.literal("scroll"), deltaX: z.number().int().min(-4_000).max(4_000).default(0), deltaY: z.number().int().min(-4_000).max(4_000) }),
  deferredSessionSchema.extend({ action: z.literal("resize"), width: z.number().int().min(320).max(2_560), height: z.number().int().min(240).max(1_600) }),
  deferredSessionSchema.extend({ action: z.literal("tab"), tabAction: z.enum(["new", "close", "select"]), index: z.number().int().min(0).max(100).optional(), url: z.string().trim().max(2_048).optional() }),
  deferredSessionSchema.extend({ action: z.literal("claim-control"), durationMinutes: z.number().int().min(1).max(30).default(10) }),
  deferredSessionSchema.extend({ action: z.literal("release-control") }),
  deferredSessionSchema.extend({ action: z.literal("reconnect") }),
]);

type BrowserAction = z.infer<typeof actionSchema>;

type BrowserTarget = { ref: string; label: string; x: number; y: number; width: number; height: number };

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

function parseTargets(snapshot: string): BrowserTarget[] {
  const targets: BrowserTarget[] = [];
  for (const line of snapshot.split("\n")) {
    const ref = line.match(/\[ref=([^\]]+)\]/)?.[1];
    const box = line.match(/\[box=(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?),(\d+(?:\.\d+)?),(\d+(?:\.\d+)?)\]/);
    if (!ref || !box) continue;
    const interactive = /\b(button|link|textbox|checkbox|radio|combobox|option|slider|spinbutton|searchbox|menuitem|tab)\b|\[cursor=pointer\]/i.test(line);
    if (!interactive) continue;
    const label = line.replace(/^\s*[-:]?\s*/, "").replace(/\s*\[[^\]]+\]/g, "").trim().slice(0, 180) || ref;
    targets.push({ ref, label, x: Number(box[1]), y: Number(box[2]), width: Number(box[3]), height: Number(box[4]) });
  }
  return targets.filter((target) => target.width > 0 && target.height > 0);
}

function parsePage(snapshot: string) {
  return {
    url: snapshot.match(/- Page URL:\s*(.+)/)?.[1]?.trim() ?? "about:blank",
    title: snapshot.match(/- Page Title:\s*(.+)/)?.[1]?.trim() ?? "New tab",
  };
}

function parseTabs(value: string) {
  return value.split("\n").flatMap((line) => {
    const match = line.match(/-\s+(\d+):\s+(\(current\)\s+)?\[([^\]]*)\]\(([^)]*)\)/);
    return match ? [{ index: Number(match[1]), active: Boolean(match[2]), title: match[3] || "New tab", url: match[4] }] : [];
  });
}

function actionLabel(action: BrowserAction) {
  switch (action.action) {
    case "navigate": return "Navigated the browser";
    case "back": return "Went back";
    case "forward": return "Went forward";
    case "reload": return "Reloaded the page";
    case "click": return "Clicked a page control";
    case "click-point": return "Clicked the live page";
    case "type": return "Entered text (content redacted)";
    case "press": return "Pressed a browser key";
    case "scroll": return "Scrolled the page";
    case "resize": return "Resized the browser viewport";
    case "tab": return `${action.tabAction === "new" ? "Opened" : action.tabAction === "close" ? "Closed" : "Selected"} a browser tab`;
    case "claim-control": return "Took browser control";
    case "release-control": return "Returned browser control";
    case "reconnect": return "Reconnected the browser session";
  }
}

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) throw new Error("Browser access requires a signed-in Fusion identity.");
  return getServerResourceId();
}

async function semanticPayload(ownerId: string, threadId: string, workspaceKey: string, snapshotResult: unknown, tabsResult: unknown) {
  const snapshot = browserToolText(snapshotResult);
  return {
    ...parsePage(snapshot),
    targets: parseTargets(snapshot),
    tabs: parseTabs(browserToolText(tabsResult)),
    control: (await readBrokerBrowserControl({ ownerId, threadId, workspaceKey })).control,
    updatedAt: new Date().toISOString(),
  };
}

async function semanticState(ownerId: string, threadId: string, workspaceKey: string) {
  // Playwright MCP lazily creates its first page. Never ask two tools to do
  // that simultaneously: the race can create several blank tabs in one
  // browser session. Snapshot establishes the page before tabs are queried.
  const identity: BrowserSessionIdentity = { ownerId, threadId, workspaceKey };
  const readSemanticPayload = async () => {
    const snapshotResult = await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_snapshot", { depth: 14, boxes: true });
    const tabsResult = await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_tabs", { action: "list" });
    return semanticPayload(ownerId, threadId, workspaceKey, snapshotResult, tabsResult);
  };
  const semantic = await readSemanticPayload();
  const restored = await browserSessionContinuity.restore(identity, semantic.url, async (url) => {
    const destination = assertBrowserDestinationAllowed(url);
    await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_navigate", { url: destination.href });
    await invalidateFrame(ownerId, threadId, workspaceKey);
  });
  return restored ? readSemanticPayload() : semantic;
}

function invalidateFrame(ownerId: string, threadId: string, workspaceKey: string) {
  return invalidateBrokerBrowserFrame({ ownerId, threadId, workspaceKey });
}

async function state(ownerId: string, threadId: string, workspaceKey: string) {
  // Boot chrome and semantic controls first. The client opens the broker's
  // binary frame stream only after this succeeds, which keeps the initial JSON
  // small and prevents a screenshot capture from delaying or poisoning boot.
  const semantic = await semanticState(ownerId, threadId, workspaceKey);
  return {
    ...semantic,
    screenshot: null,
    frameRevision: 0,
  };
}

async function bootState(ownerId: string, threadId: string, workspaceKey: string) {
  return {
    title: "New tab",
    url: "about:blank",
    targets: [] as BrowserTarget[],
    tabs: [{ index: 0, active: true, title: "New tab", url: "about:blank" }],
    control: (await readBrokerBrowserControl({ ownerId, threadId, workspaceKey })).control,
    updatedAt: new Date().toISOString(),
    screenshot: null,
    frameRevision: 0,
  };
}

async function resetSharedBrowserSession(ownerId: string, threadId: string, workspaceKey: string) {
  // The web MCP client and the broker-owned Chromium session have independent
  // lifecycles. Reset both so a stale upstream transport cannot survive a UI
  // reconnect or poison every subsequent pane boot for the same identity.
  await resetBrowserMcpSession(ownerId, threadId, workspaceKey);
  return resetBrokerBrowserSession({ ownerId, threadId, workspaceKey });
}

export async function GET(request: Request) {
  try {
    const url = new URL(request.url);
    const session = sessionSchema.parse({ threadId: url.searchParams.get("threadId"), workspaceKey: url.searchParams.get("workspaceKey") });
    const view = browserViewSchema.catch("full").parse(url.searchParams.get("view") ?? "full");
    const ownerId = await authorize();
    if (!webCodeWorkspaceEnabled()) session.workspaceKey = await resolveBrowserChatWorkspace(ownerId, session.threadId, session.workspaceKey);
    const startedAt = performance.now();
    if (view === "stream") {
      // 0.17.27 replaced the indefinite image stream with bounded,
      // revision-aware frame reads. Refuse the legacy transport explicitly so
      // a stale service worker or long-lived browser tab cannot keep a broker
      // stream alive and compete with the current renderer for one session.
      return noStoreJson({
        error: "The legacy browser frame stream has been retired. Reload Fusion to use revisioned frames.",
        replacement: "frame",
      }, 410);
    }
    if (view === "receipt") {
      const actionId = browserActionIdSchema.parse(url.searchParams.get("actionId"));
      const waitMs = receiptWaitSchema.parse(url.searchParams.get("waitMs") ?? 0);
      const receipt = await readBrokerBrowserActionReceipt(
        { ownerId, threadId: session.threadId, workspaceKey: session.workspaceKey },
        actionId,
        waitMs,
      );
      return receipt ? noStoreJson({ receipt }) : noStoreJson({ error: "Browser action receipt not found." }, 404);
    }
    if (view === "frame") {
      const knownRevision = Number.parseInt(url.searchParams.get("frameRevision") ?? "", 10);
      const frameRead = await readBrokerBrowserFrame(
        { ownerId, threadId: session.threadId, workspaceKey: session.workspaceKey },
        knownRevision,
      );
      if ("unchanged" in frameRead) {
        return new NextResponse(null, {
          status: 204,
          headers: {
            "Cache-Control": "private, no-store, max-age=0",
            "Server-Timing": `browser-frame;dur=${frameRead.durationMs}`,
            "X-Fusion-Frame-Revision": String(frameRead.revision),
            "X-Fusion-Frame-Source": "cache",
          },
        });
      }
      const raster = frameRead.frame;
      const duration = Math.max(0, Math.round(performance.now() - startedAt));
      const frameHeaders = {
        "Cache-Control": "private, no-store, max-age=0",
        "Server-Timing": `browser-frame;dur=${duration}`,
        "X-Fusion-Viewport-Width": String(raster.width),
        "X-Fusion-Viewport-Height": String(raster.height),
        "X-Fusion-Frame-Revision": String(frameRead.revision),
        "X-Fusion-Frame-Source": frameRead.source,
        ...(raster.target ? { "X-Fusion-Frame-Target": raster.target } : {}),
      };
      return new NextResponse(new Uint8Array(raster.data), {
        headers: {
          ...frameHeaders,
          "Content-Type": raster.mimeType,
          "Content-Length": String(raster.data.byteLength),
        },
      });
    }
    if (view === "metadata") {
      const semantic = await semanticState(ownerId, session.threadId, session.workspaceKey);
      const duration = Math.max(0, Math.round(performance.now() - startedAt));
      const response = noStoreJson(semantic);
      response.headers.set("Server-Timing", `browser-metadata;dur=${duration}`);
      return response;
    }
    // Browser chrome must become usable independently from the semantic MCP
    // handshake. A cold Playwright session can take longer than the web MCP
    // timeout while Chromium starts, which previously kept initialStateReady
    // false and prevented the already-healthy frame transport from starting.
    // The revisioned frame request now boots the durable broker/CDP producer;
    // metadata hydrates tabs, URL, and accessible controls asynchronously.
    const complete = await bootState(ownerId, session.threadId, session.workspaceKey);
    const duration = Math.max(0, Math.round(performance.now() - startedAt));
    const response = noStoreJson(complete);
    response.headers.set("Server-Timing", `browser-state;dur=${duration}`);
    return response;
  } catch (error) {
    if (error instanceof ChatServerError) return noStoreJson({ error: error.message, code: error.code }, error.status);
    return noStoreJson(
      { error: error instanceof Error ? error.message : "The shared browser could not be loaded." },
      error instanceof BrowserRecoveryRequiredError ? 423 : 500,
    );
  }
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 24_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid browser action." }, 400);
  }
  const parsed = actionSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid browser action.", issues: parsed.error.issues }, 400);
  const startedAt = Date.now();
  let auditOwnerId: string | null = null;
  let auditWorkspaceKey: string | null = null;
  let deferredTabs: ReturnType<typeof parseTabs> | undefined;
  try {
    const ownerId = await authorize();
    auditOwnerId = ownerId;
    // Releasing control must stay possible while browsing is suspended, so a
    // user is never left holding a lease they cannot hand back.
    if (parsed.data.action !== "release-control") {
      assertCapabilityAvailable(await readIncidentControls(), "browserSessions");
    }
    const { threadId } = parsed.data;
    const workspaceKey = webCodeWorkspaceEnabled() ? parsed.data.workspaceKey
      : await resolveBrowserChatWorkspace(ownerId, threadId, parsed.data.workspaceKey);
    auditWorkspaceKey = workspaceKey;
    const deferState = parsed.data.deferState === true;
    const queueDirectGesture = (deferState || ("frameTarget" in parsed.data && parsed.data.frameTarget)) && (
      parsed.data.action === "click-point"
      || parsed.data.action === "scroll"
      || parsed.data.action === "resize"
    );
    if (queueDirectGesture) {
      if (parsed.data.action === "click-point") {
        await updateBrokerBrowserControl({ ownerId, threadId, workspaceKey }, { action: "claim", minutes: 10 });
      }
      let browserAction: BrowserQueuedAction;
      if (parsed.data.action === "click-point") {
        browserAction = { kind: "click-point", x: parsed.data.x, y: parsed.data.y, frameTarget: parsed.data.frameTarget };
      } else if (parsed.data.action === "scroll") {
        browserAction = { kind: "scroll", deltaX: parsed.data.deltaX, deltaY: parsed.data.deltaY, frameTarget: parsed.data.frameTarget };
      } else if (parsed.data.action === "resize") {
        browserAction = { kind: "resize", width: parsed.data.width, height: parsed.data.height };
      } else {
        throw new Error("Unsupported deferred browser gesture.");
      }
      const queued = await enqueueBrokerBrowserAction({ ownerId, threadId, workspaceKey }, browserAction);
      after(async () => {
        const receipt = await readBrokerBrowserActionReceipt(
          { ownerId, threadId, workspaceKey },
          queued.receipt.id,
          30_000,
        ).catch(() => null);
        if (receipt?.status === "succeeded") {
          await recordBrowserAuditEvent(ownerId, {
            threadId,
            workspaceKey,
            actor: "user",
            action: parsed.data.action,
            label: actionLabel(parsed.data),
            status: "success",
            location: null,
            durationMs: Date.now() - startedAt,
          }).catch(() => undefined);
        } else {
          await recordBrowserAuditEvent(ownerId, {
            threadId,
            workspaceKey,
            actor: "user",
            action: parsed.data.action,
            label: actionLabel(parsed.data),
            status: "failure",
            location: null,
            durationMs: Date.now() - startedAt,
          }).catch(() => undefined);
        }
      });
      const control = (await readBrokerBrowserControl({ ownerId, threadId, workspaceKey })).control;
      const durationMs = Date.now() - startedAt;
      const response = noStoreJson({
        ok: true,
        deferred: true,
        control,
        updatedAt: new Date().toISOString(),
        actionId: queued.receipt.id,
        queueDepth: queued.receipt.queueDepth,
        actionStatus: queued.receipt.status,
        coalescedCount: queued.receipt.coalescedCount,
      }, 202);
      response.headers.set("Server-Timing", `browser-action-admission;dur=${durationMs}`);
      return response;
    }
    let notice: string | undefined;
    if (parsed.data.action === "claim-control") {
      await updateBrokerBrowserControl({ ownerId, threadId, workspaceKey }, { action: "claim", minutes: parsed.data.durationMinutes });
    } else if (parsed.data.action === "release-control") {
      await updateBrokerBrowserControl({ ownerId, threadId, workspaceKey }, { action: "release" });
    } else if (parsed.data.action === "reconnect") {
      notice = await resetSharedBrowserSession(ownerId, threadId, workspaceKey);
    } else if (parsed.data.action === "navigate") {
      const destination = assertBrowserDestinationAllowed(resolveBrowserNavigation(parsed.data.url).url);
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_navigate", { url: destination.href });
    } else if (parsed.data.action === "back") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_navigate_back", {});
    } else if (parsed.data.action === "forward") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_press_key", { key: "Alt+ArrowRight" });
    } else if (parsed.data.action === "reload") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_press_key", { key: "ControlOrMeta+R" });
    } else if (parsed.data.action === "click") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_click", { target: parsed.data.target });
    } else if (parsed.data.action === "click-point") {
      // A raw page click means the human is actively driving the shared
      // browser. Claiming the lease here makes visual challenges and custom
      // canvases work without racing an agent action or requiring a separate
      // preparatory button press.
      await updateBrokerBrowserControl({ ownerId, threadId, workspaceKey }, { action: "claim", minutes: 10 });
      await executeBrowserDirectPointerClick(ownerId, threadId, workspaceKey, parsed.data.x, parsed.data.y);
    } else if (parsed.data.action === "type") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_type", { target: parsed.data.target, text: parsed.data.text, submit: parsed.data.submit });
    } else if (parsed.data.action === "press") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_press_key", { key: parsed.data.key });
    } else if (parsed.data.action === "scroll") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_mouse_wheel", { deltaX: parsed.data.deltaX, deltaY: parsed.data.deltaY });
    } else if (parsed.data.action === "resize") {
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_resize", { width: parsed.data.width, height: parsed.data.height });
    } else if (parsed.data.action === "tab") {
      if (parsed.data.tabAction === "new" && !parsed.data.url) {
        browserSessionContinuity.forget({ ownerId, threadId, workspaceKey });
      }
      await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_tabs", { action: parsed.data.tabAction, index: parsed.data.index, url: parsed.data.url });
      // User-control mode deliberately suspends heavyweight accessibility
      // snapshots so raster input stays responsive. Tab chrome still needs an
      // authoritative result immediately, though: otherwise a successfully
      // opened tab remains invisible until the lease is returned. A tab-list
      // read is bounded and avoids rebuilding the page snapshot.
      const tabsResult = await executeBrowserMcpTool(ownerId, threadId, workspaceKey, "browser_tabs", { action: "list" });
      deferredTabs = parseTabs(browserToolText(tabsResult));
    }
    if (parsed.data.action !== "claim-control" && parsed.data.action !== "release-control") {
      await invalidateFrame(ownerId, threadId, workspaceKey);
    }
    if (deferState) {
      const control = (await readBrokerBrowserControl({ ownerId, threadId, workspaceKey })).control;
      const durationMs = Date.now() - startedAt;
      after(() => recordBrowserAuditEvent(ownerId, {
        threadId,
        workspaceKey,
        actor: "user",
        action: parsed.data.action,
        label: actionLabel(parsed.data),
        status: "success",
        location: null,
        durationMs,
      }).catch(() => undefined));
      // Pointer, wheel, and viewport changes are intentionally acknowledged
      // without rebuilding the accessibility tree and raster. The client
      // batches those gestures and requests one fresh frame after the burst,
      // which keeps human control responsive on higher-latency clusters.
      const response = noStoreJson({
        ok: true,
        deferred: true,
        control,
        updatedAt: new Date().toISOString(),
        ...(deferredTabs ? { tabs: deferredTabs } : {}),
        ...(notice ? { notice } : {}),
      });
      response.headers.set("Server-Timing", `browser-action;dur=${durationMs}`);
      return response;
    }
    const nextState = await state(ownerId, threadId, workspaceKey);
    await recordBrowserAuditEvent(ownerId, {
      threadId,
      workspaceKey,
      actor: "user",
      action: parsed.data.action,
      label: actionLabel(parsed.data),
      status: "success",
      location: sanitizeBrowserAuditLocation(nextState.url),
      durationMs: Date.now() - startedAt,
    }).catch(() => undefined);
    return noStoreJson({ ...nextState, ...(notice ? { notice } : {}) });
  } catch (error) {
    if (error instanceof ChatServerError) return noStoreJson({ error: error.message, code: error.code }, error.status);
    if (error instanceof BrowserActionQueueFullError) {
      return noStoreJson({ error: error.message, retryable: true }, 429);
    }
    if (error instanceof BrowserControlBusyError) {
      return noStoreJson({ error: error.message, retryable: true }, 409);
    }
    if (auditOwnerId && auditWorkspaceKey) {
      await recordBrowserAuditEvent(auditOwnerId, {
        threadId: parsed.data.threadId,
        workspaceKey: auditWorkspaceKey,
        actor: "user",
        action: parsed.data.action,
        label: actionLabel(parsed.data),
        status: "failure",
        location: sanitizeBrowserAuditLocation(parsed.data.action === "navigate" ? parsed.data.url : null),
        durationMs: Date.now() - startedAt,
      }).catch(() => undefined);
    }
    if (error instanceof AdminControlError) return noStoreJson({ error: error.message }, error.status);
    return noStoreJson({ error: error instanceof Error ? error.message : "The browser action failed." }, 500);
  }
}
