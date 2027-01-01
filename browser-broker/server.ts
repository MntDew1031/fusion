import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { randomUUID } from "node:crypto";
import type { ToolsInput } from "@mastra/core/agent";
import { MCPServer } from "@mastra/mcp";
import { Client, StreamableHTTPClientTransport, fromJsonSchema } from "@modelcontextprotocol/client";
import { z } from "zod";
import { BrowserCdpScreencast } from "./cdp-screencast";
import { BrowserFrameFanout } from "./frame-fanout";
import { BrowserDispatch, BrowserDispatchConflict, type BrowserEpoch } from "./dispatch";
import {
  browserCdpContextList,
  browserCdpTargetMarker,
  browserCdpTargetMarkerScript,
  resolveBrowserCdpTarget,
} from "./cdp-target";
import {
  BrowserActionQueue,
  BrowserActionQueueFullError,
  BrowserFrameTargetChangedError,
  type BrowserQueuedAction,
} from "../src/lib/browser-action-queue";
import { BrowserFrameBroker, type BrowserFrameValue } from "../src/lib/browser-frame-broker";
import { decodeBrowserFrame } from "../src/lib/browser-frame-codec";
import {
  BROWSER_FRAME_STREAM_CONTENT_TYPE,
  encodeBrowserFrameStreamPacket,
} from "../src/lib/browser-frame-stream-protocol";
import { verifyBrowserRuntimeTicket, type BrowserRuntimeTicket } from "../src/lib/browser-runtime-ticket";
import { browserProxyResult, browserToolText, explainRefusedConnection } from "../src/lib/browser-tool-result";
import { FUSION_BROWSER_TOOL_ALLOWLIST } from "../src/lib/browser-tool-policy";
import { assertBrowserToolNetworkInput } from "../src/lib/browser-network-policy";

const PORT = Number(process.env.FUSION_BROWSER_BROKER_PORT ?? 8931);

type CachedUpstreamSession = {
  client: Client;
  transport: StreamableHTTPClientTransport;
  tools: ToolsInput;
  ownerKey: string;
  createdAt: number;
  usedAt: number;
  executionTail: Promise<void>;
  targetGeneration: number;
  frameTarget: string;
  contextId?: string;
  retired?: boolean;
  targetMarker?: string;
};

type ExecutableTool = {
  id?: string;
  execute?: (input: Record<string, unknown>, context: never) => Promise<unknown>;
};

type AuthenticatedMcpRequest = IncomingMessage & {
  auth?: {
    token: string;
    clientId: string;
    scopes: string[];
    expiresAt: number;
    extra: BrowserRuntimeTicket & { disconnectSignal?: AbortSignal };
  };
};

const sessions = new Map<string, CachedUpstreamSession>();
type AgentReservation = { epoch: BrowserEpoch; controller: AbortController; timer: ReturnType<typeof setTimeout>; started: boolean };
type ControlContext = { ownerKey: string; dispatch: BrowserDispatch; reservations: Map<string, AgentReservation> };
const controls = new Map<string, ControlContext>();
const agentQueueTimeoutMs = boundedIntegerEnvironment("FUSION_BROWSER_AGENT_QUEUE_TIMEOUT_MS", 20_000, 100, 30_000);
const epochSchema = z.object({ leaseId: z.uuid(), generation: z.number().int().nonnegative() });
const agentActionSchema = z.object({
  id: z.uuid(),
  toolName: z.string().max(64),
  input: z.record(z.string(), z.unknown()),
});
const actionQueue = new BrowserActionQueue({
  maxDepth: boundedIntegerEnvironment("FUSION_BROWSER_MAX_QUEUED_ACTIONS", 32, 4, 128),
  receiptTtlMs: 60_000,
});
const frameRevisions = new Map<string, number>();
function nextFrameRevision(sessionId: string) {
  const revision = (frameRevisions.get(sessionId) ?? 0) + 1;
  frameRevisions.set(sessionId, revision);
  return revision;
}
const frameBroker = new BrowserFrameBroker({ maxAgeMs: 240, maxEntries: 48, nextRevision: nextFrameRevision });
const streamAbortControllers = new Map<string, Set<AbortController>>();
const streamWakeListeners = new Map<string, Set<() => void>>();
type NativeFrameHub = {
  readonly controller: AbortController;
  readonly fanout: BrowserFrameFanout;
  readonly ready: Promise<boolean>;
  producer: Promise<void>;
  latest: { frame: BrowserFrameValue; revision: number } | null;
  consumers: number;
  stopTimer: ReturnType<typeof setTimeout> | null;
};

const nativeFrameHubs = new Map<string, NativeFrameHub>();
let sessionMutationTail = Promise.resolve();

const queuedActionSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("click-point"), x: z.number().int().min(0).max(16_384), y: z.number().int().min(0).max(16_384), frameTarget: z.uuid().optional() }),
  z.object({ kind: z.literal("scroll"), deltaX: z.number().int().min(-4_000).max(4_000), deltaY: z.number().int().min(-4_000).max(4_000), frameTarget: z.uuid().optional() }),
  z.object({ kind: z.literal("resize"), width: z.number().int().min(320).max(2_560), height: z.number().int().min(240).max(1_600) }),
]);

function boundedIntegerEnvironment(name: string, fallback: number, minimum: number, maximum: number) {
  const raw = process.env[name]?.trim() ?? "";
  if (!/^\d+$/.test(raw)) return fallback;
  return Math.max(minimum, Math.min(maximum, Number.parseInt(raw, 10)));
}

function limits() {
  const maxSessionsPerOwner = boundedIntegerEnvironment("FUSION_BROWSER_MAX_SESSIONS_PER_OWNER", 3, 1, 8);
  return {
    maxSessionsPerOwner,
    maxSessionsTotal: Math.max(maxSessionsPerOwner, boundedIntegerEnvironment("FUSION_BROWSER_MAX_SESSIONS_TOTAL", 24, 4, 64)),
    idleMs: boundedIntegerEnvironment("FUSION_BROWSER_IDLE_MINUTES", 20, 5, 120) * 60_000,
    maxAgeMs: boundedIntegerEnvironment("FUSION_BROWSER_MAX_SESSION_MINUTES", 240, 30, 1_440) * 60_000,
  };
}

