import "server-only";

import { createHash } from "node:crypto";
import type { ToolsInput } from "@mastra/core/agent";
import { MCPClient, type MastraMCPServerDefinition } from "@mastra/mcp";
import { z } from "zod";
import { recordBrowserAuditEvent, sanitizeBrowserAuditLocation } from "@/lib/browser-audit";
import { assertBrowserToolNetworkInput } from "@/lib/browser-network-policy";
import { signBrowserRuntimeTicket } from "@/lib/browser-runtime-ticket";
import { browserToolText } from "@/lib/browser-tool-result";
import { executeBrokerAgentAction, readBrokerBrowserControl } from "@/lib/browser-broker-client";
import { isRecoverableBrowserTransportError } from "@/lib/browser-transport-error";

export { isRecoverableBrowserTransportError } from "@/lib/browser-transport-error";

const browserSessionPartSchema = z.string().trim().min(1).max(320);

import { browserAgentToolName, FUSION_BROWSER_TOOL_ALLOWLIST } from "@/lib/browser-tool-policy";
export { FUSION_BROWSER_TOOL_ALLOWLIST } from "@/lib/browser-tool-policy";

// Raw pointer input is intentionally available only to Fusion's authenticated
// human control surface. It is not returned from enabledBrowserMcpTools(), so
// agents remain constrained to semantic, approval-gated page targets.
export const FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST = new Set([
  ...FUSION_BROWSER_TOOL_ALLOWLIST,
  "browser_mouse_click_xy",
  "browser_mouse_down",
  "browser_mouse_move_xy",
  "browser_mouse_up",
]);

export type FusionBrowserRuntimeStatus = {
  enabled: boolean;
  implementation: "Playwright MCP";
  isolation: "identity-chat-workspace-dedicated-worker";
  approval: "always";
  tools: string[];
  limits: BrowserRuntimeLimits;
};

export type BrowserRuntimeLimits = {
  maxSessionsPerOwner: number;
  maxSessionsTotal: number;
  idleMinutes: number;
  maxSessionMinutes: number;
};

export type BrowserControlLease = {
  mode: "shared" | "user";
  expiresAt: string | null;
  remainingSeconds: number;
};

export type BrowserAgentRunTools = {
  state: "ready" | "disabled" | "unavailable";
  tools: ToolsInput;
};

type CachedBrowserClient = {
  client: MCPClient;
  tools: ToolsInput;
  ownerKey: string;
  createdAt: number;
  usedAt: number;
};

type ExecutableBrowserTool = {
  execute?: (input: Record<string, unknown>, context: never) => Promise<unknown>;
};

const clients = new Map<string, CachedBrowserClient>();
let browserClientMutationTail = Promise.resolve();

function boundedIntegerEnvironment(name: string, fallback: number, minimum: number, maximum: number) {
  const raw = process.env[name]?.trim() ?? "";
  if (!/^\d+$/.test(raw)) return fallback;
  const parsed = Number.parseInt(raw, 10);
  return Math.max(minimum, Math.min(maximum, parsed));
}

export function browserRuntimeLimits(): BrowserRuntimeLimits {
  const maxSessionsPerOwner = boundedIntegerEnvironment("FUSION_BROWSER_MAX_SESSIONS_PER_OWNER", 3, 1, 8);
  return {
    maxSessionsPerOwner,
    maxSessionsTotal: Math.max(
      maxSessionsPerOwner,
      boundedIntegerEnvironment("FUSION_BROWSER_MAX_SESSIONS_TOTAL", 24, 4, 64),
    ),
    idleMinutes: boundedIntegerEnvironment("FUSION_BROWSER_IDLE_MINUTES", 20, 5, 120),
    maxSessionMinutes: boundedIntegerEnvironment("FUSION_BROWSER_MAX_SESSION_MINUTES", 240, 30, 1_440),
  };
}

export function browserSessionExpiryReason(
  session: Pick<CachedBrowserClient, "createdAt" | "usedAt">,
  now = Date.now(),
  limits = browserRuntimeLimits(),
): "idle" | "max-age" | null {
  if (now - session.createdAt >= limits.maxSessionMinutes * 60_000) return "max-age";
  if (now - session.usedAt >= limits.idleMinutes * 60_000) return "idle";
  return null;
}

