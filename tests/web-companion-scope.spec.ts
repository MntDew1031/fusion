import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";
import { fixtureModel } from "../scripts/local-test-network.mjs";

const notice = "Code, terminal and Git are in the Fusion Mac app.";
const fixtureChat = { id: "matchmac-fixture-thread", title: "Orchard planning fixture", updatedAt: 1_795_000_000_000 };

test.skip(process.env.FUSION_WEB_CODE_WORKSPACE !== "false", "Run against the companion server.");

test("companion shell hides workspace chrome and ignores its shortcuts", async ({ page }) => {
  await page.goto("/");
  const shell = page.locator("main.fusion-shell");
  await expect(shell).toHaveAttribute("data-hydrated", "true");
  const strip = shell.locator(".window-bar");
  await expect(strip.locator("button")).toHaveCount(1);
  await expect(strip.getByRole("button", { name: "Toggle navigation" })).toBeVisible();
  await expect(page.getByRole("navigation", { name: "Fusion" }).getByRole("button")).toHaveCount(4);
  await expect(page.locator(".sidebar-view-tabs, .account-row, .composer-shortcut-guide-trigger")).toHaveCount(0);
  await expect(page.getByRole("meter", { name: "Context used" })).toHaveCount(1);
  for (const shortcut of ["Control+K", "Control+Shift+F", "Control+Shift+I", "Control+P", "Control+J", "Control+Shift+G"]) {
    await page.keyboard.press(shortcut);
  }
  await expect(shell).toHaveAttribute("data-focus-mode", "false");
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await expect(page.locator('[data-pane-kind^="ide"]')).toHaveCount(0);
  await expect(page.locator('link[href="/desktop-workspace.css"]')).toHaveCount(0);
});

test("empty chat shows the companion note in the thread once", async ({ page }) => {
  await page.goto("/");
  await expect(page.locator("main.fusion-shell")).toHaveAttribute("data-hydrated", "true");
  await expect(page.getByText("Ask a question. " + notice, { exact: true })).toHaveCount(1);
  await expect(page.locator(".empty-chat").getByText("Ask a question. " + notice, { exact: true })).toBeVisible();
  await expect(page.locator(".app-sidebar").getByText(notice, { exact: true })).toHaveCount(0);
  await expect(page.getByRole("heading", { name: "Start at the prompt." })).toHaveCount(0);
});

test("sidebar header opens chat search and keeps chat import reachable", async ({ page }) => {
  await page.route("**/api/chat?**", (route) => route.fulfill({
    json: new URL(route.request().url()).searchParams.get("list") === "threads"
      ? { threads: [fixtureChat, { ...fixtureChat, id: "another-fixture-thread", title: "Release notes fixture" }] } : [],
  }));
  await page.goto("/");
  const sidebar = page.locator(".app-sidebar");
  await expect(sidebar.getByRole("textbox", { name: "Search chats" })).toHaveCount(0);
  await sidebar.getByRole("button", { name: "Search chats" }).click();
  const search = sidebar.getByRole("textbox", { name: "Search chats" });
  await expect(search).toBeFocused();
  await search.fill("Orchard");
  await expect(sidebar.getByRole("button", { name: fixtureChat.title, exact: true })).toBeVisible();
  await expect(sidebar.getByRole("button", { name: "Release notes fixture", exact: true })).toHaveCount(0);
  await search.press("Escape");
  await expect(search).toHaveCount(0);
  await sidebar.getByRole("button", { name: "Chat options" }).click();
  await sidebar.getByRole("menuitem", { name: "Import chat" }).click();
  await expect(page.getByRole("dialog", { name: "Import a saved chat" })).toBeVisible();
  await page.keyboard.press("Escape");
  const chat = sidebar.getByRole("button", { name: fixtureChat.title, exact: true });
  await chat.click();
  await expect(chat).toHaveAttribute("aria-current", "page");
  await page.locator(".workspace-icon-rail").getByRole("button", { name: "Memory", exact: true }).click();
  await expect(sidebar.getByText("These notes are stored on this server.", { exact: true })).toBeVisible();
  await sidebar.getByRole("button", { name: "Memory Galaxy", exact: true }).click();
  await expect(page.locator("main.fusion-shell")).toHaveAttribute("data-active-view", "galaxy");
  await chat.click();
  await expect(page.locator("main.fusion-shell")).toHaveAttribute("data-active-view", "chat");
});