function upstreamUrl() {
  const raw = process.env.FUSION_BROWSER_UPSTREAM_MCP_URL?.trim() ?? "";
  if (!raw) throw new Error("FUSION_BROWSER_UPSTREAM_MCP_URL is required.");
  const url = new URL(raw);
  if (!/^https?:$/.test(url.protocol) || url.username || url.password || url.hash) {
    throw new Error("FUSION_BROWSER_UPSTREAM_MCP_URL must be an HTTP(S) URL without credentials or fragments.");
  }
  return url;
}

function browserControl(ticket: BrowserRuntimeTicket) {
  const current = controls.get(ticket.sessionId);
  if (current) {
    if (current.ownerKey !== ticket.ownerKey) throw new BrowserDispatchConflict("The browser session owner does not match.");
    return current;
  }
  const { maxSessionsPerOwner, maxSessionsTotal } = limits();
  // Allow an extra admission to replace an idle runtime without dropping its control state first.
  const ownerAtLimit = [...controls.values()].filter(({ ownerKey }) => ownerKey === ticket.ownerKey).length > maxSessionsPerOwner;
  if (controls.size > maxSessionsTotal || ownerAtLimit) {
    const idle = [...controls].find(([key, control]) => {
      control.dispatch.state();
      return !sessions.has(key) && control.dispatch.canEvict && control.reservations.size === 0
        && (!ownerAtLimit || control.ownerKey === ticket.ownerKey);
    });
    if (!idle) throw new BrowserDispatchConflict("All browser control slots are in use.");
    controls.delete(idle[0]);
  }
  const dispatch = new BrowserDispatch(actionQueue.maxDepth, 5_000, () => {
    actionQueue.cancelPending(ticket.sessionId, new BrowserDispatchConflict("The user has control of the browser."));
  });
  // A recycled control slot must not bypass snapshot freshness.
  dispatch.reset();
  const control = { ownerKey: ticket.ownerKey, dispatch, reservations: new Map<string, AgentReservation>() };
  controls.set(ticket.sessionId, control);
  return control;
}

async function withSessionMutation<T>(operation: () => Promise<T>) {
  const previous = sessionMutationTail;
  let release!: () => void;
  sessionMutationTail = new Promise<void>((resolve) => { release = resolve; });
  await previous;
  try {
    return await operation();
  } finally {
    release();
  }
}

async function disconnectSession(sessionId: string, session: CachedUpstreamSession, fenced = false) {
  if (fenced) {
    await session.executionTail;
    const endpoint = upstreamCdpEndpoint();
    if (!endpoint || !session.contextId) throw new Error("The old Chromium context could not be identified.");
    if (!session.retired) {
      if (!session.transport.sessionId) throw new Error("No upstream browser session to terminate.");
      await session.transport.terminateSession();
      session.retired = true;
    }
    // Playwright retires the MCP identity before its asynchronous context close.
    for (let attempt = 0; ; attempt += 1) {
      if (!(await browserCdpContextList(endpoint)).includes(session.contextId)) break;
      if (attempt === 9) throw new Error("The old Chromium context is still present.");
      await new Promise((resolve) => setTimeout(resolve, 150));
    }
  }
  sessions.delete(sessionId);
  frameBroker.remove(sessionId);
  for (const controller of streamAbortControllers.get(sessionId) ?? []) controller.abort();
  streamAbortControllers.delete(sessionId);
  wakeFrameStreams(sessionId);
  streamWakeListeners.delete(sessionId);
  const nativeHub = nativeFrameHubs.get(sessionId);
  if (nativeHub) {
    if (nativeHub.stopTimer) clearTimeout(nativeHub.stopTimer);
    nativeHub.controller.abort();
  }
  nativeFrameHubs.delete(sessionId);
  frameRevisions.delete(sessionId);
  await session.executionTail.catch(() => undefined);
  if (!fenced) await session.transport.terminateSession().catch(() => undefined);
  await session.client.close().catch(() => undefined);
}

async function withUpstreamExecution<T>(session: CachedUpstreamSession, operation: () => Promise<T>) {
  const previous = session.executionTail;
  let release!: () => void;
  session.executionTail = new Promise<void>((resolve) => { release = resolve; });
  await previous.catch(() => undefined);
  try {
    return await operation();
  } finally {
    release();
  }
}

async function resetSession(ticket: BrowserRuntimeTicket) {
  return withSessionMutation(async () => {
    const control = browserControl(ticket);
    const fenced = control.dispatch.isFenced;
    const restarted = await control.dispatch.reset(async () => {
      const session = sessions.get(ticket.sessionId);
      if (session && session.ownerKey !== ticket.ownerKey) throw new Error("The browser session owner does not match.");
      try {
        if (!session && fenced) throw new Error("The upstream browser session is missing.");
        if (session) await disconnectSession(ticket.sessionId, session, fenced);
      } catch (error) {
        if (!fenced) throw error;
        throw new BrowserDispatchConflict("Fusion could not confirm that the previous browser session closed. The browser is still paused.");
      }
    });
    for (const { controller, timer } of control.reservations.values()) {
      clearTimeout(timer);
      controller.abort();
    }
    control.reservations.clear();
    return restarted;
  });
}

async function pruneSessions(now: number) {
  const current = limits();
  for (const [sessionId, session] of sessions) {
    if (canEvictSession(sessionId)
      && (now - session.usedAt >= current.idleMs || now - session.createdAt >= current.maxAgeMs)) {
      controls.get(sessionId)?.dispatch.reset();
      await disconnectSession(sessionId, session);
    }
  }
}

function canEvictSession(sessionId: string) {
  const control = controls.get(sessionId);
  return !control || (control.dispatch.canEvict && control.reservations.size === 0);
}