function configuredBrowserUrl() {
  const configured = process.env.FUSION_BROWSER_MCP_URL?.trim();
  if (!configured) return null;
  const url = new URL(configured);
  if (!/^https?:$/.test(url.protocol) || url.username || url.password || url.hash) {
    throw new Error("FUSION_BROWSER_MCP_URL must be an HTTP(S) URL without embedded credentials or fragments.");
  }
  return url;
}

export function browserRuntimeStatus(): FusionBrowserRuntimeStatus {
  return {
    enabled: Boolean(process.env.FUSION_BROWSER_MCP_URL?.trim()),
    implementation: "Playwright MCP",
    isolation: "identity-chat-workspace-dedicated-worker",
    approval: "always",
    tools: [...FUSION_BROWSER_TOOL_ALLOWLIST].sort(),
    limits: browserRuntimeLimits(),
  };
}

export function browserMcpServerDefinition(): MastraMCPServerDefinition | null {
  const url = configuredBrowserUrl();
  if (!url) return null;
  return {
    url,
    allowedHosts: [url.host],
    timeout: 20_000,
    requireToolApproval: true,
    forwardInstructions: false,
  };
}

function browserMcpSessionDefinition(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
): MastraMCPServerDefinition | null {
  const definition = browserMcpServerDefinition();
  if (!definition || !(definition.url instanceof URL)) return definition;
  if (!process.env.FUSION_BROWSER_RUNTIME_SECRET?.trim()) return definition;
  const httpDefinition = definition as Extract<MastraMCPServerDefinition, { url: URL }>;
  const sessionId = sessionKey(ownerId, threadId, workspaceKey, httpDefinition.url);
  const ownerKey = browserOwnerKey(ownerId);
  return {
    ...httpDefinition,
    fetch: async (input: string | URL | Request, init?: RequestInit) => {
      const headers = new Headers(init?.headers);
      headers.set("Authorization", `Bearer ${signBrowserRuntimeTicket({ sessionId, ownerKey, purpose: "human-mcp" })}`);
      // Browser broker requests never follow cross-origin redirects. Keeping
      // the hop explicit prevents a signed runtime ticket from being replayed
      // to any destination other than the configured broker allowlist.
      return fetch(input, { ...init, headers, redirect: "manual" });
    },
  };
}

export function browserBrokerSessionCredentials(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
) {
  const definition = browserMcpServerDefinition();
  if (!definition || !(definition.url instanceof URL)) {
    throw new Error("Fusion's isolated browser runtime is unavailable.");
  }
  if (!process.env.FUSION_BROWSER_RUNTIME_SECRET?.trim()) {
    throw new Error("Fusion's browser runtime secret is unavailable.");
  }
  const sessionId = sessionKey(ownerId, threadId, workspaceKey, definition.url);
  const ownerKey = browserOwnerKey(ownerId);
  return {
    url: new URL("/coordination", definition.url),
    token: signBrowserRuntimeTicket({ sessionId, ownerKey }),
  };
}

export function selectSafeBrowserTools(tools: ToolsInput, namespace = "mcp_browser") {
  const selected: ToolsInput = {};
  const prefix = `${namespace}_`;
  for (const [toolName, tool] of Object.entries(tools)) {
    if (!toolName.startsWith(prefix)) continue;
    const advertisedName = toolName.slice(prefix.length);
    if (FUSION_BROWSER_TOOL_ALLOWLIST.has(advertisedName)) selected[toolName] = tool;
  }
  return selected;
}

function selectBrowserRuntimeTools(tools: ToolsInput, namespace = "mcp_browser") {
  const selected: ToolsInput = {};
  const prefix = `${namespace}_`;
  for (const [toolName, tool] of Object.entries(tools)) {
    if (!toolName.startsWith(prefix)) continue;
    const advertisedName = toolName.slice(prefix.length);
    if (FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST.has(advertisedName)) selected[toolName] = tool;
  }
  return selected;
}

function sessionKey(ownerId: string, threadId: string, workspaceKey: string, url: URL) {
  return createHash("sha256")
    .update(browserSessionPartSchema.parse(ownerId))
    .update("\0")
    .update(browserSessionPartSchema.parse(threadId))
    .update("\0")
    .update(browserSessionPartSchema.parse(workspaceKey))
    .update("\0")
    .update(url.href)
    .digest("hex");
}

