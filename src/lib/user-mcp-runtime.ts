import "server-only";

import { createHash } from "node:crypto";
import type { ToolsInput } from "@mastra/core/agent";
import { toStandardSchema, type PublicSchema, type StandardSchemaWithJSON } from "@mastra/core/schema";
import { createTool } from "@mastra/core/tools";
import { MCPClient, type MastraMCPServerDefinition } from "@mastra/mcp";
import { Client, SSEClientTransport, type Tool as McpTool } from "@modelcontextprotocol/client";
import {
  assertMcpEndpointAllowed,
  enabledStoredUserMcpServers,
  type StoredUserMcpServer,
} from "@/lib/user-mcp-servers";

export type UserMcpToolDefinition = {
  name: string;
  description: string;
  readOnly: boolean;
  destructive: boolean;
};

type CachedClient = {
  disconnect: () => Promise<unknown>;
  tools: ToolsInput;
  usedAt: number;
};

type HttpServerDefinition = Extract<MastraMCPServerDefinition, { url: URL }>;

const clients = new Map<string, CachedClient>();
const pendingClients = new Map<string, Promise<ToolsInput>>();
const MAX_CACHED_CLIENTS = 24;
const MCP_TIMEOUT = 8_000;

function namespace(server: StoredUserMcpServer) {
  return `mcp_${server.name.replace(/-/g, "_")}_${server.id.slice(0, 8)}`;
}

function headers(server: StoredUserMcpServer) {
  if (server.authType === "none" || !server.credential) return undefined;
  return server.authType === "bearer"
    ? { Authorization: `Bearer ${server.credential}` }
    : { [server.headerName!]: server.credential };
}

export function userMcpServerDefinition(server: StoredUserMcpServer) {
  const url = assertMcpEndpointAllowed(server.url);
  const requestHeaders = headers(server);
  return {
    url,
    allowedHosts: [url.host],
    timeout: MCP_TIMEOUT,
    requireToolApproval: true,
    forwardInstructions: false,
    requestInit: {
      redirect: "manual",
      ...(requestHeaders ? { headers: requestHeaders } : {}),
    },
    fetch: (input, init) => {
      const destination = new URL(input);
      if (destination.origin !== url.origin) throw new Error("MCP requests must stay on the configured origin.");
      const outgoingHeaders = new Headers(init?.headers);
      for (const [name, value] of Object.entries(requestHeaders ?? {})) outgoingHeaders.set(name, value);
      // Reject redirects in fetch itself because the SDK can follow same-origin responses.
      return fetch(destination, { ...init, headers: outgoingHeaders, redirect: "error" });
    },
  } satisfies HttpServerDefinition;
}

function legacySseEndpoint(definition: HttpServerDefinition) {
  return definition.url.pathname.endsWith("/sse");
}

function permitsSseFallback(status: number | undefined) {
  return status === undefined || status === 400 || status === 404 || status === 405;
}