async function evictOldest(ownerKey?: string) {
  const oldest = [...sessions.entries()]
    .filter(([sessionId, session]) => (!ownerKey || session.ownerKey === ownerKey)
      && canEvictSession(sessionId))
    .sort((left, right) => left[1].usedAt - right[1].usedAt)[0];
  if (!oldest) throw new BrowserDispatchConflict("All browser runtime slots are in use.");
  controls.get(oldest[0])?.dispatch.reset();
  await disconnectSession(oldest[0], oldest[1]);
}

async function reserveSlot(ownerKey: string) {
  const current = limits();
  while ([...sessions.values()].filter((session) => session.ownerKey === ownerKey).length >= current.maxSessionsPerOwner) {
    await evictOldest(ownerKey);
  }
  while (sessions.size >= current.maxSessionsTotal) await evictOldest();
}

async function createUpstreamSession(ticket: BrowserRuntimeTicket): Promise<CachedUpstreamSession> {
  const client = new Client({ name: "fusion-browser", version: "0.19.2" });
  const transport = new StreamableHTTPClientTransport(upstreamUrl(), {
    fetch: async (input, init) => {
      const terminating = init?.method === "DELETE";
      const timeout = terminating ? AbortSignal.timeout(5_000) : undefined;
      const signal = timeout && init?.signal ? AbortSignal.any([timeout, init.signal]) : timeout ?? init?.signal;
      const response = await fetch(input, { ...init, signal, redirect: "error" });
      if (terminating && !response.ok) {
        if (response.status === 404 && (await response.text()).trim() === "Session not found") {
          return new Response(null, { status: 204 });
        }
        if (!response.bodyUsed) await response.body?.cancel().catch(() => undefined);
        throw new Error("The upstream browser did not acknowledge session termination.");
      }
      return response;
    },
  });
  try {
    await client.connect(transport, { timeout: 20_000 });
    const { tools: listed } = await client.listTools();
    const tools: ToolsInput = Object.fromEntries(listed.map((tool) => [tool.name, {
      id: tool.name,
      description: tool.description ?? tool.name,
      inputSchema: fromJsonSchema(tool.inputSchema as Parameters<typeof fromJsonSchema>[0]),
      ...(tool.outputSchema && { outputSchema: fromJsonSchema(tool.outputSchema as Parameters<typeof fromJsonSchema>[0]) }),
      execute: (input: Record<string, unknown>) => client.callTool({ name: tool.name, arguments: input }, { timeout: 120_000 }),
    }]));
    const now = Date.now();
    return {
      client, transport, tools, ownerKey: ticket.ownerKey, createdAt: now, usedAt: now,
      executionTail: Promise.resolve(), targetGeneration: 0, frameTarget: randomUUID(),
    };
  } catch (error) {
    await client.close().catch(() => undefined);
    throw error;
  }
}

async function upstreamSession(ticket: BrowserRuntimeTicket, frameSignal?: AbortSignal) {
  return withSessionMutation(async () => {
    frameSignal?.throwIfAborted();
    if (frameSignal && browserControl(ticket).dispatch.isFenced) {
      throw new BrowserDispatchConflict("Reconnect to restart the paused browser.");
    }
    const now = Date.now();
    await pruneSessions(now);
    const existing = sessions.get(ticket.sessionId);
    if (existing) {
      if (existing.ownerKey !== ticket.ownerKey) throw new Error("The browser session owner does not match.");
      existing.usedAt = now;
      return existing;
    }
    await reserveSlot(ticket.ownerKey);
    const created = await createUpstreamSession(ticket);
    try {
      const cdp = upstreamCdpEndpoint();
      if (cdp) {
        // Under the session-creation lock, this is the only new broker context.
        const before = new Set(await browserCdpContextList(cdp));
        await markActiveCdpTarget(ticket, created);
        const added = (await browserCdpContextList(cdp)).filter((id) => !before.has(id));
        if (!created.targetMarker || added.length !== 1) throw new Error("The browser context could not be identified.");
        [created.contextId] = added;
      }
    } catch (error) {
      await created.transport.terminateSession().catch(() => undefined);
      await created.client.close().catch(() => undefined);
      throw error;
    }
    sessions.set(ticket.sessionId, created);
    return created;
  });
}

class BrowserActionUnconfirmed extends Error {}
class BrowserRecoveryRequired extends Error {}

async function executeUpstreamTool(
  ticket: BrowserRuntimeTicket,
  toolName: string,
  input: Record<string, unknown>,
  options: {
    epoch?: BrowserEpoch;
    signal?: AbortSignal | null;
    agent?: boolean;
    frameTarget?: string;
    onFrameCapture?: (target: string) => void;
  } = {},
) {
  const { dispatch } = browserControl(ticket);
  const { epoch = dispatch.epoch, signal = AbortSignal.timeout(agentQueueTimeoutMs), agent = false } = options;
  return dispatch.run(epoch, signal, agent, async (check) => {
    const session = await upstreamSession(ticket);
    const target = session.tools[toolName] as ExecutableTool | undefined;
    if (!target?.execute) throw new Error("The browser tool is unavailable.");
    return withUpstreamExecution(session, async () => {
      check();
      const cdp = upstreamCdpEndpoint();
      // A disconnected Playwright backend can be replaced after a preceding
      // tool settles. Check under the upstream lock before allowing another.
      if (cdp && (!session.contextId || !(await browserCdpContextList(cdp)).includes(session.contextId))) {
        throw new BrowserRecoveryRequired("The browser context changed. Reconnect to start a new session.");
      }
      check();
      if (options.frameTarget && options.frameTarget !== session.frameTarget) {
        throw new BrowserFrameTargetChangedError();
      }
      const tabTargetChanged = toolName === "browser_tabs" && input.action !== "list";
      try {
        const result = explainRefusedConnection(await target.execute!(input, {} as never) as Awaited<ReturnType<Client["callTool"]>>);
        if (browserCdpEndpoint() && !result.isError && (!session.targetMarker || tabTargetChanged)) {
          // Takeover waits for the completed mutation and its target update.
          if (session.contextId && !(await browserCdpContextList(cdp)).includes(session.contextId)) return result;
          if (!(await markActiveCdpTarget(ticket, session))) throw new Error("The active browser tab could not be marked.");
        }
        if (tabTargetChanged && !result.isError) {
          session.frameTarget = randomUUID();
          frameBroker.invalidate(ticket.sessionId);
          wakeFrameStreams(ticket.sessionId);
        }
        options.onFrameCapture?.(session.frameTarget);
        return result;
      } catch {
        if (tabTargetChanged) refreshNativeScreencasts(ticket.sessionId);
        dispatch.fence();
        throw new BrowserActionUnconfirmed("The browser runtime could not confirm completion.");
      }
    });
  }, toolName === "browser_snapshot");
}