test("companion marks only the running chat while the fixture reply is pending", async ({ page }) => {
  const finished = Promise.withResolvers<void>();
  let submitted = "";
  await page.route("**/api/chat?**", (route) => route.fulfill({
    json: new URL(route.request().url()).searchParams.get("list") === "threads"
      ? { threads: [fixtureChat, { ...fixtureChat, id: "idle-thread", title: "Idle chat" }] } : [],
  }));
  await page.route("**/api/chat", async (route) => {
    if (route.request().method() !== "POST") return route.fallback();
    submitted = route.request().postData() ?? "";
    await finished.promise;
    await route.fulfill({ contentType: "text/event-stream", body: "data: [DONE]\n\n" });
  });
  await page.goto("/");
  const sidebar = page.locator(".app-sidebar");
  await sidebar.getByRole("button", { name: fixtureChat.title, exact: true }).click();
  const send = page.getByRole("button", { name: "Send message" });
  await expect(send).toBeVisible();
  await expect(send).toBeDisabled();
  await page.getByRole("textbox", { name: "Message Fusion" }).fill("Send this fixture message.");
  await expect(send).toBeEnabled();
  await send.click();
  await expect.poll(() => submitted).toContain("Send this fixture message.");
  const live = sidebar.locator(".session-live-dot");
  try {
    const runningRow = sidebar.locator(".session-record").filter({ hasText: fixtureChat.title });
    await expect(live).toHaveCount(1);
    await expect(runningRow.locator(".session-live-dot")).toHaveCount(1);
    await sidebar.getByRole("button", { name: "Idle chat", exact: true }).click();
    await expect(sidebar.getByRole("button", { name: "Idle chat", exact: true })).toHaveAttribute("aria-current", "page");
    await expect(runningRow.locator(".session-live-dot")).toHaveCount(1);
  } finally {
    finished.resolve();
  }
  await expect(live).toHaveCount(0);
});

test("unavailable model indicator names its fixture model", async ({ page }) => {
  const model = "example-legacy-qwen3.8:27b";
  await page.route("**/api/status**", (route) => route.fulfill({ json: {
    model, deploymentModelId: model, selectedModelId: model, models: [model], online: false, modelAvailable: false,
    reason: "model", message: "Synthetic raw provider detail",
  } }));
  await page.route("**/api/connected-servers**", (route) => route.fulfill({ json: { servers: [
    { id: "this-server", kind: "local", label: "fixture.fusion.test", memoryCount: 3, chatCount: 1 },
  ] } }));
  await page.goto("/");
  const indicator = page.getByRole("img", { name: `${model} is unavailable` });
  const reason = "The web provider did not list this model.";
  await expect(indicator).toHaveAttribute("title", `${model} is unavailable. ${reason}`);
  await page.locator(".workspace-icon-rail").getByRole("button", { name: "Settings" }).click();
  await page.getByRole("button", { name: "Status", exact: true }).click();
  const settings = page.getByRole("dialog").filter({ hasText: "Server vault" });
  await expect(settings.getByText(reason, { exact: true })).toBeVisible();
  await expect(settings.getByText("3 notes", { exact: true })).toBeVisible();
  await expect(settings.getByText("Synthetic raw provider detail")).toHaveCount(0);
});

test("reads model availability from the local status fixture", async ({ request }) => {
  const response = await request.get("/api/status");
  expect(response.status()).toBe(200);
  expect(await response.json()).toMatchObject({
    online: true,
    modelAvailable: true,
    deploymentModelId: fixtureModel,
    models: [fixtureModel],
  });
});

test("refuses the IDE routes with a clear response", async ({ request }) => {
  const routes = [
    ["GET", "/terminal-socket"],
    ["GET", "/api/workspace"],
    ["POST", "/api/workspace"],
    ["GET", "/api/connections"],
    ["POST", "/api/terminal"],
    ["POST", "/api/terminal/session"],
    ["GET", "/api/git-remotes"],
    ["GET", "/api/source-control"],
    ["POST", "/api/source-control/push"],
    ["POST", "/api/code-apply-receipts"],
    ["GET", "/api/previews"],
    ["GET", "/api/previews/fixture/proxy/index.html"],
    ["POST", "/api/workflows/retry"],
    ["POST", "/api/subscriptions/chat"],
    ["GET", "/api/subscriptions/status?runtime=codex-subscription"],
    ["GET", "/api/subscriptions/status?runtime=claude-subscription"],
    ["GET", "/api/subscriptions/auth"],
    ["POST", "/api/subscriptions/auth"],
  ] as const;

  for (const [method, path] of routes) {
    const response = await request.fetch(path, { method, maxRedirects: 0 });
    expect(response.status(), `${method} ${path}`).toBe(404);
    expect(await response.json()).toEqual({ error: notice });
  }
});

