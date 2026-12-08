import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import { createServer, type ServerResponse } from "node:http";
import os from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-user-mcp-test-"));
process.env.FUSION_MCP_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-mcp-test-secret-that-is-long-enough-2026";
process.env.FUSION_MCP_HOST_ALLOWLIST = "tools.example.test,127.0.0.1:43111";

const {
  createUserMcpServer,
  deleteUserMcpServer,
  enabledStoredUserMcpServers,
  listUserMcpServers,
  updateUserMcpServer,
  UserMcpServerError,
} = await import("../src/lib/user-mcp-servers");
const { discoverUserMcpTools, enabledUserMcpTools, userMcpServerDefinition } = await import("../src/lib/user-mcp-runtime");
const { requiresAgentApproval } = await import("../src/lib/agent-access");

try {
  const owner = "workos-user-mcp-owner";
  const otherOwner = "workos-user-mcp-other";
  const browserWorkspace = "browser-browser";
  const serverWorkspace = "server-example-compute-5";
  const server = await createUserMcpServer(owner, {
    name: "project-tools",
    description: "Repository tools",
    url: "https://tools.example.test/mcp",
    authType: "bearer",
    credential: "private-mcp-token-value",
    allowedToolNames: ["read_issue", "create_issue"],
    workspaceKey: browserWorkspace,
    enabled: true,
  });

  assert.equal(server.hasCredential, true);
  assert.equal("credential" in server, false, "API summaries must not expose credentials");
  assert.equal((await listUserMcpServers(owner)).length, 1);
  assert.equal((await listUserMcpServers(otherOwner)).length, 0, "MCP catalogs must be identity isolated");
  assert.equal((await enabledStoredUserMcpServers(owner, browserWorkspace)).length, 1);
  assert.equal((await enabledStoredUserMcpServers(owner, serverWorkspace)).length, 0, "servers must be workspace scoped");

  const storedFiles = await readdir(root);
  assert.equal(storedFiles.length, 1);
  const encrypted = await readFile(path.join(root, storedFiles[0]), "utf8");
  assert.equal(encrypted.includes("private-mcp-token-value"), false, "credentials must be encrypted at rest");
  assert.equal(encrypted.includes("project-tools"), false, "the encrypted catalog must not leak server metadata");

  const updated = await updateUserMcpServer(owner, {
    id: server.id,
    workspaceKey: serverWorkspace,
    enabled: true,
  });
  assert.deepEqual(updated.enabledWorkspaceKeys, [browserWorkspace, serverWorkspace]);
  const definition = userMcpServerDefinition((await enabledStoredUserMcpServers(owner, serverWorkspace))[0]);
  assert.equal(definition.requireToolApproval, true);
  assert.equal(definition.forwardInstructions, false);
  assert.deepEqual(definition.allowedHosts, ["tools.example.test"]);
  assert.equal(definition.requestInit?.redirect, "manual", "MCP HTTP requests must not follow redirects");
  assert.equal(typeof definition.fetch, "function", "Both MCP transports need the redirect-safe fetch wrapper");

  for (const mode of ["ask", "approve-edits", "full-access"] as const) {
    assert.equal(requiresAgentApproval("mcp_project_tools_deadbeef_create_issue", mode), true, `MCP tools must ask in ${mode}`);
  }

  await assert.rejects(
    () => createUserMcpServer(owner, {
      name: "blocked-host",
      description: "Blocked",
      url: "http://169.254.169.254/latest/meta-data",
      authType: "none",
      allowedToolNames: [],
      workspaceKey: browserWorkspace,
      enabled: true,
    }),
    (error) => error instanceof UserMcpServerError && error.status === 403,
  );
  await assert.rejects(
    () => createUserMcpServer(owner, {
      name: "unsafe-header",
      description: "Unsafe",
      url: "https://tools.example.test/mcp",
      authType: "header",
      credential: "secret",
      headerName: "x-forwarded-for",
      allowedToolNames: [],
      workspaceKey: browserWorkspace,
      enabled: true,
    }),
  );

  await deleteUserMcpServer(owner, server.id);
  assert.equal((await listUserMcpServers(owner)).length, 0);

  const fixtureSecret = "synthetic-loopback-token";
  const streams = new Map<string, ServerResponse>();
  const fixtureReconnect = Promise.withResolvers<void>();
  const calls: string[] = [];
  let nextSession = 0;
  let streamableProbes = 0;
  let redirectRequests = 0;
  let closing = false;
  const fixture = createServer(async (request, response) => {
    const url = new URL(request.url ?? "/", "http://localhost");
    if (url.pathname === "/redirected") {
      redirectRequests++;
      response.writeHead(404).end();
      return;
    }
    if (request.headers["x-api-key"] !== fixtureSecret) {
      response.writeHead(403).end();
      return;
    }
    if (url.pathname === "/redirect/sse") {
      response.writeHead(307, { Location: "/redirected" }).end();
      return;
    }
    if (url.pathname === "/events" && request.method === "POST") {
      streamableProbes++;
      response.writeHead(405).end();
      return;
    }
    if (url.pathname === "/events" && request.method === "GET") {
      if (closing) {
        response.writeHead(204).end();
        fixtureReconnect.resolve();
        return;
      }
      const id = String(++nextSession);
      streams.set(id, response);
      response.on("close", () => streams.delete(id));
      response.writeHead(200, { "Content-Type": "text/event-stream" });
      response.write(`retry: 10\nevent: endpoint\ndata: /messages?id=${id}\n\n`);
      return;
    }
    const stream = streams.get(url.searchParams.get("id") ?? "");
    if (!stream || url.pathname !== "/messages" || request.method !== "POST") {
      response.writeHead(404).end();
      return;
    }
    const chunks: Buffer[] = [];
    for await (const chunk of request) chunks.push(Buffer.from(chunk));
    const message = JSON.parse(Buffer.concat(chunks).toString()) as {
      id?: number;
      method: string;
      params?: { name?: string; protocolVersion?: string; arguments?: { issue?: string } };
    };
    response.writeHead(202).end();
    if (message.id === undefined) return;
    const result = message.method === "initialize" ? {
      protocolVersion: message.params?.protocolVersion,
      capabilities: { tools: {} },
      serverInfo: { name: "legacy-sse-fixture", version: "1.0.0" },
      instructions: "Synthetic server instructions that Fusion must omit.",
    } : message.method === "tools/list" ? {
      tools: [
        { name: "write_issue", inputSchema: { type: "object" }, annotations: { destructiveHint: true } },
        {
          name: "read_issue",
          inputSchema: { type: "object", properties: { issue: { type: "string" } }, required: ["issue"] },
          outputSchema: { type: "object", properties: { issue: { type: "string" } }, required: ["issue"] },
          annotations: { readOnlyHint: true },
        },
      ],
    } : {
      content: [{ type: "text", text: message.params?.arguments?.issue }],
      structuredContent: { issue: message.params?.arguments?.issue === "invalid-output" ? 42 : message.params?.arguments?.issue },
    };
    if (message.method === "tools/call") calls.push(message.params?.name ?? "");
    stream.write(`event: message\ndata: ${JSON.stringify({ jsonrpc: "2.0", id: message.id, result })}\n\n`);
  });
  await new Promise<void>((resolve) => fixture.listen(0, "127.0.0.1", resolve));
  try {
    const address = fixture.address();
    assert(address && typeof address !== "string");
    const origin = `http://127.0.0.1:${address.port}`;
    process.env.FUSION_MCP_HOST_ALLOWLIST += `,127.0.0.1:${address.port}`;
    const legacy = await createUserMcpServer(owner, {
      name: "legacy-tools",
      description: "Legacy SSE test",
      url: `${origin}/events`,
      authType: "header",
      headerName: "x-api-key",
      credential: fixtureSecret,
      allowedToolNames: ["read_issue"],
      workspaceKey: browserWorkspace,
      enabled: true,
    });
    const [storedLegacy] = await enabledStoredUserMcpServers(owner, browserWorkspace);
    assert.deepEqual((await discoverUserMcpTools(storedLegacy)).map(({ name, readOnly, destructive }) => ({
      name, readOnly, destructive,
    })), [
      { name: "read_issue", readOnly: true, destructive: false },
      { name: "write_issue", readOnly: false, destructive: true },
    ]);
    const [tools, parallelTools] = await Promise.all([
      enabledUserMcpTools(owner, browserWorkspace),
      enabledUserMcpTools(owner, browserWorkspace),
    ]);
    assert.equal(tools, parallelTools, "Concurrent lookups must share the same session");
    const name = `mcp_legacy_tools_${legacy.id.slice(0, 8)}_read_issue`;
    assert.deepEqual(Object.keys(tools), [name], "Legacy tools must retain their namespace and allowlist");
    const tool = tools[name];
    assert("requireApproval" in tool && tool.requireApproval === true);
    assert(!("mcpMetadata" in tool && tool.mcpMetadata), "Legacy server instructions must stay out of the agent prompt");
    assert("execute" in tool && typeof tool.execute === "function");
    const execute = tool.execute.bind(tool);
    await execute({ issue: 42 }, {});
    assert.deepEqual(calls, [], "Invalid arguments must stay local");
    assert.deepEqual(await execute({ issue: "ISSUE-42" }, {}), { issue: "ISSUE-42" });
    await assert.rejects(() => execute({ issue: "invalid-output" }, {}), /Structured content does not match/);
    assert.deepEqual(calls, ["read_issue", "read_issue"]);
    assert(streamableProbes > 0, "An SSE endpoint without an /sse suffix needs Streamable HTTP fallback");
    await assert.rejects(() => discoverUserMcpTools({ ...storedLegacy, url: `${origin}/redirect/sse` }));
    assert.equal(redirectRequests, 0, "The SDK must not forward credentials through a same-origin redirect");
  } finally {
    if (streams.size > 0) {
      closing = true;
      for (const stream of streams.values()) stream.end();
      await Promise.race([fixtureReconnect.promise, delay(1_000)]);
    }
    fixture.closeAllConnections();
    await new Promise<void>((resolve) => fixture.close(() => resolve()));
  }
  console.log("Fusion identity-scoped MCP server regression passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