function requestDetails(context: { mcp?: { extra?: { authInfo?: unknown; signal?: AbortSignal } }; requestContext?: { get(key: string): unknown } }) {
  const extra = context.mcp?.extra ?? context.requestContext?.get("mcp.extra") as { authInfo?: unknown; signal?: AbortSignal } | undefined;
  const authInfo = extra?.authInfo as { extra?: unknown } | undefined;
  const ticket = verifyBrowserRuntimeTicketFromExtra(authInfo?.extra);
  const disconnected = ticket.disconnectSignal;
  const signal = extra?.signal && disconnected ? AbortSignal.any([extra.signal, disconnected]) : extra?.signal ?? disconnected;
  return { ticket, signal };
}

function verifyBrowserRuntimeTicketFromExtra(value: unknown) {
  const ticket = value as (BrowserRuntimeTicket & { disconnectSignal?: AbortSignal }) | undefined;
  if (!ticket?.sessionId || !ticket.ownerKey) throw new Error("An authenticated browser session is required.");
  return ticket;
}

function upstreamCdpEndpoint() {
  return process.env.FUSION_BROWSER_CDP_ENDPOINT?.trim() ?? "";
}

function browserCdpEndpoint() {
  return process.env.FUSION_BROWSER_NATIVE_STREAM_DISABLED === "true" ? "" : upstreamCdpEndpoint();
}

function refreshNativeScreencasts(sessionId: string) {
  const hub = nativeFrameHubs.get(sessionId);
  if (!hub) return;
  nativeFrameHubs.delete(sessionId);
  if (hub.stopTimer) clearTimeout(hub.stopTimer);
  hub.latest = null;
  hub.controller.abort();
}

async function markActiveCdpTarget(ticket: BrowserRuntimeTicket, session: CachedUpstreamSession) {
  if (!upstreamCdpEndpoint()) return false;
  if (!session.tools.browser_evaluate) throw new Error("The browser runtime cannot mark its active CDP target.");
  const generation = session.targetGeneration + 1;
  const marker = browserCdpTargetMarker(ticket.sessionId, generation);
  const result = await session.client.callTool({
    name: "browser_evaluate", arguments: { function: browserCdpTargetMarkerScript(marker) },
  }, { timeout: 5_000 });
  if (result.isError) return false;
  if (session.targetMarker) refreshNativeScreencasts(ticket.sessionId);
  session.targetGeneration = generation;
  session.targetMarker = marker;
  return true;
}

async function discoverProxyTools() {
  const bootstrapTicket: BrowserRuntimeTicket = {
    version: 1,
    sessionId: "0".repeat(64),
    ownerKey: "0".repeat(64),
    issuedAt: Date.now(),
    expiresAt: Date.now() + 60_000,
  };
  const bootstrap = await createUpstreamSession(bootstrapTicket);
  try {
    const proxied: ToolsInput = {};
    for (const [toolName, tool] of Object.entries(bootstrap.tools)) {
      const executable = tool as ExecutableTool;
      proxied[toolName] = {
        ...tool,
        id: toolName,
        execute: async (input: Record<string, unknown>, context: never) => {
          const { ticket, signal } = requestDetails(context as never);
          if (ticket.purpose !== "human-mcp") throw new Error("The browser tool requires a human MCP ticket.");
          const result = await executeUpstreamTool(ticket, toolName, input, { signal });
          if (result.isError) throw new Error(browserToolText(result) || "The browser tool failed.");
          return (tool as { outputSchema?: unknown }).outputSchema && result.structuredContent !== undefined
            ? result.structuredContent : browserProxyResult(result, false);
        },
      } as typeof tool;
      if (!executable.execute) delete (proxied[toolName] as ExecutableTool).execute;
    }
    return proxied;
  } finally {
    await bootstrap.transport.terminateSession().catch(() => undefined);
    await bootstrap.client.close().catch(() => undefined);
  }
}

function authenticate(request: AuthenticatedMcpRequest) {
  const authorization = request.headers.authorization;
  if (!authorization?.startsWith("Bearer ")) throw new Error("A browser runtime bearer ticket is required.");
  const token = authorization.slice("Bearer ".length);
  const ticket = verifyBrowserRuntimeTicket(token);
  request.auth = {
    token,
    clientId: ticket.ownerKey,
    scopes: ["browser:use"],
    expiresAt: Math.floor(ticket.expiresAt / 1_000),
    extra: ticket,
  };
  return ticket;
}

async function readJsonBody(request: IncomingMessage, maximumBytes = 8_192) {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of request) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += buffer.byteLength;
    if (size > maximumBytes) throw new Error("The browser broker request is too large.");
    chunks.push(buffer);
  }
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new Error("The browser broker request is invalid JSON.");
  }
}

async function executeQueuedAction(ticket: BrowserRuntimeTicket, action: BrowserQueuedAction, epoch: BrowserEpoch, signal: AbortSignal) {
  const toolName = action.kind === "click-point"
    ? "browser_mouse_click_xy"
    : action.kind === "scroll"
      ? "browser_mouse_wheel"
      : "browser_resize";
  const input = action.kind === "click-point"
    ? { x: action.x, y: action.y, button: "left" }
    : action.kind === "scroll"
      ? { deltaX: action.deltaX, deltaY: action.deltaY }
      : { width: action.width, height: action.height };
  const result = await executeUpstreamTool(ticket, toolName, input, {
    epoch, signal, frameTarget: "frameTarget" in action ? action.frameTarget : undefined,
  });
  if (result.isError) throw new Error(browserToolText(result) || "The browser action failed.");
  frameBroker.invalidate(ticket.sessionId);
  wakeFrameStreams(ticket.sessionId);
}