export function guardBrowserToolsForNetwork(tools: ToolsInput): ToolsInput {
  const guarded: ToolsInput = {};
  for (const [namespacedName, tool] of Object.entries(tools)) {
    const executable = tool as ExecutableBrowserTool;
    if (!executable.execute) {
      guarded[namespacedName] = tool;
      continue;
    }
    const toolName = namespacedName.replace(/^mcp_browser_/, "");
    guarded[namespacedName] = {
      ...tool,
      execute: async (input: Record<string, unknown>, context: never) => {
        assertBrowserToolNetworkInput(toolName, input);
        return executable.execute?.(input, context);
      },
    } as typeof tool;
  }
  return guarded;
}

const agentAuditLabels: Record<string, string> = {
  browser_click: "Clicked a page control",
  browser_drag: "Dragged a page control",
  browser_fill_form: "Filled a form (values redacted)",
  browser_find: "Searched the current page (query redacted)",
  browser_handle_dialog: "Handled a page dialog",
  browser_hover: "Hovered a page control",
  browser_mouse_wheel: "Scrolled the page",
  browser_navigate: "Navigated the browser",
  browser_navigate_back: "Went back",
  browser_press_key: "Pressed a browser key",
  browser_resize: "Resized the browser viewport",
  browser_select_option: "Selected an option (value redacted)",
  browser_snapshot: "Inspected the accessible page",
  browser_tabs: "Changed browser tabs",
  browser_take_screenshot: "Captured the current page",
  browser_type: "Entered text (content redacted)",
  browser_wait_for: "Waited for a page state",
};

function auditBrowserToolsForAgent(
  tools: ToolsInput,
  ownerId: string,
  threadId: string,
  workspaceKey: string,
): ToolsInput {
  const audited: ToolsInput = {};
  for (const [namespacedName, tool] of Object.entries(tools)) {
    const executable = tool as ExecutableBrowserTool;
    if (!executable.execute) {
      audited[namespacedName] = tool;
      continue;
    }
    const action = namespacedName.replace(/^mcp_browser_/, "");
    audited[namespacedName] = {
      ...tool,
      execute: async (input: Record<string, unknown>, context: never) => {
        const startedAt = Date.now();
        try {
          const result = await executable.execute?.(input, context);
          await recordBrowserAuditEvent(ownerId, {
            threadId,
            workspaceKey,
            actor: "agent",
            action,
            label: agentAuditLabels[action] ?? "Used a browser tool",
            status: "success",
            location: sanitizeBrowserAuditLocation(typeof input.url === "string" ? input.url : null),
            durationMs: Date.now() - startedAt,
          }).catch(() => undefined);
          return result;
        } catch (error) {
          await recordBrowserAuditEvent(ownerId, {
            threadId,
            workspaceKey,
            actor: "agent",
            action,
            label: agentAuditLabels[action] ?? "Used a browser tool",
            status: error instanceof Error && /held by the user/i.test(error.message) ? "blocked" : "failure",
            location: sanitizeBrowserAuditLocation(typeof input.url === "string" ? input.url : null),
            durationMs: Date.now() - startedAt,
          }).catch(() => undefined);
          throw error;
        }
      },
    } as typeof tool;
  }
  return audited;
}

function browserOwnerKey(ownerId: string) {
  return createHash("sha256").update(browserSessionPartSchema.parse(ownerId)).digest("hex");
}

async function disconnectBrowserClient(
  key: string,
  cached: CachedBrowserClient,
) {
  clients.delete(key);
  await cached.client.disconnect().catch(() => undefined);
}

async function discardBrokenBrowserClient(key: string, expectedTools: ToolsInput) {
  await withBrowserClientMutation(async () => {
    const cached = clients.get(key);
    // A concurrent request may already have replaced the failed transport. Do
    // not disconnect that fresh client just because an older closure failed.
    if (!cached || cached.tools !== expectedTools) return;
    await disconnectBrowserClient(key, cached);
  });
}

async function evictOldestBrowserClient(ownerKey?: string) {
  const oldest = [...clients.entries()]
    .filter(([, cached]) => !ownerKey || cached.ownerKey === ownerKey)
    .sort((left, right) => left[1].usedAt - right[1].usedAt)[0];
  if (!oldest) return;
  await disconnectBrowserClient(oldest[0], oldest[1]);
}

