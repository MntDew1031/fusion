import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";

const thisServer = "a".repeat(64);
const example-compute-5 = "b".repeat(64);
const disconnected = "c".repeat(64);

test.skip(process.env.FUSION_WEB_CODE_WORKSPACE !== "false", "Run against the companion server.");

test("filters chats by the saved sidebar server and labels All servers", async ({ page }) => {
  let selection = example-compute-5;
  const servers = [
    { id: thisServer, kind: "local", label: "fusion.example.test", archived: false, memoryCount: 1 },
    { id: example-compute-5, kind: "ssh", label: "example-compute-5", archived: false, memoryCount: 2 },
    { id: "c".repeat(64), kind: "archived", label: "Old server (disconnected)", archived: true, memoryCount: 3 },
  ];
  await page.route("**/api/connected-servers**", (route) => {
    if (route.request().method() === "POST") selection = route.request().postDataJSON().id;
    return route.fulfill({ json: { servers, selection } });
  });
  await page.route("**/api/chat?list=threads", (route) => route.fulfill({ json: { threads: [
    { id: "local-chat", title: "Local planning", updatedAt: 3, serverId: thisServer, serverLabel: "This server" },
    { id: "server-chat", title: "example-compute-5 planning", updatedAt: 2, serverId: example-compute-5, serverLabel: "example-compute-5" },
    { id: "old-chat", title: "Old planning", updatedAt: 1, serverId: null, serverLabel: null },
  ] } }));
  await page.goto("/");
  const sidebar = page.locator(".app-sidebar");
  const picker = sidebar.getByRole("button", { name: "Server: example-compute-5" });
  await expect(picker).toBeVisible();
  await expect(sidebar.getByRole("button", { name: "example-compute-5 planning", exact: true })).toBeVisible();
  await expect(sidebar.getByRole("button", { name: "Local planning", exact: true })).toHaveCount(0);
  await expect(sidebar.getByRole("group", { name: "Not assigned" }).getByRole("button", { name: "Old planning", exact: true })).toBeVisible();
  await picker.click();
  const menu = sidebar.getByRole("menu", { name: "Server: example-compute-5" });
  await expect(menu.getByText("Old server (disconnected)")).toHaveCount(0);
  await menu.getByRole("menuitemradio", { name: "All servers" }).click();
  await expect(sidebar.getByRole("button", { name: "Local planning This server" })).toBeVisible();
  await expect(sidebar.getByRole("button", { name: "example-compute-5 planning example-compute-5" })).toBeVisible();
  await page.reload();
  await expect(sidebar.getByRole("button", { name: "Server: All servers" })).toBeVisible();
  await sidebar.getByRole("button", { name: "Server: All servers" }).click();
  await sidebar.getByRole("menuitem", { name: "Manage servers…" }).click();
  await expect(page.getByRole("dialog", { name: "Connected servers" })).toBeVisible();
});