function scheduleNativeFrameHubStop(sessionId: string, hub: NativeFrameHub) {
  if (hub.stopTimer) clearTimeout(hub.stopTimer);
  hub.stopTimer = setTimeout(() => {
    if (hub.consumers === 0 && nativeFrameHubs.get(sessionId) === hub) hub.controller.abort();
  }, 15_000);
}

async function captureFrame(ticket: BrowserRuntimeTicket, ensureNative = false) {
  const { dispatch } = browserControl(ticket);
  const check = () => {
    if (dispatch.isFenced) throw new BrowserRecoveryRequired("Reconnect to restart the paused browser.");
  };
  check();
  const nativeHub = nativeFrameHubs.get(ticket.sessionId) ?? (ensureNative ? createNativeFrameHub(ticket) : undefined);
  if (nativeHub && await nativeHub.ready) scheduleNativeFrameHubStop(ticket.sessionId, nativeHub);
  check();
  const native = nativeHub?.latest;
  if (native) {
    return {
      frame: native.frame,
      revision: native.revision,
      source: "cache" as const,
    };
  }
  return frameBroker.read(ticket.sessionId, async () => {
    let target: string | undefined;
    const result = await executeUpstreamTool(
      ticket,
      "browser_take_screenshot",
      { type: "jpeg", scale: "css" },
      { onFrameCapture: (value) => { target = value; } },
    );
    return { ...decodeBrowserFrame(result), target };
  });
}

function wakeFrameStreams(sessionId: string) {
  for (const wake of streamWakeListeners.get(sessionId) ?? []) wake();
}

function waitForFrameStreamTick(sessionId: string, delayMs: number, signal: AbortSignal) {
  if (signal.aborted) return Promise.resolve();
  return new Promise<void>((resolve) => {
    let settled = false;
    const listeners = streamWakeListeners.get(sessionId) ?? new Set<() => void>();
    streamWakeListeners.set(sessionId, listeners);
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      listeners.delete(finish);
      if (listeners.size === 0) streamWakeListeners.delete(sessionId);
      signal.removeEventListener("abort", finish);
      resolve();
    };
    const timer = setTimeout(finish, delayMs);
    listeners.add(finish);
    signal.addEventListener("abort", finish, { once: true });
  });
}

function writeFramePacket(response: ServerResponse, packet: Uint8Array, signal: AbortSignal) {
  if (signal.aborted || response.destroyed) return Promise.resolve(false);
  if (response.write(packet)) return Promise.resolve(true);
  return new Promise<boolean>((resolve) => {
    const finish = (writable: boolean) => {
      response.removeListener("drain", handleDrain);
      response.removeListener("close", handleClose);
      signal.removeEventListener("abort", handleAbort);
      resolve(writable);
    };
    const handleDrain = () => finish(true);
    const handleClose = () => finish(false);
    const handleAbort = () => finish(false);
    response.once("drain", handleDrain);
    response.once("close", handleClose);
    signal.addEventListener("abort", handleAbort, { once: true });
  });
}

function frameViewport(metadata: Readonly<Record<string, unknown>>) {
  const width = Number(metadata.deviceWidth);
  const height = Number(metadata.deviceHeight);
  return {
    width: Number.isSafeInteger(width) && width >= 320 && width <= 3_840 ? width : 1_280,
    height: Number.isSafeInteger(height) && height >= 240 && height <= 2_160 ? height : 720,
  };
}

function createNativeFrameHub(ticket: BrowserRuntimeTicket) {
  const existing = nativeFrameHubs.get(ticket.sessionId);
  if (existing) {
    if (existing.stopTimer) {
      clearTimeout(existing.stopTimer);
      existing.stopTimer = null;
    }
    return existing;
  }
  const controller = new AbortController();
  let resolveReady!: (ready: boolean) => void;
  const ready = new Promise<boolean>((resolve) => { resolveReady = resolve; });
  const hub: NativeFrameHub = {
    controller,
    fanout: new BrowserFrameFanout(),
    ready,
    producer: Promise.resolve(),
    latest: null,
    consumers: 0,
    stopTimer: null,
  };
  nativeFrameHubs.set(ticket.sessionId, hub);
  hub.producer = produceNativeFrames(ticket, hub, resolveReady).finally(() => {
    if (nativeFrameHubs.get(ticket.sessionId) === hub) nativeFrameHubs.delete(ticket.sessionId);
  });
  return hub;
}