async function pruneExpiredBrowserClients(now: number, limits: BrowserRuntimeLimits) {
  for (const [key, cached] of [...clients.entries()]) {
    if (browserSessionExpiryReason(cached, now, limits)) {
      await disconnectBrowserClient(key, cached);
    }
  }
}

async function reserveBrowserClientSlot(ownerKey: string, limits: BrowserRuntimeLimits) {
  while ([...clients.values()].filter((cached) => cached.ownerKey === ownerKey).length >= limits.maxSessionsPerOwner) {
    await evictOldestBrowserClient(ownerKey);
  }
  while (clients.size >= limits.maxSessionsTotal) {
    await evictOldestBrowserClient();
  }
}

async function withBrowserClientMutation<T>(operation: () => Promise<T>): Promise<T> {
  const previous = browserClientMutationTail;
  let release!: () => void;
  browserClientMutationTail = new Promise<void>((resolve) => { release = () => resolve(); });
  await previous;
  try {
    return await operation();
  } finally {
    release();
  }
}

export async function resetBrowserMcpSession(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
) {
  const definition = browserMcpServerDefinition();
  if (!definition || !(definition.url instanceof URL)) return false;
  const key = sessionKey(ownerId, threadId, workspaceKey, definition.url);
  return withBrowserClientMutation(async () => {
    const cached = clients.get(key);
    if (!cached) {
      return false;
    }
    await disconnectBrowserClient(key, cached);
    return true;
  });
}

async function browserMcpTools(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
): Promise<ToolsInput> {
  const definition = browserMcpSessionDefinition(ownerId, threadId, workspaceKey);
  if (!definition || !(definition.url instanceof URL)) return {};
  const key = sessionKey(ownerId, threadId, workspaceKey, definition.url);
  return withBrowserClientMutation(async () => {
    const now = Date.now();
    const limits = browserRuntimeLimits();
    await pruneExpiredBrowserClients(now, limits);
    const cached = clients.get(key);
    if (cached) {
      cached.usedAt = now;
      return cached.tools;
    }

    const ownerKey = browserOwnerKey(ownerId);
    await reserveBrowserClientSlot(ownerKey, limits);
    const client = new MCPClient({
      id: `fusion-browser-${key}`,
      servers: { mcp_browser: definition },
      timeout: 20_000,
    });
    const { tools, errors } = await client.listToolsWithErrors();
    if (errors.mcp_browser) {
      await client.disconnect().catch(() => undefined);
      throw new Error("Fusion's isolated browser runtime is unavailable.");
    }
    const selected = selectBrowserRuntimeTools(tools);
    clients.set(key, { client, tools: selected, ownerKey, createdAt: now, usedAt: now });
    return selected;
  });
}

async function executeBrowserMcpToolWithRecovery(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
  toolName: string,
  input: Record<string, unknown>,
) {
  const definition = browserMcpSessionDefinition(ownerId, threadId, workspaceKey);
  if (!definition || !(definition.url instanceof URL)) {
    throw new Error("Fusion's isolated browser runtime is unavailable.");
  }
  const key = sessionKey(ownerId, threadId, workspaceKey, definition.url);
  let lastError: unknown;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const tools = await browserMcpTools(ownerId, threadId, workspaceKey);
    const executable = tools[`mcp_browser_${toolName}`] as ExecutableBrowserTool | undefined;
    if (!executable?.execute) throw new Error("Fusion's isolated browser runtime is unavailable.");
    try {
      return await executable.execute(input, {} as never);
    } catch (error) {
      lastError = error;
      if (attempt > 0 || !isRecoverableBrowserTransportError(error)) throw error;
      await discardBrokenBrowserClient(key, tools);
    }
  }
  throw lastError;
}