test("keeps the open chat's server, then moves it explicitly", async ({ page }) => {
  let selection = example-compute-5;
  let thread = { id: "assigned-chat", title: "example-compute-5 planning", updatedAt: 2, serverId: example-compute-5, serverLabel: "example-compute-5", serverNotices: [] as { id: string; label: string }[] };
  const servers = [
    { id: thisServer, kind: "local", label: "fusion.example.test", archived: false, memoryCount: 1 },
    { id: example-compute-5, kind: "ssh", label: "example-compute-5", archived: false, memoryCount: 2 },
  ];
  let sent: { threadId?: string; serverId?: string; workspaceConnectionId?: string } = {};
  await page.route("**/api/connected-servers**", (route) => {
    if (route.request().method() === "POST") selection = route.request().postDataJSON().id;
    return route.fulfill({ json: { servers, selection } });
  });
  await page.route("**/api/chat?list=threads", (route) => route.fulfill({ json: { threads: [thread] } }));
  await page.route("**/api/chat?threadId=assigned-chat*", (route) => {
    const url = new URL(route.request().url());
    return route.fulfill({ json: url.searchParams.get("server") ? { thread } : [
      { id: "original-message", role: "user", parts: [{ type: "text", text: "Original note request" }] },
    ] });
  });
  await page.route("**/api/chat", (route) => {
    if (route.request().method() === "PATCH") {
      expect(route.request().postDataJSON()).toEqual({ threadId: thread.id, moveToServerId: thisServer });
      thread = { ...thread, serverId: thisServer, serverLabel: "This server", serverNotices: [{ id: "move-1", label: "This server" }] };
      return route.fulfill({ json: { thread } });
    }
    if (route.request().method() !== "POST") return route.fallback();
    sent = route.request().postDataJSON();
    return route.fulfill({ contentType: "text/event-stream", body: "data: [DONE]\n\n" });
  });
  await page.goto("/");
  await page.getByRole("button", { name: "example-compute-5 planning", exact: true }).click();
  await expect(page.getByText("Original note request")).toBeVisible();
  await page.getByRole("button", { name: "Server: example-compute-5", exact: true }).click();
  await page.getByRole("menuitemradio", { name: "This server" }).click();
  await expect(page.getByRole("button", { name: "Chat server: example-compute-5" })).toBeVisible();
  await page.getByRole("textbox", { name: "Message Fusion" }).fill("Keep the same server.");
  await page.getByRole("button", { name: "Send message" }).click();
  await expect.poll(() => sent.threadId).toBe("assigned-chat");
  expect(sent).not.toHaveProperty("serverId");
  expect(sent).not.toHaveProperty("workspaceConnectionId");
  await page.getByRole("button", { name: "Chat server: example-compute-5" }).click();
  await page.getByRole("menuitem", { name: "Move to server…" }).click();
  await page.getByRole("menuitem", { name: "This server" }).click();
  await expect(page.getByRole("button", { name: "Chat server: This server" })).toBeVisible();
  await expect(page.getByText("Moved to This server. Future messages use this server.")).toBeVisible();
  await expect(page.getByText("Original note request")).toBeVisible();
});