async function produceNativeFrames(
  ticket: BrowserRuntimeTicket,
  hub: NativeFrameHub,
  resolveReady: (ready: boolean) => void,
) {
  const endpoint = browserCdpEndpoint();
  if (!endpoint) {
    resolveReady(false);
    return;
  }
  let failures = 0;
  let readySettled = false;
  while (!hub.controller.signal.aborted) {
    let screencast: BrowserCdpScreencast | undefined;
    try {
      const session = await upstreamSession(ticket, hub.controller.signal);
      if (!session.targetMarker) {
        await withUpstreamExecution(session, async () => {
          hub.controller.signal.throwIfAborted();
          if (!browserControl(ticket).dispatch.isFenced) await markActiveCdpTarget(ticket, session);
        });
      }
      if (!session.targetMarker) throw new Error("The browser CDP target could not be marked.");
      const frameTarget = session.frameTarget;
      const target = await resolveBrowserCdpTarget({ endpoint, marker: session.targetMarker, signal: hub.controller.signal });
      if (!target) throw new Error("The browser CDP target is not ready.");
      screencast = new BrowserCdpScreencast({
        webSocketUrl: target.webSocketDebuggerUrl,
        signal: hub.controller.signal,
        // Favor a stable interactive stream over high-frequency animation.
        // Twelve frames per second at a moderate JPEG quality is enough for
        // direct browser control without saturating the tunnel or main thread.
        quality: boundedIntegerEnvironment("FUSION_BROWSER_SCREENCAST_QUALITY", 70, 20, 95),
        everyNthFrame: boundedIntegerEnvironment("FUSION_BROWSER_SCREENCAST_EVERY_NTH_FRAME", 5, 1, 6),
      });
      await screencast.start();
      const bootstrapFrame = await screencast.captureScreenshot();
      publishNativeFrame(ticket.sessionId, hub, bootstrapFrame, frameTarget);
      if (!readySettled) {
        readySettled = true;
        resolveReady(true);
      }
      failures = 0;
      let nextFrame = screencast.nextFrame().then(
        (frame) => ({ kind: "frame" as const, frame }),
        (error: unknown) => ({ kind: "error" as const, error }),
      );
      while (!hub.controller.signal.aborted) {
        const event = await Promise.race([
          nextFrame,
          waitForFrameStreamTick(
            ticket.sessionId,
            boundedIntegerEnvironment("FUSION_BROWSER_STATIC_REFRESH_MS", 12_000, 2_000, 60_000),
            hub.controller.signal,
          ).then(() => ({ kind: "refresh" as const })),
        ]);
        if (hub.controller.signal.aborted) break;
        if (event.kind === "error") throw event.error;
        if (event.kind === "frame") {
          publishNativeFrame(ticket.sessionId, hub, event.frame, frameTarget);
          nextFrame = screencast.nextFrame().then(
            (frame) => ({ kind: "frame" as const, frame }),
            (error: unknown) => ({ kind: "error" as const, error }),
          );
          continue;
        }
        // Chromium can emit fewer than everyNthFrame paints for a static
        // navigation, leaving the UI on the previous page indefinitely. Input
        // completion wakes this tick immediately; an idle timeout also keeps a
        // motionless page fresh without returning to high-rate screenshots.
        publishNativeFrame(ticket.sessionId, hub, await screencast.captureScreenshot(), frameTarget);
      }
    } catch (error) {
      if (hub.controller.signal.aborted) break;
      console.warn("Fusion native browser frame producer failed.", {
        sessionId: ticket.sessionId.slice(0, 12),
        failure: error instanceof Error ? error.message : String(error),
      });
      failures += 1;
      if (failures >= 3) {
        if (!readySettled) {
          readySettled = true;
          resolveReady(false);
        }
        break;
      }
      await waitForFrameStreamTick(ticket.sessionId, failures * 120, hub.controller.signal);
    } finally {
      screencast?.close();
    }
  }
  if (!readySettled) resolveReady(false);
}

function publishNativeFrame(
  sessionId: string,
  hub: NativeFrameHub,
  frame: Awaited<ReturnType<BrowserCdpScreencast["nextFrame"]>>,
  target: string,
) {
  if (hub.controller.signal.aborted) return;
  const startedAt = performance.now();
  const revision = nextFrameRevision(sessionId);
  const viewport = frameViewport(frame.metadata);
  hub.latest = {
    frame: {
      src: `data:${frame.mimeType};base64,${Buffer.from(frame.data).toString("base64")}`,
      data: Buffer.from(frame.data),
      mimeType: frame.mimeType,
      width: viewport.width,
      height: viewport.height,
      target,
    },
    revision,
  };
  const packet = encodeBrowserFrameStreamPacket({
    version: 1,
    revision,
    mimeType: frame.mimeType,
    width: viewport.width,
    height: viewport.height,
    source: "screencast",
    capturedAt: Date.now(),
    durationMs: Math.max(0, Math.round(performance.now() - startedAt)),
  }, frame.data);
  hub.fanout.publish(packet);
  frame.ack();
}

async function streamNativeFrames(
  response: ServerResponse,
  ticket: BrowserRuntimeTicket,
  signal: AbortSignal,
) {
  const hub = createNativeFrameHub(ticket);
  if (!(await hub.ready)) return false;
  hub.consumers += 1;
  if (hub.stopTimer) {
    clearTimeout(hub.stopTimer);
    hub.stopTimer = null;
  }
  const subscription = hub.fanout.subscribe((packet) => !signal.aborted && !response.destroyed && response.write(packet));
  const handleDrain = () => subscription.drain();
  response.on("drain", handleDrain);
  try {
    await Promise.race([
      hub.producer,
      new Promise<void>((resolve) => signal.addEventListener("abort", () => resolve(), { once: true })),
    ]);
  } finally {
    response.removeListener("drain", handleDrain);
    subscription.unsubscribe();
    hub.consumers = Math.max(0, hub.consumers - 1);
    if (hub.consumers === 0 && nativeFrameHubs.get(ticket.sessionId) === hub) {
      // Pane re-layouts briefly unmount the viewer. Keep the one Chromium
      // producer warm so restoring the pane is an instant fan-out attach, not
      // another CDP/MCP startup race.
      scheduleNativeFrameHubStop(ticket.sessionId, hub);
    }
  }
  return true;
}

async function streamScreenshotFrames(
  response: ServerResponse,
  ticket: BrowserRuntimeTicket,
  signal: AbortSignal,
) {
  const targetIntervalMs = boundedIntegerEnvironment("FUSION_BROWSER_FRAME_STREAM_INTERVAL_MS", 400, 80, 2_000);
  let lastRevision = -1;
  while (!signal.aborted && !response.destroyed) {
    const startedAt = performance.now();
    const frameRead = await captureFrame(ticket);
    const durationMs = Math.max(0, Math.round(performance.now() - startedAt));
    if (frameRead.revision !== lastRevision) {
      const packet = encodeBrowserFrameStreamPacket({
        version: 1,
        revision: frameRead.revision,
        mimeType: frameRead.frame.mimeType,
        width: frameRead.frame.width,
        height: frameRead.frame.height,
        source: frameRead.source,
        capturedAt: Date.now(),
        durationMs,
      }, frameRead.frame.data);
      if (!(await writeFramePacket(response, packet, signal))) break;
      lastRevision = frameRead.revision;
    }
    const remainingDelay = Math.max(24, targetIntervalMs - durationMs);
    await waitForFrameStreamTick(ticket.sessionId, remainingDelay, signal);
  }
}