export async function enabledBrowserMcpTools(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
  clientSignal?: AbortSignal,
): Promise<ToolsInput> {
  const session = { ownerId, threadId, workspaceKey };
  const permit = await readBrokerBrowserControl(session);
  if (permit.control.mode === "user") return {};
  const available = selectSafeBrowserTools(await browserMcpTools(ownerId, threadId, workspaceKey));
  const tools: ToolsInput = {};
  for (const [name, tool] of Object.entries(available)) {
    if (!(tool as ExecutableBrowserTool).execute) continue;
    const toolName = name.replace(/^mcp_browser_/, "");
    tools[name] = {
      ...tool,
      execute: async (input: Record<string, unknown>, context: { abortSignal?: AbortSignal }) => {
        const signal = clientSignal && context?.abortSignal
          ? AbortSignal.any([clientSignal, context.abortSignal])
          : clientSignal ?? context?.abortSignal;
        const result = await executeBrokerAgentAction(session, permit, toolName, input, signal);
        if (result.isError) throw new Error(browserToolText(result) || "The browser tool failed.");
        if (result.structuredContent && typeof result.structuredContent === "object") {
          Object.defineProperty(result.structuredContent, Symbol.for("mastra.mcp.callToolContent"), { value: result.content });
        }
        return result.structuredContent ?? result;
      },
    } as typeof tool;
  }
  const guarded = auditBrowserToolsForAgent(guardBrowserToolsForNetwork(tools), ownerId, threadId, workspaceKey);
  // Mastra persists the tool name with the suspended call. Changing the lease
  // changes the available tool identity across approval and reload requests.
  return Object.fromEntries(Object.entries(guarded).map(([name, tool]) => {
    const scopedName = browserAgentToolName(name, permit.epoch.leaseId);
    return [scopedName, { ...tool, id: scopedName }];
  }));
}

/**
 * Resolve the browser tools once at the request boundary so a chat run knows
 * whether its shared page is actually attached. The old lazy resolver caught
 * every MCP error and silently handed the model an empty tool list, which made
 * an open browser pane and the agent disagree about what was available.
 */
export async function browserAgentRunTools(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
  clientSignal?: AbortSignal,
): Promise<BrowserAgentRunTools> {
  if (!browserRuntimeStatus().enabled) return { state: "disabled", tools: {} };
  try {
    const tools = await enabledBrowserMcpTools(ownerId, threadId, workspaceKey, clientSignal);
    return Object.keys(tools).length > 0
      ? { state: "ready", tools }
      : { state: "unavailable", tools: {} };
  } catch {
    return { state: "unavailable", tools: {} };
  }
}

/** Read-only bridge for subscription CLIs, which cannot join Fusion's in-process
 * MCP client. It lets those models see the currently shared page without
 * implying that they can actuate it. Mastra-backed runs receive the real tools.
 */
export async function readSharedBrowserPageContext(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
  signal?: AbortSignal,
) {
  if (!browserRuntimeStatus().enabled) return null;
  try {
    const session = { ownerId, threadId, workspaceKey };
    const permit = await readBrokerBrowserControl(session);
    if (permit.control.mode === "user") return null;
    const result = await executeBrokerAgentAction(session, permit, "browser_snapshot", { depth: 10 }, signal);
    if (result.isError) return null;
    const latest = await readBrokerBrowserControl(session);
    if (latest.control.mode === "user" || latest.epoch.leaseId !== permit.epoch.leaseId) return null;
    const text = browserToolText(result).trim();
    return text ? text.slice(0, 24_000) : null;
  } catch {
    return null;
  }
}

export async function executeBrowserMcpTool(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
  toolName: string,
  input: Record<string, unknown>,
) {
  if (!FUSION_BROWSER_DIRECT_USER_TOOL_ALLOWLIST.has(toolName)) {
    throw new Error("That browser action is not available in Fusion.");
  }
  assertBrowserToolNetworkInput(toolName, input);
  // Direct user controls intentionally use the raw shared session. Agent tools
  // receive a guarded view that pauses while a user-control lease is active.
  return executeBrowserMcpToolWithRecovery(ownerId, threadId, workspaceKey, toolName, input);
}

export async function executeBrowserDirectPointerClick(
  ownerId: string,
  threadId: string,
  workspaceKey: string,
  x: number,
  y: number,
) {
  // One MCP round trip is materially faster and less error-prone than three
  // separately transported move/down/up calls. The direct coordinate tool is
  // still human-only and never appears in the agent's allowlisted toolset.
  return executeBrowserMcpToolWithRecovery(
    ownerId,
    threadId,
    workspaceKey,
    "browser_mouse_click_xy",
    { x, y, button: "left" },
  );
}