test("Memory uses the same server picker and writes to the selected place", async ({ page }) => {
  let selection = example-compute-5;
  let writePath = "";
  const all = [
    { key: thisServer, serverId: thisServer, label: "This server", serverLabel: "This server", kind: "mounted", connected: true, memoryCount: 1 },
    { key: example-compute-5, serverId: example-compute-5, label: "example-compute-5", serverLabel: "example-compute-5", kind: "ssh", connected: true, memoryCount: 1 },
    { key: disconnected, serverId: disconnected, label: "Old server (disconnected)", serverLabel: "Old server (disconnected)", kind: "archived", connected: false, archived: true, memoryCount: 1 },
  ];
  await page.route("**/api/connected-servers**", (route) => {
    if (route.request().method() === "POST") selection = route.request().postDataJSON().id;
    return route.fulfill({ json: { selection, servers: all.map((server) => ({ ...server, id: server.key, kind: server.kind === "mounted" ? "local" : server.kind })) } });
  });
  await page.route("**/api/memory-vault**", (route) => {
    const url = new URL(route.request().url());
    const scope = url.searchParams.get("server") ?? thisServer;
    const workspaces = scope === "all" ? all : all.filter(({ key }) => key === scope);
    const defaultWriteFolder = scope === "all" ? "shared" : `workspaces/${scope}`;
    if (route.request().method() === "POST") {
      const { path, content } = route.request().postDataJSON();
      writePath = path;
      return route.fulfill({ json: { document: { path, content, size: content.length, updatedAt: 1, hash: "a".repeat(64) } } });
    }
    return route.fulfill({ json: {
      workspaceKey: scope === "all" ? thisServer : scope, workspaces, defaultWriteFolder,
      config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder },
      loaded: [], truncated: false, directories: [],
      inventory: [{ path: "shared/shared.md", size: 4, updatedAt: 1, hash: "a".repeat(64) }, ...workspaces.map(({ key }) => ({
        path: `workspaces/${key}/example.md`, size: 4, updatedAt: 1, hash: "b".repeat(64),
      }))],
    } });
  });
  await page.goto("/");
  const sidebar = page.locator(".app-sidebar");
  await expect(sidebar.getByRole("button", { name: "Server: example-compute-5" })).toBeVisible();
  await page.getByRole("navigation", { name: "Fusion", exact: true }).getByRole("button", { name: "Memory", exact: true }).click();
  const tree = sidebar.getByRole("tree", { name: "Memory Vault folders" });
  await expect(tree).toContainText("Shared");
  await expect(tree).toContainText("example-compute-5");
  await expect(tree).not.toContainText("This server");
  await expect(tree).not.toContainText("Old server");
  await expect(page.getByRole("combobox", { name: "Automatic context for" })).toHaveCount(0);
  await expect(page.getByText(/0 of 16 notes pinned for example-compute-5/)).toBeVisible();
  await page.locator(".memory-editor-empty").getByRole("button", { name: "New note", exact: true }).click();
  await page.getByRole("textbox", { name: "Memory note path" }).fill("fixture.md");
  await page.getByRole("textbox", { name: "Memory note content" }).fill("Synthetic note.");
  await page.getByRole("button", { name: "Save note", exact: true }).click();
  await expect.poll(() => writePath).toBe(`workspaces/${example-compute-5}/fixture.md`);
  await sidebar.getByRole("button", { name: "Server: example-compute-5" }).click();
  await sidebar.getByRole("menuitemradio", { name: "All servers" }).click();
  await expect(tree).toContainText("Shared");
  await expect(tree).toContainText("This server");
  await expect(tree).toContainText("example-compute-5");
  await expect(tree).toContainText("Old server (disconnected)");
  await expect(page.getByText("Select a server to change automatic context.")).toBeVisible();
  await expect(page.locator("body")).not.toContainText(example-compute-5);
});

test("an older unassigned chat asks before sending and keeps the draft", async ({ page }) => {
  const thread = { id: "legacy-chat", title: "Old planning", updatedAt: 1, serverId: null, serverLabel: null };
  await page.route("**/api/connected-servers**", (route) => route.fulfill({ json: {
    selection: example-compute-5,
    servers: [{ id: thisServer, kind: "local" }, { id: example-compute-5, kind: "ssh", label: "example-compute-5" }],
  } }));
  await page.route("**/api/chat?list=threads", (route) => route.fulfill({ json: { threads: [thread] } }));
  await page.route("**/api/chat?threadId=legacy-chat*", (route) => {
    const query = new URL(route.request().url()).searchParams;
    return route.fulfill({ json: query.has("server") ? { thread } : [] });
  });
  let sent: { threadId?: string; serverId?: string; confirmServerAssignment?: boolean } | undefined;
  await page.route("**/api/chat", (route) => {
    if (route.request().method() !== "POST") return route.fallback();
    sent = route.request().postDataJSON();
    return route.fulfill({ contentType: "text/event-stream", body: "data: [DONE]\n\n" });
  });
  await page.goto("/");
  await page.getByRole("button", { name: "Old planning", exact: true }).click();
  const draft = page.getByRole("textbox", { name: "Message Fusion" });
  const send = page.getByRole("button", { name: "Send message" });
  await draft.fill("Keep this draft.");
  await expect(send).toBeDisabled();
  await draft.press("Enter");
  await expect(draft).toHaveValue("Keep this draft.");
  expect(sent).toBeUndefined();
  await page.getByRole("button", { name: "Assign to example-compute-5", exact: true }).click();
  await send.click();
  await expect.poll(() => sent).toMatchObject({ threadId: thread.id, serverId: example-compute-5, confirmServerAssignment: true });
});