test("restores only companion panes and hides the code commands", async ({ page }) => {
  const existingLayout = {
    version: 2,
    order: ["ide", "chat", "browser", "ide-secondary", "chat-secondary"],
    open: { ide: true, chat: false, browser: false, "ide-secondary": true, "chat-secondary": false },
    sizes: { ide: 50, chat: 0, browser: 0, "ide-secondary": 50, "chat-secondary": 0 },
  };
  const layoutKey = "fusion-account:fusion-local-owner:fusion-workspace-layout";
  await page.addInitScript(({ layout, key }) => {
    if (!localStorage.getItem(key)) localStorage.setItem(key, JSON.stringify(layout));
  }, { layout: existingLayout, key: layoutKey });
  await page.route("**/api/status**", (route) => route.fulfill({ json: { models: [] } }));
  await page.route("**/api/deployment", (route) => route.fulfill({ json: {} }));
  const workspaceRequests: string[] = [];
  page.on("request", (request) => {
    if (new URL(request.url()).pathname === "/api/workspace") workspaceRequests.push(request.method());
  });

  await page.goto("/");
  const shell = page.locator("main.fusion-shell");
  await expect(shell).toHaveAttribute("data-code-workspace-enabled", "false");
  await expect(shell).toHaveAttribute("data-hydrated", "true");
  await expect(page.getByRole("textbox", { name: "Message Fusion" })).toBeVisible();
  await expect(page.locator('[data-pane-kind^="ide"]')).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Code workspace", exact: true })).toHaveCount(0);
  await expect(page.getByRole("tab", { name: "Files", exact: true })).toHaveCount(0);
  await expect(page.locator(".empty-chat").getByText("Ask a question. " + notice, { exact: true })).toBeVisible();
  expect(await page.evaluate((key) => JSON.parse(localStorage.getItem(key) ?? "null"), layoutKey)).toEqual(existingLayout);

  await page.keyboard.press("Control+Shift+I");
  await expect(page.locator('[data-pane-kind^="ide"]')).toHaveCount(0);
  expect(workspaceRequests).toEqual([]);

  await page.keyboard.press("Control+K");
  await expect(page.getByRole("dialog", { name: "Command palette" })).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Arrange workspace panes" })).toHaveCount(0);
});

test("uses the deployment model while preserving a saved CLI subscription", async ({ page }) => {
  const providerKey = "fusion-account:fusion-local-owner:fusion-provider";
  const saved = { mode: "codex-subscription", providerId: "chatgpt", modelId: "codex-auto", reasoningEffort: "medium", baseUrl: "" };
  await page.addInitScript(({ key, preference }) => {
    if (!localStorage.getItem(key)) localStorage.setItem(key, JSON.stringify(preference));
  }, { key: providerKey, preference: saved });
  await page.route("**/api/status**", (route) => route.fulfill({
    json: { online: true, modelAvailable: true, model: "fixture-model", deploymentModelId: "fixture-model", models: ["fixture-model"] },
  }));
  await page.route("**/api/deployment", (route) => route.fulfill({ json: {} }));
  const subscriptionRequests: string[] = [];
  await page.route("**/api/subscriptions/**", async (route) => {
    subscriptionRequests.push(new URL(route.request().url()).pathname);
    await route.abort();
  });

  await page.goto("/");
  await expect(page.locator("main.fusion-shell")).toHaveAttribute("data-hydrated", "true");
  await expect(page.locator(".composer .model-picker")).toContainText("fixture-model");
  await page.getByRole("navigation", { name: "Fusion" }).getByRole("button", { name: "Settings", exact: true }).click();
  const settings = page.getByRole("dialog", { name: "Settings", exact: true });
  await settings.getByRole("button", { name: "Models", exact: true }).click();
  const provider = page.getByRole("dialog", { name: "Provider settings" });
  await expect(provider.getByText(notice, { exact: true })).toHaveCount(0);
  await expect(provider.getByRole("button", { name: /Deployment default/ })).toBeVisible();
  await expect(provider.getByRole("button", { name: /OpenAI/ }).first()).toBeVisible();
  await expect(provider.getByRole("button", { name: /ChatGPT subscription|Claude subscription/ })).toHaveCount(0);
  expect(await page.evaluate((key) => JSON.parse(localStorage.getItem(key) ?? "null"), providerKey)).toEqual(saved);
  expect(subscriptionRequests).toEqual([]);
});

test("companion Browser keeps navigation and omits the unavailable downloads control", async ({ page }) => {
  await page.route("**/api/browser**", (route) => route.fulfill({ json: {
    title: "Browser fixture",
    url: "https://example.com/",
    tabs: [{ index: 0, active: true, title: "Browser fixture", url: "https://example.com/" }],
    targets: [],
  } }));
  await page.goto("/");
  await page.getByRole("navigation", { name: "Fusion", exact: true }).getByRole("button", { name: /browser/i }).click();
  const browser = page.getByLabel("Shared agent browser");
  await expect(browser.getByRole("textbox", { name: "Browser address" })).toBeVisible();
  await expect(browser.getByRole("button", { name: "Go to browser address" })).toBeVisible();
  await expect(browser.getByRole("button", { name: "New browser tab" })).toBeVisible();
  await expect(browser.locator(".agent-browser-downloads")).toHaveCount(0);
});

test("companion General keeps chat shortcuts and leaves workspace options out", async ({ page }) => {
  await page.goto("/");
  await page.getByRole("navigation", { name: "Fusion" }).getByRole("button", { name: "Settings", exact: true }).click();
  const settings = page.getByRole("dialog", { name: "Settings", exact: true });
  await expect(settings.getByRole("heading", { name: "Keyboard shortcuts" })).toBeVisible();
  await expect(settings.getByText("Send message", { exact: true })).toBeVisible();
  await expect(settings.getByText("Start a new line", { exact: true })).toBeVisible();
  await expect(settings.getByText("Workspace arrangement", { exact: true })).toHaveCount(0);
  await expect(settings.getByText(notice, { exact: true })).toHaveCount(0);
  await expect(settings.getByRole("button", { name: "Status", exact: true })).toBeVisible();
});