async function streamFrames(
  request: IncomingMessage,
  response: ServerResponse,
  ticket: BrowserRuntimeTicket,
) {
  const controller = new AbortController();
  const controllers = streamAbortControllers.get(ticket.sessionId) ?? new Set<AbortController>();
  controllers.add(controller);
  streamAbortControllers.set(ticket.sessionId, controllers);
  const abort = () => controller.abort();
  request.once("aborted", abort);
  response.once("close", abort);
  response.writeHead(200, {
    "Cache-Control": "private, no-store, max-age=0, no-transform",
    "Content-Type": BROWSER_FRAME_STREAM_CONTENT_TYPE,
    "X-Content-Type-Options": "nosniff",
    "X-Accel-Buffering": "no",
  });
  response.flushHeaders();

  try {
    const nativeHandled = await streamNativeFrames(response, ticket, controller.signal);
    if (!nativeHandled) await streamScreenshotFrames(response, ticket, controller.signal);
  } finally {
    request.removeListener("aborted", abort);
    controllers.delete(controller);
    if (controllers.size === 0) streamAbortControllers.delete(ticket.sessionId);
    if (!response.destroyed && !response.writableEnded) response.end();
  }
}

function json(response: ServerResponse, status: number, payload: unknown) {
  response.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store" });
  response.end(JSON.stringify(payload));
}

function brokerErrorStatus(error: unknown) {
  if (error instanceof BrowserRecoveryRequired) return 423;
  if (error instanceof BrowserActionQueueFullError) return 429;
  if (error instanceof BrowserDispatchConflict) return 409;
  if (error instanceof z.ZodError) return 400;
  const message = error instanceof Error ? error.message : "";
  if (/browser runtime (?:bearer )?ticket|authenticated browser session|session owner does not match/i.test(message)) {
    return 401;
  }
  return 503;
}

async function coordinateAgent(
  request: AuthenticatedMcpRequest,
  response: ServerResponse,
  url: URL,
  ticket: BrowserRuntimeTicket,
) {
  if (request.method === "DELETE") {
    const id = z.uuid().parse(url.searchParams.get("id"));
    const control = controls.get(ticket.sessionId);
    if (control && control.ownerKey !== ticket.ownerKey) throw new Error("The browser session owner does not match.");
    const reservation = control?.reservations.get(id);
    if (reservation) {
      reservation.controller.abort(new Error("The browser tool call was cancelled."));
      if (reservation.started) {
        json(response, 409, { error: "The browser action has not settled." });
        return;
      }
      clearTimeout(reservation.timer);
      control?.reservations.delete(id);
    }
    response.writeHead(204, { "Cache-Control": "no-store" }).end();
    return;
  }
  const { dispatch, reservations } = browserControl(ticket);
  if (url.pathname === "/coordination/agent-reservation") {
    const epoch = epochSchema.parse(await readJsonBody(request));
    dispatch.assertCurrent(epoch, null, true);
    if (reservations.size >= actionQueue.maxDepth) throw new BrowserActionQueueFullError(actionQueue.maxDepth);
    const id = randomUUID();
    const controller = new AbortController();
    const timer = setTimeout(() => {
      controller.abort(new Error("The browser tool timed out."));
      if (!reservations.get(id)?.started) reservations.delete(id);
    }, agentQueueTimeoutMs);
    timer.unref();
    reservations.set(id, { epoch, controller, timer, started: false });
    json(response, 201, { id });
    return;
  }
  const { id, toolName, input } = agentActionSchema.parse(await readJsonBody(request, 64 * 1024));
  const reservation = reservations.get(id);
  if (!reservation || reservation.started) throw new BrowserDispatchConflict("The browser tool call is no longer pending.");
  if (!FUSION_BROWSER_TOOL_ALLOWLIST.has(toolName)) throw new BrowserDispatchConflict("The browser tool is unavailable to agents.");
  assertBrowserToolNetworkInput(toolName, input);
  const disconnect = () => reservation.controller.abort(new Error("The browser tool client disconnected."));
  response.once("close", disconnect);
  if (response.destroyed) disconnect();
  reservation.started = true;
  let confirmed = true;
  try {
    const result = await executeUpstreamTool(ticket, toolName, input, {
      epoch: reservation.epoch,
      signal: reservation.controller.signal,
      agent: true,
    });
    if (!response.destroyed) json(response, 200, { result });
  } catch (error) {
    confirmed = !(error instanceof BrowserActionUnconfirmed);
    if (!response.destroyed) {
      if (!confirmed) json(response, 425, { error: "Browser action completion is unconfirmed." });
      else throw error;
    }
  } finally {
    response.off("close", disconnect);
    clearTimeout(reservation.timer);
    if (confirmed) reservations.delete(id);
  }
}