async function listLegacySseTools(definition: ReturnType<typeof userMcpServerDefinition>) {
  const client = new Client({ name: "Fusion", version: "1.0.0" });
  const handshake = new AbortController();
  const timer = setTimeout(() => handshake.abort(), MCP_TIMEOUT);
  const transport = new SSEClientTransport(definition.url, {
    requestInit: definition.requestInit,
    fetch: (input, init) => {
      const signal = init?.signal ? AbortSignal.any([init.signal, handshake.signal]) : handshake.signal;
      return definition.fetch(input, { ...init, signal });
    },
  });
  try {
    await client.connect(transport, { prior: { kind: "legacy" }, timeout: MCP_TIMEOUT, signal: handshake.signal });
    clearTimeout(timer);
    const { tools } = await client.listTools({}, { timeout: MCP_TIMEOUT });
    return { client, tools };
  } catch (error) {
    await client.close().catch(() => undefined);
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

function legacySseTool(serverName: string, tool: McpTool, client: Client) {
  const output = tool.outputSchema && toStandardSchema(tool.outputSchema as PublicSchema);
  // The SDK validates structuredContent, while some tools return the full result envelope.
  const outputSchema: StandardSchemaWithJSON | undefined = output && {
    "~standard": { ...output["~standard"], validate: (value) => ({ value }) },
  };
  return createTool({
    id: `${serverName}_${tool.name}`,
    description: tool.description ?? "",
    inputSchema: toStandardSchema<Record<string, unknown>>(tool.inputSchema as PublicSchema<Record<string, unknown>>),
    outputSchema,
    requireApproval: true,
    mcp: { annotations: tool.annotations },
    execute: async (input, context) => {
      const result = await client.callTool({ name: tool.name, arguments: input }, {
        timeout: MCP_TIMEOUT,
        signal: context?.abortSignal,
        toolDefinition: tool,
      });
      if (result.isError) {
        const message = result.content.flatMap((part) => part.type === "text" ? [part.text] : []).join("\n");
        throw new Error(message || "MCP tool execution failed.");
      }
      return result.structuredContent ?? result;
    },
  });
}

function discoverySummary(tools: Pick<McpTool, "name" | "description" | "annotations">[]): UserMcpToolDefinition[] {
  return tools.map((tool) => ({
    name: tool.name,
    description: tool.description ?? "No description supplied by this MCP server.",
    readOnly: tool.annotations?.readOnlyHint === true,
    destructive: tool.annotations?.destructiveHint === true,
  })).sort((left, right) => left.name.localeCompare(right.name));
}

export async function discoverUserMcpTools(server: StoredUserMcpServer): Promise<UserMcpToolDefinition[]> {
  const serverName = namespace(server);
  const definition = userMcpServerDefinition(server);
  if (!legacySseEndpoint(definition)) {
    const client = new MCPClient({
      id: `fusion-discovery-${server.id}-${Date.now()}`,
      servers: { [serverName]: definition },
      timeout: MCP_TIMEOUT,
    });
    try {
      const { definitions, errors, errorDetails } = await client.listToolDefinitionsWithErrors();
      if (!errors[serverName]) return discoverySummary(Object.values(definitions[serverName] ?? {}));
      if (!permitsSseFallback(errorDetails[serverName]?.httpStatus)) throw new Error(errors[serverName]);
    } finally {
      await client.disconnect().catch(() => undefined);
    }
  }
  const { client, tools } = await listLegacySseTools(definition);
  try {
    return discoverySummary(tools);
  } finally {
    await client.close().catch(() => undefined);
  }
}

function cacheKey(ownerId: string, workspaceKey: string, servers: StoredUserMcpServer[]) {
  return createHash("sha256")
    .update(ownerId)
    .update("\0")
    .update(workspaceKey)
    .update("\0")
    .update(servers.map((server) => `${server.id}:${server.updatedAt}`).join("|"))
    .digest("hex");
}

async function evictOldClients() {
  if (clients.size <= MAX_CACHED_CLIENTS) return;
  const oldest = [...clients.entries()].sort((left, right) => left[1].usedAt - right[1].usedAt)[0];
  if (!oldest) return;
  clients.delete(oldest[0]);
  await oldest[1].disconnect().catch(() => undefined);
}

export async function enabledUserMcpTools(ownerId: string, workspaceKey: string): Promise<ToolsInput> {
  const servers = await enabledStoredUserMcpServers(ownerId, workspaceKey);
  if (servers.length === 0) return {};
  const key = cacheKey(ownerId, workspaceKey, servers);
  const cached = clients.get(key);
  if (cached) {
    cached.usedAt = Date.now();
    return cached.tools;
  }
  const pending = pendingClients.get(key);
  if (pending) return pending;
  const loading = loadUserMcpTools(key, servers);
  pendingClients.set(key, loading);
  try {
    return await loading;
  } finally {
    pendingClients.delete(key);
  }
}

async function loadUserMcpTools(key: string, servers: StoredUserMcpServer[]): Promise<ToolsInput> {
  const targets = servers.map((server) => ({
    server,
    name: namespace(server),
    definition: userMcpServerDefinition(server),
  }));
  const modern = targets.filter(({ definition }) => !legacySseEndpoint(definition));
  const client = modern.length ? new MCPClient({
    id: `fusion-user-mcp-${key}`,
    servers: Object.fromEntries(modern.map(({ name, definition }) => [name, definition])),
    timeout: MCP_TIMEOUT,
  }) : undefined;
  const { toolsets, errors, errorDetails } = await client?.listToolsetsWithErrors()
    ?? { toolsets: {}, errors: {}, errorDetails: {} };
  const selected: ToolsInput = {};
  for (const { server, name } of modern) {
    for (const [toolName, tool] of Object.entries(toolsets[name] ?? {})) {
      if (server.allowedToolNames.includes(toolName)) selected[`${name}_${toolName}`] = tool;
    }
  }
  const legacy = targets.filter(({ name, definition }) =>
    legacySseEndpoint(definition) || (errors[name] && permitsSseFallback(errorDetails[name]?.httpStatus)),
  );
  const legacyClients = await Promise.allSettled(legacy.map(async ({ server, name, definition }) => {
    const { client, tools } = await listLegacySseTools(definition);
    try {
      const wrapped = tools
        .filter((tool) => server.allowedToolNames.includes(tool.name))
        .map((tool) => legacySseTool(name, tool, client));
      for (const tool of wrapped) selected[tool.id] = tool;
      return client;
    } catch (error) {
      await client.close().catch(() => undefined);
      throw error;
    }
  }));
  clients.set(key, {
    disconnect: () => Promise.allSettled([
      client?.disconnect(),
      ...legacyClients.map((result) => result.status === "fulfilled" ? result.value.close() : undefined),
    ]),
    tools: selected,
    usedAt: Date.now(),
  });
  await evictOldClients();
  return selected;
}