async function coordinate(
  request: AuthenticatedMcpRequest,
  response: ServerResponse,
  url: URL,
  ticket: BrowserRuntimeTicket,
) {
  if (url.pathname === "/coordination/control") {
    const { dispatch } = browserControl(ticket);
    if (request.method === "POST") {
      const intent = z.discriminatedUnion("action", [
        z.object({ action: z.literal("claim"), minutes: z.number().int().min(1).max(30) }),
        z.object({ action: z.literal("release") }),
      ]).parse(await readJsonBody(request));
      if (intent.action === "claim") {
        const { maxSessionsPerOwner, maxSessionsTotal } = limits();
        const held = [...controls.values()].filter(({ dispatch }) => dispatch.holdsControlSlot);
        if (!dispatch.holdsControlSlot && (held.length >= maxSessionsTotal
          || held.filter(({ ownerKey }) => ownerKey === ticket.ownerKey).length >= maxSessionsPerOwner)) {
          throw new BrowserDispatchConflict("All browser control slots are in use.");
        }
        await dispatch.claim(intent.minutes * 60_000);
      } else {
        dispatch.release();
      }
    } else if (request.method !== "GET") {
      response.writeHead(405).end();
      return;
    }
    json(response, 200, { control: dispatch.state(), epoch: dispatch.epoch, needsSnapshot: dispatch.needsSnapshot, queueDepth: dispatch.depth });
    return;
  }
  if ((url.pathname === "/coordination/agent-reservation" && request.method === "POST")
    || (url.pathname === "/coordination/agent-action" && (request.method === "POST" || request.method === "DELETE"))) {
    await coordinateAgent(request, response, url, ticket);
    return;
  }
  if (url.pathname === "/coordination/session" && request.method === "DELETE") {
    if (await resetSession(ticket)) {
      json(response, 200, { notice: "The browser lost track of an action and was restarted." });
    } else {
      response.writeHead(204, { "Cache-Control": "no-store" }).end();
    }
    return;
  }
  if (url.pathname === "/coordination/action" && request.method === "POST") {
    const body = await readJsonBody(request);
    const action = queuedActionSchema.parse((body as { action?: unknown })?.action);
    const { dispatch } = browserControl(ticket);
    const epoch = dispatch.epoch;
    const signal = AbortSignal.timeout(agentQueueTimeoutMs);
    dispatch.assertCurrent(epoch, signal, false);
    const queued = actionQueue.enqueue(
      ticket.sessionId,
      action,
      (candidate) => executeQueuedAction(ticket, candidate, epoch, signal),
    );
    // Completion is deliberately owned and retained by this long-lived
    // process. Attach a rejection observer so a failed input does not become
    // an unhandled process rejection while clients poll its durable receipt.
    void queued.completion.catch(() => undefined);
    json(response, 202, { receipt: queued.receipt });
    return;
  }
  if (url.pathname === "/coordination/receipt" && request.method === "GET") {
    const actionId = z.string().regex(/^[a-f0-9]{24}$/).parse(url.searchParams.get("actionId"));
    const waitMs = z.coerce.number().int().min(0).max(30_000).catch(0).parse(url.searchParams.get("waitMs") ?? 0);
    const receipt = waitMs > 0
      ? await actionQueue.waitForReceipt(ticket.sessionId, actionId, waitMs)
      : actionQueue.receipt(ticket.sessionId, actionId);
    if (!receipt) json(response, 404, { error: "Browser action receipt not found." });
    else json(response, 200, { receipt });
    return;
  }
  if (url.pathname === "/coordination/stream" && request.method === "GET") {
    await streamFrames(request, response, ticket);
    return;
  }
  if (url.pathname === "/coordination/frame" && request.method === "GET") {
    const startedAt = performance.now();
    const frameRead = await captureFrame(ticket, true);
    const durationMs = Math.max(0, Math.round(performance.now() - startedAt));
    const knownRevision = Number.parseInt(url.searchParams.get("frameRevision") ?? "", 10);
    const headers = {
      "Cache-Control": "private, no-store, max-age=0",
      "Content-Type": frameRead.frame.mimeType,
      "X-Fusion-Viewport-Width": String(frameRead.frame.width),
      "X-Fusion-Viewport-Height": String(frameRead.frame.height),
      "X-Fusion-Frame-Revision": String(frameRead.revision),
      "X-Fusion-Frame-Source": frameRead.source,
      "X-Fusion-Frame-Duration": String(durationMs),
      ...(frameRead.frame.target ? { "X-Fusion-Frame-Target": frameRead.frame.target } : {}),
    };
    if (Number.isSafeInteger(knownRevision) && knownRevision === frameRead.revision) {
      response.writeHead(204, headers).end();
    } else {
      response.writeHead(200, { ...headers, "Content-Length": String(frameRead.frame.data.byteLength) });
      response.end(frameRead.frame.data);
    }
    return;
  }
  if (url.pathname === "/coordination/frame" && request.method === "DELETE") {
    frameBroker.invalidate(ticket.sessionId);
    const nativeHub = nativeFrameHubs.get(ticket.sessionId);
    if (nativeHub) nativeHub.latest = null;
    wakeFrameStreams(ticket.sessionId);
    response.writeHead(204, { "Cache-Control": "no-store" }).end();
    return;
  }
  response.writeHead(404).end();
}

async function start() {
  const tools = await discoverProxyTools();
  const mcpServer = new MCPServer({
    id: "fusion-browser-broker",
    name: "Fusion Browser Broker",
    version: "1.0.0",
    tools,
  });
  const server = createServer(async (request: AuthenticatedMcpRequest, response: ServerResponse) => {
    let requestPath = "/";
    try {
      const url = new URL(request.url ?? "/", `http://${request.headers.host ?? "localhost"}`);
      requestPath = url.pathname;
      if (url.pathname === "/healthz") {
        response.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
        response.end(JSON.stringify({
          ready: true,
          sessions: sessions.size,
          streams: [...streamAbortControllers.values()].reduce((total, active) => total + active.size, 0),
          tools: Object.keys(tools).length,
        }));
        return;
      }
      if (url.pathname.startsWith("/coordination/")) {
        const ticket = authenticate(request);
        await coordinate(request, response, url, ticket);
        return;
      }
      if (url.pathname !== "/mcp") {
        response.writeHead(404).end();
        return;
      }
      authenticate(request);
      const disconnect = new AbortController();
      response.once("close", () => disconnect.abort(new Error("The browser tool client disconnected.")));
      if (request.auth) request.auth.extra = { ...request.auth.extra, disconnectSignal: disconnect.signal };
      await mcpServer.startHTTP({ url, httpPath: "/mcp", req: request, res: response });
    } catch (error) {
      const status = brokerErrorStatus(error);
      console.error("Fusion browser broker request failed", {
        method: request.method ?? "UNKNOWN",
        path: requestPath,
        status,
        error: error instanceof Error ? error.message : "Unknown browser broker failure",
      });
      if (response.headersSent) {
        response.end();
        return;
      }
      json(response, status, {
        error: error instanceof Error ? error.message : "The browser runtime request failed.",
        ...(error instanceof BrowserActionQueueFullError ? { maxDepth: error.maxDepth } : {}),
      });
    }
  });
  server.listen(PORT, "0.0.0.0", () => console.log(`Fusion browser broker listening on ${PORT}`));
}

void start().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
