import { expect, type Page, type TestInfo } from "@playwright/test";
import { test } from "./local-network-fixture";
import type { UIMessage } from "ai";

interface DeviceContract {
  readonly name: string;
  readonly width: number;
  readonly height: number;
  readonly capture?: boolean;
}

interface LayoutMeasurement {
  readonly viewportWidth: number;
  readonly viewportHeight: number;
  readonly documentWidth: number;
  readonly documentHeight: number;
  readonly shellBottom: number;
  readonly composerBottom: number;
}

const deviceContracts: readonly DeviceContract[] = [
  { name: "compact-phone", width: 375, height: 812 },
  { name: "iphone-portrait", width: 393, height: 852, capture: true },
  { name: "iphone-keyboard", width: 393, height: 560 },
  { name: "iphone-landscape", width: 852, height: 393, capture: true },
  { name: "tablet-portrait", width: 768, height: 1024 },
  { name: "tablet-landscape", width: 1024, height: 768 },
  { name: "desktop", width: 1440, height: 900, capture: true },
] as const;

async function openChatSurface(page: Page): Promise<void> {
  const closeIde = page.getByTitle("Close IDE");
  if (await closeIde.isVisible().catch(() => false)) {
    await closeIde.click();
  }
  await expect(page.locator(".chat-surface")).toBeVisible();
  await expect(page.locator(".composer")).toBeVisible();
}

async function measureLayout(page: Page): Promise<LayoutMeasurement> {
  return page.evaluate(() => {
    const shell = document.querySelector<HTMLElement>(".fusion-shell");
    const composer = document.querySelector<HTMLElement>(".composer");
    if (!shell || !composer) throw new Error("Fusion shell or composer is missing");

    return {
      viewportWidth: window.innerWidth,
      viewportHeight: window.innerHeight,
      documentWidth: document.documentElement.scrollWidth,
      documentHeight: document.documentElement.scrollHeight,
      shellBottom: shell.getBoundingClientRect().bottom,
      composerBottom: composer.getBoundingClientRect().bottom,
    };
  });
}

async function closeMobileDrawerIfOpen(page: Page): Promise<void> {
  const drawer = page.locator(".app-sidebar");
  // Changing from a desktop viewport to a phone viewport can begin the drawer's
  // close transition between the geometry read and Playwright's pointer action.
  // Let that responsive transition settle before deciding whether a user click
  // is still required; otherwise the close button moves out from under the
  // pointer and burns the full test timeout even though the drawer did close.
  const alreadyClosed = await expect(drawer).not.toBeInViewport({ timeout: 750 }).then(
    () => true,
    () => false,
  );
  if (alreadyClosed) return;

  const close = page.locator("button.sidebar-close");
  await expect(close).toBeInViewport();
  await close.click();
  await expect(drawer).not.toBeInViewport();
}

test.beforeEach(async ({ page }) => {
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toBeVisible();
  await openChatSurface(page);
});

test("enabling the code workspace restores the legacy window controls", async ({ page }) => {
  const shell = page.locator("main.fusion-shell");
  await expect(shell).toHaveAttribute("data-code-workspace-enabled", "true");
  await expect(page.locator('link[href="/desktop-workspace.css"]')).toHaveCount(1);
  const strip = shell.locator(".window-bar");
  for (const title of ["Back", "Forward", "Open Command Deck", "Enter focus field", "Arrange workspace panes", "Open agent browser", "Open Settings"]) {
    await expect(strip.getByTitle(title, { exact: true })).toBeVisible();
  }
  await page.keyboard.press("Control+K");
  await expect(page.getByRole("dialog", { name: "Command palette" })).toBeVisible();
  await page.keyboard.press("Escape");
  await page.keyboard.press("Control+Shift+I");
  await expect(page.locator('[data-pane-kind="ide"]')).toBeVisible();
});

test("shares one visible interactive browser between the user and agent", async ({ page, request }) => {
  const shellResponse = await request.get("/");
  expect(shellResponse.headers()["content-security-policy"]).toContain("img-src 'self' data: blob: https:");
  const actions: string[] = [];
  const tabRequests: Array<{ tabAction: string; index: number }> = [];
  let userControl = false;
  let browserDisconnected = false;
  let browserFenced = false;
  let browserGetCount = 0;
  let browserFrameGetCount = 0;
  let browserFrameAttemptCount = 0;
  let backgroundPollActive = false;
  let browserViewport = { width: 1_280, height: 720 };
  let browserTabs = [
    { index: 0, active: true, title: "Fusion Browser", url: "https://example.com/" },
    { index: 1, active: false, title: "Second Tab", url: "https://example.com/second" },
  ];
  const raster = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+Xv5qAAAAAElFTkSuQmCC";
  const rasterBytes = Buffer.from(raster.slice(raster.indexOf(",") + 1), "base64");
  await page.route("**/api/browser**", async (route) => {
    const request = route.request();
    const requestUrl = new URL(request.url());
    if (requestUrl.pathname.endsWith("/audit")) {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({
        events: [
          { id: "browser_11111111-1111-4111-8111-111111111111", actor: "user", action: "click", label: "Clicked a page control", status: "success", location: "https://example.com/clicked", durationMs: 41, createdAt: "2026-08-15T12:00:02.000Z" },
          { id: "browser_22222222-2222-4222-8222-222222222222", actor: "agent", action: "browser_snapshot", label: "Inspected the accessible page", status: "success", location: "https://example.com/", durationMs: 18, createdAt: "2026-08-15T12:00:01.000Z" },
        ],
        limits: { retentionDays: 30, maxEventsPerOwner: 500 },
        replayMode: "read-only",
        redaction: "Text, form values, search terms, URL queries, fragments, and credentials are never retained.",
      }) });
      return;
    }
    if (request.method() === "POST") {
      const payload = request.postDataJSON() as { action: string; tabAction?: string; index?: number; width?: number; height?: number };
      const action = payload.action;
      actions.push(action);
      if (action === "tab") {
        const tabAction = payload.tabAction ?? "";
        const index = payload.index ?? -1;
        tabRequests.push({ tabAction, index });
        if (tabAction === "new") {
          browserTabs = [
            ...browserTabs.map((tab) => ({ ...tab, active: false })),
            { index: browserTabs.length, active: true, title: "New Tab", url: "about:blank" },
          ];
        } else if (tabAction === "select" && index >= 0 && index < browserTabs.length) {
          browserTabs = browserTabs.map((tab) => ({ ...tab, active: tab.index === index }));
        } else if (tabAction === "close" && index >= 0 && index < browserTabs.length) {
          const closedTabWasActive = browserTabs[index]?.active ?? false;
          browserTabs = browserTabs
            .filter((tab) => tab.index !== index)
            .map((tab, nextIndex) => ({ ...tab, index: nextIndex }));
          if (closedTabWasActive && browserTabs.length > 0) {
            browserTabs = browserTabs.map((tab, tabIndex) => ({ ...tab, active: tabIndex === Math.min(index, browserTabs.length - 1) }));
          }
        }
      }
      if (action === "claim-control") userControl = true;
      if (action === "click-point") userControl = true;
      if (action === "release-control") userControl = false;
      if (action === "reconnect") {
        browserDisconnected = false;
        if (browserFenced) {
          browserFenced = false;
          await route.fulfill({ json: {
            ok: true, deferred: true, updatedAt: new Date().toISOString(),
            notice: "The browser lost track of an action and was restarted.",
          } });
          return;
        }
      }
      if (action === "resize" && payload.width && payload.height) browserViewport = { width: payload.width, height: payload.height };
    } else {
      browserGetCount += 1;
      if (requestUrl.searchParams.get("view") === "frame") browserFrameAttemptCount += 1;
      if (browserFenced && requestUrl.searchParams.get("view") === "frame") {
        await route.fulfill({ status: 423, json: { error: "Reconnect to restart the paused browser." } });
        return;
      }
      if (browserDisconnected) {
        await route.fulfill({ status: 500, contentType: "application/json", body: JSON.stringify({ error: "Fusion's browser runtime secret is unavailable." }) });
        return;
      }
      if (browserGetCount > 1) {
        backgroundPollActive = true;
        await new Promise((resolve) => setTimeout(resolve, 900));
        backgroundPollActive = false;
      }
      if (requestUrl.searchParams.get("view") === "frame") {
        browserFrameGetCount += 1;
        await route.fulfill({
          contentType: "image/png",
          headers: {
            "Cache-Control": "private, no-store",
            "X-Fusion-Viewport-Width": String(browserViewport.width),
            "X-Fusion-Viewport-Height": String(browserViewport.height),
          },
          body: rasterBytes,
        });
        return;
      }
    }
    const completeState = {
      title: actions.some((action) => action === "click" || action === "click-point") ? "Clicked page" : "Fusion Browser",
      url: actions.some((action) => action === "click" || action === "click-point") ? "https://example.com/clicked" : "https://example.com/",
      screenshot: raster,
      viewport: browserViewport,
      updatedAt: new Date().toISOString(),
      control: userControl
        ? { mode: "user", expiresAt: new Date(Date.now() + 600_000).toISOString(), remainingSeconds: 600 }
        : { mode: "shared", expiresAt: null, remainingSeconds: 0 },
      tabs: browserTabs,
      targets: [{ ref: "e1", label: "button Run", x: 180, y: 120, width: 160, height: 60 }],
    };
    const responseState = requestUrl.searchParams.get("view") === "metadata"
      ? { ...completeState, screenshot: undefined, viewport: undefined }
      : completeState;
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(responseState) });
  });

  await page.getByRole("button", { name: "Agent browser", exact: true }).click();
  const browser = page.getByLabel("Shared agent browser");
  await expect(browser).toBeVisible();
  await expect(page.locator(".chat-surface")).toBeVisible();
  const workspaceWidth = await page.locator(".workspace-surface").evaluate((element) => element.getBoundingClientRect().width);
  const splitBrowserWidth = await browser.evaluate((element) => element.getBoundingClientRect().width);
  expect(splitBrowserWidth).toBeGreaterThan(workspaceWidth * 0.3);
  expect(splitBrowserWidth).toBeLessThan(workspaceWidth * 0.7);
  await expect(browser.getByRole("textbox", { name: "Browser address" })).toHaveValue("https://example.com/");
  await expect(browser.getByRole("button", { name: "Go to browser address" })).toBeVisible();
  const downloads = browser.locator(".agent-browser-downloads summary");
  await downloads.click();
  await expect(browser.getByText("Downloads aren’t available in the web browser.")).toBeVisible();
  await downloads.click();
  await expect.poll(() => actions).toContain("resize");
  // A background raster refresh must never swallow a direct user action.
  await expect.poll(() => backgroundPollActive, { timeout: 5_000 }).toBe(true);
  const liveRaster = browser.locator(".agent-browser-frame > img");
  await expect(liveRaster).toHaveAttribute("alt", /^Live browser view of /);
  await expect(liveRaster).toHaveAttribute("src", /^blob:/);
  const viewport = await liveRaster.boundingBox();
  expect(viewport).not.toBeNull();
  await liveRaster.click({
    position: {
      x: (180 + 80) / browserViewport.width * (viewport?.width ?? browserViewport.width),
      y: (120 + 30) / browserViewport.height * (viewport?.height ?? browserViewport.height),
    },
  });
  await expect.poll(() => actions).toContain("click-point");
  await expect.poll(() => browserFrameGetCount).toBeGreaterThan(0);
  await expect.poll(async () => liveRaster.getAttribute("src")).toMatch(/^blob:/);
  await expect.poll(async () => liveRaster.evaluate((image) => (image as HTMLImageElement).naturalWidth)).toBeGreaterThan(0);
  const scrollActionsBeforeWheel = actions.filter((action) => action === "scroll").length;
  await liveRaster.hover();
  await page.mouse.wheel(0, 620);
  await expect.poll(() => actions.filter((action) => action === "scroll").length).toBeGreaterThan(scrollActionsBeforeWheel);
  await expect(browser.getByLabel("Pop out browser")).toBeVisible();
  await browser.locator(".agent-browser-frame > img").click({ position: { x: 400, y: 300 } });
  await expect.poll(() => actions).toContain("click-point");
  await expect(browser.getByText("Agent browser tools are paused")).toBeVisible();
  await browser.getByLabel("Return browser control to agent").click();
  await expect(browser.getByText("Agent browser tools are paused")).not.toBeVisible();
  await browser.getByLabel("Use full-width browser").click();
  await expect(page.locator(".chat-surface")).not.toBeVisible();
  const fullBrowserWidth = await browser.evaluate((element) => element.getBoundingClientRect().width);
  expect(Math.abs(fullBrowserWidth - workspaceWidth)).toBeLessThanOrEqual(1);
  await browser.getByLabel("Show chat beside browser").click();
  await expect(page.locator(".chat-surface")).toBeVisible();
  // Tabs are stateful: opening and closing one updates the shared session rather
  // than merely changing local pane chrome.
  await expect(browser.getByRole("tab")).toHaveCount(2);
  await browser.getByLabel("New browser tab").click();
  await expect(browser.getByRole("tab")).toHaveCount(3);
  await expect(browser.getByRole("tab", { name: "New Tab" })).toHaveAttribute("aria-selected", "true");
  await browser.getByLabel("Close tab Second Tab").click();
  await expect.poll(() => actions).toContain("tab");
  expect(tabRequests).toEqual([
    { tabAction: "new", index: -1 },
    { tabAction: "close", index: 1 },
  ]);
  await expect(browser.getByRole("tab")).toHaveCount(2);
  await expect(browser.getByRole("tab", { name: "New Tab" })).toHaveAttribute("aria-selected", "true");

  await browser.getByLabel("Take browser control").click();
  await expect.poll(() => actions).toContain("claim-control");
  await expect(browser.getByText("Agent browser tools are paused")).toBeVisible();
  await browser.getByLabel("Return browser control to agent").click();
  await expect.poll(() => actions).toContain("release-control");
  await expect(browser.getByText("Agent browser tools are paused")).not.toBeVisible();

  // A transient worker/network loss keeps the last good page mounted instead
  // of flashing a fatal reconnect screen. Once the network returns, the next
  // interaction wakes the frame transport and recovers automatically.
  const frameAttemptsBeforeOutage = browserFrameAttemptCount;
  browserDisconnected = true;
  await browser.getByRole("button", { name: "Scroll page down" }).click();
  await expect.poll(() => browserFrameAttemptCount).toBeGreaterThan(frameAttemptsBeforeOutage);
  await expect(liveRaster).toBeVisible();
  await expect(browser.getByRole("alert")).toHaveCount(0);
  const goodFramesBeforeRecovery = browserFrameGetCount;
  browserDisconnected = false;
  await browser.getByRole("button", { name: "Scroll page down" }).click();
  await expect.poll(() => browserFrameGetCount).toBeGreaterThan(goodFramesBeforeRecovery);
  await expect(browser.getByRole("alert")).toHaveCount(0);
  await expect(browser.getByRole("tab")).toHaveCount(2);
  await expect(browser.getByRole("tab", { name: "New Tab" })).toBeVisible();

  browserFenced = true;
  await browser.getByRole("button", { name: "Scroll page down" }).click();
  const recovery = browser.getByRole("alert");
  await expect(recovery).toContainText("Reconnect to restart the paused browser.");
  await recovery.getByRole("button", { name: "Reconnect" }).click();
  await expect(browser.getByText("The browser lost track of an action and was restarted.", { exact: true })).toBeVisible();

  await browser.getByLabel("Open browser activity replay").click();
  const replay = browser.getByRole("complementary", { name: "Browser activity replay" });
  await expect(replay).toBeVisible();
  await expect(replay).toContainText("Read-only · no actions run");
  await expect(replay).toContainText("Clicked a page control");
  await expect(replay).toContainText("Inputs and URL queries are redacted");
  await replay.getByRole("button", { name: "Replay previous browser step" }).click();
  await expect(replay).toContainText("Inspected the accessible page");

  await page.setViewportSize({ width: 393, height: 852 });
  await expect(page.locator(".sidebar-scrim")).not.toBeVisible();
  await closeMobileDrawerIfOpen(page);
  await page.locator(".window-controls").getByLabel("Show agent browser").click();
  await expect(browser).toBeVisible();
  const geometry = await browser.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBeGreaterThan(600);
  const shellHeaderBox = await page.locator(".window-bar").boundingBox();
  const embeddedBrowserBox = await browser.boundingBox();
  expect(shellHeaderBox).not.toBeNull();
  expect(embeddedBrowserBox).not.toBeNull();
  expect(embeddedBrowserBox!.y).toBeGreaterThanOrEqual(shellHeaderBox!.y + shellHeaderBox!.height - 1);
  expect(embeddedBrowserBox!.y + embeddedBrowserBox!.height).toBeLessThanOrEqual(852 + 1);
  const closeReplay = replay.getByRole("button", { name: "Close browser activity replay" });
  const closeReplayBox = await closeReplay.boundingBox();
  expect(closeReplayBox?.width).toBeGreaterThanOrEqual(44);
  expect(closeReplayBox?.height).toBeGreaterThanOrEqual(44);
  await closeReplay.click();
  await expect(replay).not.toBeVisible();
  for (const target of [browser.getByLabel("New browser tab"), browser.getByLabel("Take browser control"), downloads]) {
    await expect(target).toBeInViewport();
    expect((await target.boundingBox())?.height).toBeGreaterThanOrEqual(44);
  }
  await downloads.click();
  await expect(browser.getByText("Downloads aren’t available in the web browser.")).toBeInViewport();
  await downloads.click();

  await page.setViewportSize({ width: 852, height: 393 });
  const landscapeHeaderBox = await page.locator(".window-bar").boundingBox();
  const landscapeBrowserBox = await browser.boundingBox();
  expect(landscapeHeaderBox).not.toBeNull();
  expect(landscapeBrowserBox).not.toBeNull();
  expect(landscapeBrowserBox!.y).toBeGreaterThanOrEqual(landscapeHeaderBox!.y + landscapeHeaderBox!.height - 1);
  expect(landscapeBrowserBox!.y + landscapeBrowserBox!.height).toBeLessThanOrEqual(393 + 1);
  const closeEmbeddedBrowser = browser.getByRole("button", { name: "Close browser" });
  const closeEmbeddedBrowserBox = await closeEmbeddedBrowser.boundingBox();
  expect(closeEmbeddedBrowserBox?.width).toBeGreaterThanOrEqual(44);
  expect(closeEmbeddedBrowserBox?.height).toBeGreaterThanOrEqual(44);
  await closeEmbeddedBrowser.click();
  await expect(browser).not.toBeVisible();
  await expect(page.locator(".chat-surface")).toBeVisible();

  await page.setViewportSize({ width: 393, height: 852 });
  await page.getByLabel("Open agent browser").click();
  await expect(browser).toBeVisible();
  await expect(browser.getByRole("tab")).toHaveCount(2);
  await expect(browser.getByRole("tab", { name: "New Tab" })).toBeVisible();
  await page.getByTitle("Toggle navigation").click();
  const primaryNavigation = page.getByRole("navigation", { name: "Primary navigation" });
  await expect(primaryNavigation).toBeInViewport();
  await primaryNavigation.getByRole("button", { name: "Code workspace" }).click();
  await expect(browser).not.toBeVisible();
  await expect(page.locator(".ide-workbench")).toBeVisible();
});

test("snaps, reorders, resizes, restores, and duplicates work panes", async ({ page }) => {
  const raster = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+Xv5qAAAAAElFTkSuQmCC";
  const rasterBytes = Buffer.from(raster.slice(raster.indexOf(",") + 1), "base64");
  await page.route("**/api/browser**", async (route) => {
    const requestUrl = new URL(route.request().url());
    if (requestUrl.searchParams.get("view") === "frame") {
      await route.fulfill({
        contentType: "image/png",
        headers: { "X-Fusion-Viewport-Width": "640", "X-Fusion-Viewport-Height": "720" },
        body: rasterBytes,
      });
      return;
    }
    const completeState = {
      title: "Dock test",
      url: "https://example.com/",
      screenshot: raster,
      viewport: { width: 640, height: 720 },
      updatedAt: new Date().toISOString(),
      control: { mode: "shared", expiresAt: null, remainingSeconds: 0 },
      tabs: [{ index: 0, active: true, title: "Dock test", url: "https://example.com/" }],
      targets: [],
    };
    const responseState = requestUrl.searchParams.get("view") === "metadata"
      ? { ...completeState, screenshot: undefined, viewport: undefined }
      : completeState;
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(responseState) });
  });

  await page.getByLabel("Arrange workspace panes").click();
  const layout = page.getByRole("dialog", { name: "Workspace pane layout" });
  await layout.getByRole("button", { name: /Full-width research/ }).click();
  await expect(page.locator(".workspace-surface")).toHaveAttribute("class", /pane-count-1/);
  await expect(page.getByLabel("Shared agent browser")).toBeVisible();
  await expect(page.locator(".chat-surface")).not.toBeVisible();
  await expect(page.locator(".ide-workbench")).not.toBeVisible();

  await page.getByLabel("Arrange workspace panes").click();
  await layout.getByRole("button", { name: /Code \+ browser/ }).click();
  await expect(page.locator(".workspace-surface")).toHaveAttribute("class", /pane-count-2/);
  await expect(page.locator(".ide-workbench")).toBeVisible();
  await expect(page.getByLabel("Shared agent browser")).toBeVisible();
  await expect(page.locator(".chat-surface")).not.toBeVisible();

  await page.getByLabel("Arrange workspace panes").click();
  await layout.getByRole("button", { name: /All three/ }).click();

  const surface = page.locator(".workspace-surface");
  await expect(surface).toHaveAttribute("class", /pane-count-3/);
  await expect(page.locator(".ide-workbench")).toBeVisible();
  await expect(page.getByLabel("Shared agent browser")).toBeVisible();
  await expect(page.locator(".chat-surface")).toBeVisible();
  await expect(page.getByRole("separator", { name: /^Resize/ })).toHaveCount(2);

  const firstSeparator = page.getByRole("separator", { name: /^Resize/ }).first();
  const before = Number(await firstSeparator.getAttribute("aria-valuenow"));
  await firstSeparator.focus();
  await firstSeparator.press("ArrowRight");
  await expect.poll(async () => Number(await firstSeparator.getAttribute("aria-valuenow"))).toBeGreaterThan(before);

  await page.getByLabel("Arrange workspace panes").click();
  await layout.getByLabel("Move browser left").click();
  const positions = await Promise.all(["ide", "browser", "chat"].map(async (kind) => ({
    kind,
    x: (await page.locator(`[data-pane-kind='${kind}']`).boundingBox())?.x ?? 0,
  })));
  expect([...positions].sort((left, right) => left.x - right.x).map((entry) => entry.kind)).toEqual(["ide", "browser", "chat"]);

  await page.reload();
  await expect(page.locator(".workspace-surface")).toHaveAttribute("class", /pane-count-3/);
  await expect(page.locator(".ide-workbench")).toBeVisible();
  await expect(page.getByLabel("Shared agent browser")).toBeVisible();
  await expect(page.locator(".chat-surface")).toBeVisible();

  await page.getByLabel("Arrange workspace panes").click();
  await layout.getByRole("button", { name: /Two chats/ }).click();
  await expect(page.locator(".workspace-surface")).toHaveAttribute("class", /pane-count-2/);
  await expect(page.locator(".chat-surface")).toBeVisible();
  await expect(page.getByLabel("Second chat pane")).toBeVisible();

  await page.getByLabel("Arrange workspace panes").click();
  await layout.getByRole("button", { name: /Two editors/ }).click();
  await expect(page.locator(".workspace-surface")).toHaveAttribute("class", /pane-count-2/);
  await expect(page.locator(".ide-workbench")).toBeVisible();
  await expect(page.getByLabel("Second IDE pane")).toBeVisible();
  await expect(page.locator(".chat-surface")).not.toBeVisible();
});

test("keeps touch exits visible for the browser and command palette", async ({ page }) => {
  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);
  await page.locator(".window-bar").getByTitle("Open Command Deck").click();
  const closePalette = page.getByRole("button", { name: "Close command palette" });
  await expect(closePalette).toBeVisible();
  const paletteCloseBox = await closePalette.boundingBox();
  expect(paletteCloseBox?.width).toBeGreaterThanOrEqual(44);
  expect(paletteCloseBox?.height).toBeGreaterThanOrEqual(44);
  await closePalette.click();
  await expect(page.getByRole("dialog", { name: "Command palette" })).not.toBeVisible();

  await page.goto("/browser?threadId=fusion-local-thread&workspaceKey=browser-browser");
  await page.locator("html").evaluate((element) => element.style.setProperty("--safe-top", "47px"));
  const closeBrowser = page.getByRole("button", { name: "Close browser" });
  await expect(closeBrowser).toBeVisible();
  const browserCloseBox = await closeBrowser.boundingBox();
  expect(browserCloseBox?.width).toBeGreaterThanOrEqual(44);
  expect(browserCloseBox?.height).toBeGreaterThanOrEqual(44);
  expect(browserCloseBox?.y).toBeGreaterThanOrEqual(47);
});

test("routes command search into the isolated quick-file deck", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator(".window-bar").getByTitle("Open Command Deck").click();
  const commandPalette = page.getByRole("dialog", { name: "Command palette" });
  await commandPalette.getByPlaceholder("Search commands, files, and settings…").fill("quick-open");
  await commandPalette.getByRole("option", { name: /Quick-open workspace file/ }).click();

  const quickFile = page.getByRole("dialog", { name: "Quick-open a workspace file" });
  await expect(quickFile).toBeVisible();
  await expect(commandPalette).not.toBeVisible();
  await quickFile.getByPlaceholder("Type a path or filename…").fill("styles.css");
  await quickFile.getByRole("button", { name: /styles\.css/ }).click();

  await expect(quickFile).not.toBeVisible();
  await expect(page.locator(".ide-workbench")).toBeVisible();
  await expect(page.getByRole("button", { name: "Open src/styles.css" })).toBeVisible();
});

test("routes workspace file mutations through one keyboard-safe dialog host", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("button", { name: "Code workspace", exact: true }).click();
  await expect(page.locator(".ide-workbench")).toBeVisible();
  const sidebarFiles = page.getByRole("tabpanel", { name: "Workspace files" });

  await sidebarFiles.getByRole("button", { name: "Create file" }).click();
  let dialog = page.getByRole("dialog", { name: "Create workspace file" });
  await expect(dialog).toBeVisible();
  const filePath = dialog.getByLabel("Relative file path");
  await filePath.fill("src/generated.ts");
  await filePath.press("Enter");
  await expect(dialog).not.toBeVisible();
  await expect(page.getByRole("button", { name: "Open src/generated.ts" })).toBeVisible();

  await sidebarFiles.getByRole("button", { name: "Rename selected file or folder" }).click();
  dialog = page.getByRole("dialog", { name: "Rename file" });
  const renamePath = dialog.getByLabel("New relative path");
  await renamePath.fill("src/renamed.ts");
  await renamePath.press("Enter");
  await expect(dialog).not.toBeVisible();
  await expect(page.getByRole("button", { name: "Open src/renamed.ts" })).toBeVisible();

  await sidebarFiles.getByRole("button", { name: "Delete selected file or folder" }).click();
  dialog = page.getByRole("dialog", { name: "Delete file" });
  await expect(dialog.getByText("Delete src/renamed.ts. This cannot be undone.", { exact: true })).toBeVisible();
  await dialog.getByRole("button", { name: "Delete", exact: true }).click();
  await expect(dialog).not.toBeVisible();
  await expect(page.getByRole("button", { name: "Open src/renamed.ts" })).not.toBeVisible();

  await sidebarFiles.getByRole("button", { name: "Create folder" }).click();
  dialog = page.getByRole("dialog", { name: "Create workspace folder" });
  await dialog.getByLabel("Relative folder path").fill("src/generated");
  await dialog.getByRole("button", { name: "Create folder" }).click();
  await expect(dialog).not.toBeVisible();
  await expect(sidebarFiles.getByRole("treeitem", { name: "generated" })).toBeVisible();

  await sidebarFiles.getByRole("button", { name: "Create folder" }).click();
  dialog = page.getByRole("dialog", { name: "Create workspace folder" });
  await dialog.getByLabel("Relative folder path").fill("src/generated");
  await dialog.getByRole("button", { name: "Create folder" }).click();
  await expect(dialog.getByText("That workspace path already exists.", { exact: true })).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();

  await sidebarFiles.getByRole("treeitem", { name: "generated" }).click();
  await sidebarFiles.getByRole("button", { name: "Delete selected file or folder" }).click();
  dialog = page.getByRole("dialog", { name: "Delete directory" });
  await expect(dialog.getByText(/Delete src\/generated and every file and folder it contains/)).toBeVisible();
  await dialog.getByRole("button", { name: "Delete", exact: true }).click();
  await expect(sidebarFiles.getByRole("treeitem", { name: "generated" })).not.toBeVisible();
});

test("previews and applies laptop workspace uploads through the isolated dialog host", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("button", { name: "Code workspace", exact: true }).click();
  await expect(page.locator(".ide-workbench")).toBeVisible();
  const sidebarFiles = page.getByRole("tabpanel", { name: "Workspace files" });
  const uploadPayload = {
    name: "uploaded-contract.ts",
    mimeType: "text/typescript",
    buffer: Buffer.from("export const uploadedContract = true;\n"),
  };

  await sidebarFiles.getByRole("button", { name: "Upload files or a folder from this device" }).click();
  const fileChooserPromise = page.waitForEvent("filechooser");
  await sidebarFiles.getByRole("menuitem", { name: /Upload files/ }).click();
  await (await fileChooserPromise).setFiles(uploadPayload);

  let dialog = page.getByRole("dialog", { name: "Upload files to Browser workspace" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByText("1 text file ready", { exact: true })).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();

  await sidebarFiles.getByRole("button", { name: "Upload files or a folder from this device" }).click();
  const secondChooserPromise = page.waitForEvent("filechooser");
  await sidebarFiles.getByRole("menuitem", { name: /Upload files/ }).click();
  await (await secondChooserPromise).setFiles(uploadPayload);
  dialog = page.getByRole("dialog", { name: "Upload files to Browser workspace" });
  await dialog.getByRole("button", { name: "Upload workspace" }).click();
  await expect(dialog).not.toBeVisible();
  await expect(sidebarFiles.getByRole("treeitem", { name: "uploaded-contract.ts" })).toBeVisible();

  await sidebarFiles.getByRole("button", { name: "Upload files or a folder from this device" }).click();
  const conflictChooserPromise = page.waitForEvent("filechooser");
  await sidebarFiles.getByRole("menuitem", { name: /Upload files/ }).click();
  await (await conflictChooserPromise).setFiles(uploadPayload);
  dialog = page.getByRole("dialog", { name: "Upload files to Browser workspace" });
  await expect(dialog.getByText("Existing files with matching paths will be replaced when you confirm.", { exact: true })).toBeVisible();
  await dialog.getByRole("button", { name: "Cancel" }).click();
  await expect(dialog).not.toBeVisible();
});

test("keeps guided prompts and code search inside the isolated deck host", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator(".window-bar").getByTitle("Open Command Deck").click();
  let commandPalette = page.getByRole("dialog", { name: "Command palette" });
  await commandPalette.getByPlaceholder("Search commands, files, and settings…").fill("prompt reactor");
  await commandPalette.getByRole("option", { name: /Open Prompt Reactor/ }).click();

  const promptReactor = page.getByRole("dialog", { name: "Prompt Reactor" });
  await expect(promptReactor).toBeVisible();
  await expect(commandPalette).not.toBeVisible();
  await promptReactor.getByRole("button", { name: /Polish the interface/ }).click();
  await expect(promptReactor).not.toBeVisible();
  await expect(page.getByRole("textbox", { name: "Message Fusion" })).toHaveValue(/Inspect the current interface and polish it/);

  await page.locator(".window-bar").getByTitle("Open Command Deck").click();
  commandPalette = page.getByRole("dialog", { name: "Command palette" });
  await commandPalette.getByPlaceholder("Search commands, files, and settings…").fill("search workspace contents");
  await commandPalette.getByRole("option", { name: /Search workspace contents/ }).click();

  const codeSearch = page.getByRole("dialog", { name: "Search the code field" });
  await expect(codeSearch).toBeVisible();
  await expect(commandPalette).not.toBeVisible();
  await codeSearch.getByLabel("Search every loaded file").fill("background: #181818");
  await codeSearch.getByRole("button", { name: /src\/styles\.css.*line 6/i }).click();

  await expect(codeSearch).not.toBeVisible();
  await expect(page.locator(".ide-workbench")).toBeVisible();
  await expect(page.getByRole("button", { name: "Open src/styles.css" })).toBeVisible();
});

test("routes utility surfaces through the isolated deck host", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });

  const openCommand = async (query: string, optionName: RegExp): Promise<void> => {
    await page.locator(".window-bar").getByTitle("Open Command Deck").click();
    const commandPalette = page.getByRole("dialog", { name: "Command palette" });
    await commandPalette.getByPlaceholder("Search commands, files, and settings…").fill(query);
    await commandPalette.getByRole("option", { name: optionName }).click();
    await expect(commandPalette).not.toBeVisible();
  };

  await openCommand("run ledger", /Open Run Ledger/);
  const ledger = page.getByRole("dialog", { name: "Run Ledger" });
  await expect(ledger).toBeVisible();
  await expect(ledger.getByText(/Thread .* · .* mode/)).toBeVisible();
  await ledger.getByRole("button", { name: "Close Run Ledger" }).click();
  await expect(ledger).not.toBeVisible();

  await openCommand("browser backup", /Open browser backup & restore/);
  const vault = page.getByRole("dialog", { name: "Workspace Vault" });
  await expect(vault).toBeVisible();
  await vault.getByRole("button", { name: "Close Workspace Vault" }).click();
  await expect(vault).not.toBeVisible();

  await openCommand("live preview", /Open Live Preview/);
  const preview = page.getByRole("dialog", { name: "Live Preview" });
  await expect(preview).toBeVisible();
  await preview.getByRole("button", { name: "Close Live Preview" }).click();
  await expect(preview).not.toBeVisible();
});

test("restores a mounted-workspace checkpoint through the visible Vault without deleting later files", async ({ page }) => {
  await page.addInitScript(() => {
    window.localStorage.setItem(
      "fusion-account:fusion-local-owner:fusion-workspace-preference",
      JSON.stringify({ mode: "server", connectionId: "mounted", workspaceRoot: ".", label: "checkpoint workspace" }),
    );
  });
  let serverContent = "before checkpoint\n";
  let restoreRequest: { changes?: Array<{ file?: { path?: string; content?: string }; overwrite?: boolean; expectedContent?: string }> } | null = null;
  await page.route("**/api/workspace**", async (route) => {
    if (route.request().method() === "POST") {
      restoreRequest = route.request().postDataJSON() as typeof restoreRequest;
      serverContent = restoreRequest?.changes?.[0]?.file?.content ?? serverContent;
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ ok: true }) });
      return;
    }
    await route.fulfill({
      contentType: "application/json",
      body: JSON.stringify({
        enabled: true,
        connectionId: "mounted",
        connectionKind: "mounted",
        workspaceRoot: ".",
        label: "checkpoint workspace",
        mountLabel: "/workspace",
        files: [
          { path: "src/checkpoint.ts", language: "typescript", content: serverContent, version: 1 },
          ...(serverContent === "after checkpoint\n" ? [{ path: "src/later.ts", language: "typescript", content: "preserve me\n", version: 1 }] : []),
        ],
        directories: ["src"],
        git: { repository: false, branch: null },
      }),
    });
  });

  const openVault = async () => {
    await page.locator(".window-bar").getByTitle("Open Command Deck").click();
    const palette = page.getByRole("dialog", { name: "Command palette" });
    await palette.getByPlaceholder("Search commands, files, and settings…").fill("browser backup");
    await palette.getByRole("option", { name: /Open browser backup & restore/ }).click();
    await expect(palette).not.toBeVisible();
    return page.getByRole("dialog", { name: "Workspace Vault" });
  };

  await page.reload();
  await page.setViewportSize({ width: 1_440, height: 900 });
  await openChatSurface(page);
  let vault = await openVault();
  await expect(vault.getByRole("button", { name: /Create checkpoint/ })).toBeEnabled();
  await vault.getByRole("button", { name: /Create checkpoint/ }).click();
  await expect(vault).toContainText("Manual checkpoint · 1 files");
  await vault.getByRole("button", { name: "Close Workspace Vault" }).click();

  serverContent = "after checkpoint\n";
  await page.reload();
  await openChatSurface(page);
  vault = await openVault();
  await vault.getByRole("button", { name: "Restore" }).click();
  await expect(vault).not.toBeVisible();
  await expect(page.getByRole("status")).toContainText("Files created later were preserved");
  expect(restoreRequest).toEqual(expect.objectContaining({
    changes: [expect.objectContaining({
      file: expect.objectContaining({ path: "src/checkpoint.ts", content: "before checkpoint\n" }),
      overwrite: true,
      expectedContent: "after checkpoint\n",
    })],
  }));
  expect(serverContent).toBe("before checkpoint\n");
});

test("keeps the shell and composer inside every supported viewport", async ({ page }, testInfo: TestInfo) => {
  for (const contract of deviceContracts) {
    await page.setViewportSize({ width: contract.width, height: contract.height });
    if (contract.width <= 1024) {
      await closeMobileDrawerIfOpen(page);
    }
    const layout = await measureLayout(page);

    expect(layout.viewportWidth, contract.name).toBe(contract.width);
    expect(layout.viewportHeight, contract.name).toBe(contract.height);
    expect(layout.documentWidth, `${contract.name} horizontal overflow`).toBeLessThanOrEqual(contract.width + 1);
    expect(layout.documentHeight, `${contract.name} vertical overflow`).toBeLessThanOrEqual(contract.height + 1);
    expect(Math.abs(layout.shellBottom - contract.height), `${contract.name} shell bottom`).toBeLessThanOrEqual(1);
    expect(Math.abs(layout.composerBottom - contract.height), `${contract.name} composer bottom`).toBeLessThanOrEqual(1);

    if (contract.capture) {
      await testInfo.attach(`${contract.name}.png`, {
        body: await page.screenshot(),
        contentType: "image/png",
      });
    }
  }
});

test("does not double-count a home-indicator inset excluded by the visual viewport", async ({ page }) => {
  await page.setViewportSize({ width: 393, height: 852 });
  await page.locator("html").evaluate((element) => {
    element.style.setProperty("--safe-bottom", "34px");
  });

  const result = await page.evaluate(() => {
    const composer = document.querySelector<HTMLElement>(".composer");
    const composerBox = document.querySelector<HTMLElement>(".composer-box");
    if (!composer || !composerBox) throw new Error("Composer contract elements are missing");
    const composerRect = composer.getBoundingClientRect();
    const boxRect = composerBox.getBoundingClientRect();
    return {
      composerBottom: composerRect.bottom,
      visibleBottomGap: composerRect.bottom - boxRect.bottom,
      paddingBottom: Number.parseFloat(getComputedStyle(composer).paddingBottom),
    };
  });

  expect(Math.abs(result.composerBottom - 852)).toBeLessThanOrEqual(1);
  expect(result.paddingBottom).toBe(2);
  expect(result.visibleBottomGap).toBeGreaterThanOrEqual(1);
  expect(result.visibleBottomGap).toBeLessThanOrEqual(3);
});

test("keeps the launch surface quiet and exposes advanced modes on demand", async ({ page }, testInfo: TestInfo) => {
  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);

  const launch = page.locator(".empty-chat");
  await expect(launch.getByRole("heading", { name: "Start at the prompt." })).toBeVisible();
  await expect(launch.getByRole("button", { name: /Open code workspace/ })).toBeVisible();
  await expect(launch.locator(".reactor-readout")).toHaveCount(0);
  await expect(launch.locator(".signal-row")).toHaveCount(0);
  await testInfo.attach("quiet-launch-phone.png", {
    body: await page.screenshot(),
    contentType: "image/png",
  });

  const modeTrigger = page.locator(".agent-mode-trigger");
  await expect(modeTrigger).toContainText("Auto");
  await expect(page.locator(".agent-mode-menu")).toHaveCount(0);
  await modeTrigger.click();
  const menu = page.getByRole("menu", { name: "Agent operating mode" });
  await expect(menu).toBeVisible();
  await expect(menu.getByRole("menuitemradio")).toHaveCount(4);
  await page.keyboard.press("Escape");
  await expect(menu).not.toBeVisible();
  await modeTrigger.click();
  await menu.getByRole("menuitemradio", { name: /Review/ }).click();
  await expect(modeTrigger).toContainText("Review");
  await expect(menu).not.toBeVisible();
});

test("starts a clean account-owned chat from both new-chat controls", async ({ page }) => {
  const sourceThreadId = "new-chat-source";
  const sourceMessages: UIMessage[] = [
    { id: "new-chat-user", role: "user", parts: [{ type: "text", text: "This belongs only to the previous chat." }] },
    { id: "new-chat-assistant", role: "assistant", parts: [{ type: "text", text: "Previous chat restored." }] },
  ];
  const requestedThreadIds: string[] = [];
  await page.route("**/api/chat?**", async (route) => {
    const url = new URL(route.request().url());
    if (url.searchParams.get("list") === "threads") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: [{ id: sourceThreadId, title: "Previous chat", updatedAt: Date.now() }] }) });
      return;
    }
    const requestedThreadId = url.searchParams.get("threadId") ?? "";
    requestedThreadIds.push(requestedThreadId);
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(requestedThreadId === sourceThreadId ? sourceMessages : []) });
  });

  await page.evaluate((threadId) => localStorage.setItem("fusion-account:fusion-local-owner:fusion-thread-id", threadId), sourceThreadId);
  await page.reload();
  await openChatSurface(page);
  await expect(page.getByText("Previous chat restored.", { exact: true })).toBeVisible();

  await page.getByRole("button", { name: "Start a new chat" }).click();
  await expect(page.getByRole("heading", { name: "Start at the prompt." })).toBeVisible();
  await expect(page.getByText("Previous chat restored.", { exact: true })).not.toBeVisible();
  const sidebarThreadId = await page.evaluate(() => localStorage.getItem("fusion-account:fusion-local-owner:fusion-thread-id"));
  expect(sidebarThreadId).toMatch(/^fusion-/);
  expect(sidebarThreadId).not.toBe(sourceThreadId);
  await expect.poll(() => requestedThreadIds).toContain(sidebarThreadId);

  await page.getByText("Previous chat", { exact: true }).click();
  await expect(page.getByText("Previous chat restored.", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "New chat", exact: true }).first().click();
  await expect(page.getByRole("heading", { name: "Start at the prompt." })).toBeVisible();
  await expect(page.getByText("Previous chat restored.", { exact: true })).not.toBeVisible();
});

test("edits, retries, and forks messages as durable conversation branches", async ({ page }, testInfo: TestInfo) => {
  const sourceMessages: UIMessage[] = [
    { id: "source-user-1", role: "user", parts: [{ type: "text", text: "Build a compact status card." }] },
    { id: "source-assistant-1", role: "assistant", parts: [{ type: "text", text: "I can build that card." }] },
  ];
  const branchMessages: UIMessage[] = [];
  const capture: {
    branchRequest: Record<string, unknown> | null;
    chatRequest: { threadId?: string; messages?: UIMessage[] } | null;
  } = { branchRequest: null, chatRequest: null };

  await page.route("**/api/chat/branch", async (route) => {
    capture.branchRequest = route.request().postDataJSON() as Record<string, unknown>;
    await route.fulfill({
      contentType: "application/json",
      body: JSON.stringify({ thread: { id: "edited-branch", title: "Branch · status card", updatedAt: Date.now() }, copiedMessages: 0 }),
    });
  });
  await page.route("**/api/chat?**", async (route) => {
    const url = new URL(route.request().url());
    if (url.searchParams.get("list") === "threads") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: [{ id: "source-thread", title: "Build a compact status card", updatedAt: Date.now() }] }) });
      return;
    }
    await route.fulfill({
      contentType: "application/json",
      body: JSON.stringify(url.searchParams.get("threadId") === "edited-branch" ? branchMessages : sourceMessages),
    });
  });
  await page.route("**/api/chat", async (route) => {
    if (route.request().method() !== "POST") return route.fallback();
    capture.chatRequest = route.request().postDataJSON() as { threadId?: string; messages?: UIMessage[] };
    const events = [
      { type: "start", messageId: "branch-assistant" },
      { type: "text-start", id: "answer" },
      { type: "text-delta", id: "answer", delta: "Here is the revised result." },
      { type: "text-end", id: "answer" },
      { type: "finish", finishReason: "stop" },
    ].map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n";
    await route.fulfill({
      status: 200,
      headers: { "content-type": "text/event-stream", "x-vercel-ai-ui-message-stream": "v1" },
      body: events,
    });
  });

  await page.evaluate(() => localStorage.setItem("fusion-account:fusion-local-owner:fusion-thread-id", "source-thread"));
  await page.reload();
  await openChatSurface(page);
  await expect(page.getByText("Build a compact status card.", { exact: true })).toBeVisible();
  await expect(page.getByRole("button", { name: "Try assistant response again in a branch" })).toBeAttached();

  await page.getByRole("button", { name: "Edit message and continue in a branch" }).click();
  const editor = page.getByRole("textbox", { name: "Edit prompt" });
  await expect(editor).toHaveValue("Build a compact status card.");
  await editor.fill("Build a compact status card with live health data.");
  await page.getByRole("button", { name: "Send as branch" }).click();
  await expect.poll(() => capture.branchRequest).not.toBeNull();
  expect(capture.branchRequest).toMatchObject({
    sourceThreadId: "source-thread",
    newThreadId: expect.any(String),
    boundaryMessageId: "source-user-1",
    placement: "before",
  });
  await expect.poll(() => capture.chatRequest?.threadId).toBe("edited-branch");
  expect(capture.chatRequest?.messages?.at(-1)?.parts).toContainEqual({ type: "text", text: "Build a compact status card with live health data." });
  await expect(page.getByText("Here is the revised result.", { exact: true })).toBeVisible();
  await testInfo.attach("message-edit-branch-desktop.png", { body: await page.locator(".chat-surface").screenshot(), contentType: "image/png" });

  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);
  const actionButtons = page.locator(".message-actions button");
  await expect(actionButtons.first()).toBeVisible();
  for (const button of await actionButtons.all()) {
    expect((await button.boundingBox())?.height).toBeGreaterThanOrEqual(44);
  }
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(394);
});

test("shares and exports a conversation through a private responsive dialog", async ({ page }, testInfo: TestInfo) => {
  const threadId = "portable-thread";
  const messages: UIMessage[] = [
    { id: "portable-user", role: "user", parts: [{ type: "text", text: "Summarize the current workspace." }] },
    { id: "portable-assistant", role: "assistant", parts: [{ type: "text", text: "The workspace is ready." }] },
  ];
  let share: {
    id: string;
    threadId: string;
    title: string;
    createdAt: string;
    updatedAt: string;
    expiresAt: string;
    viewerPath: string;
  } | null = null;
  const mutations: string[] = [];
  const exports: string[] = [];

  await page.route("**/api/chat?**", async (route) => {
    const url = new URL(route.request().url());
    if (url.searchParams.get("list") === "threads") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: [{ id: threadId, title: "Workspace summary", updatedAt: Date.now() }] }) });
      return;
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(messages) });
  });
  await page.route("**/api/chat/shares**", async (route) => {
    const request = route.request();
    if (request.method() === "GET") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ shares: share ? [share] : [] }) });
      return;
    }
    if (request.method() === "DELETE") {
      mutations.push("revoke");
      share = null;
      await route.fulfill({ status: 204, body: "" });
      return;
    }
    mutations.push(request.method() === "PUT" ? "refresh" : "create");
    const now = new Date().toISOString();
    share = {
      id: "f1f469e1-d6bb-41fd-b36d-2259b744ee37",
      threadId,
      title: "Workspace summary",
      createdAt: share?.createdAt ?? now,
      updatedAt: now,
      expiresAt: new Date(Date.now() + 7 * 86_400_000).toISOString(),
      viewerPath: "/share/abcdefghijklmnopqrstuvwxyzABCDEFGH123456789",
    };
    await route.fulfill({ status: request.method() === "POST" ? 201 : 200, contentType: "application/json", body: JSON.stringify({ share }) });
  });
  await page.route("**/api/chat/export?**", async (route) => {
    exports.push(new URL(route.request().url()).searchParams.get("format") ?? "");
    await route.fulfill({ contentType: "text/markdown", headers: { "Content-Disposition": "attachment; filename=workspace-summary.md" }, body: "# Workspace summary" });
  });

  await page.evaluate((id) => localStorage.setItem("fusion-account:fusion-local-owner:fusion-thread-id", id), threadId);
  await page.reload();
  await openChatSurface(page);
  await expect(page.getByText("The workspace is ready.", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Share or export conversation" }).click();
  const dialog = page.getByRole("dialog", { name: "Share or export" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByText("Private by default", { exact: true })).toBeVisible();
  await dialog.getByRole("button", { name: "Create private link" }).click();
  await expect(dialog.getByRole("textbox", { name: "Read-only conversation link" })).toHaveValue(/\/share\//);
  await dialog.getByRole("button", { name: "Update snapshot" }).click();
  await expect.poll(() => mutations).toEqual(["create", "refresh"]);
  await dialog.getByRole("button", { name: "Markdown" }).click();
  await expect.poll(() => exports).toContain("markdown");

  await page.setViewportSize({ width: 393, height: 560 });
  const geometry = await dialog.evaluate((element) => {
    const select = element.querySelector<HTMLSelectElement>("select");
    const buttons = [...element.querySelectorAll<HTMLButtonElement>("button")];
    return {
      width: element.scrollWidth,
      clientWidth: element.clientWidth,
      height: element.getBoundingClientRect().height,
      selectFontSize: select ? Number.parseFloat(getComputedStyle(select).fontSize) : 0,
      shortestButton: Math.min(...buttons.map((button) => button.getBoundingClientRect().height)),
    };
  });
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBe(560);
  expect(geometry.selectFontSize).toBeGreaterThanOrEqual(16);
  expect(geometry.shortestButton).toBeGreaterThanOrEqual(44);
  await testInfo.attach("conversation-share-phone.png", { body: await dialog.screenshot(), contentType: "image/png" });

  await dialog.getByRole("button", { name: "Revoke" }).click();
  await dialog.getByRole("button", { name: "Confirm revoke" }).click();
  await expect.poll(() => mutations).toEqual(["create", "refresh", "revoke"]);
  await expect(dialog.getByRole("button", { name: "Create private link" })).toBeVisible();
});

test("reviews and imports a portable conversation into a separate owned chat", async ({ page }, testInfo: TestInfo) => {
  const archive = {
    schema: "fusion.conversation",
    version: 1,
    threadId: "source-thread",
    title: "Imported deployment review",
    sourceUpdatedAt: "2026-08-15T10:00:00.000Z",
    exportedAt: "2026-08-15T10:01:00.000Z",
    messages: [{ role: "user", text: "Review this deployment.", attachments: [], omittedToolActivity: 0 }],
  };
  const requests: Array<{ action: string; destinationThreadId?: string; expectedFingerprint?: string }> = [];
  await page.route("**/api/chat/import", async (route) => {
    const body = route.request().postDataJSON() as { action: string; destinationThreadId?: string; expectedFingerprint?: string };
    requests.push(body);
    if (body.action === "preview") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ preview: {
        fingerprint: "a".repeat(64),
        title: archive.title,
        sourceUpdatedAt: archive.sourceUpdatedAt,
        exportedAt: archive.exportedAt,
        messageCount: 1,
        userMessages: 1,
        assistantMessages: 0,
        attachmentReferences: 0,
        omittedToolOperations: 0,
        characterCount: 23,
        firstPrompt: "Review this deployment.",
      } }) });
      return;
    }
    await route.fulfill({ status: 201, contentType: "application/json", body: JSON.stringify({ thread: { id: body.destinationThreadId, title: archive.title, updatedAt: Date.now() }, importedMessages: 1 }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("button", { name: "Import portable conversation" }).click();
  const dialog = page.getByRole("dialog", { name: "Import a saved chat" });
  const chooserPromise = page.waitForEvent("filechooser");
  await dialog.getByRole("button", { name: "Choose JSON export" }).click();
  await (await chooserPromise).setFiles({ name: "deployment-review.json", mimeType: "application/json", buffer: Buffer.from(JSON.stringify(archive)) });
  await expect(dialog.getByText("A separate chat will be created.", { exact: true })).toBeVisible();
  await expect(dialog.locator("blockquote")).toContainText("Review this deployment.");
  await dialog.getByRole("button", { name: "Import as new chat" }).click();
  await expect(dialog.getByText("Conversation imported", { exact: true })).toBeVisible();
  expect(requests.map((request) => request.action)).toEqual(["preview", "apply"]);
  expect(requests[1]?.expectedFingerprint).toBe("a".repeat(64));
  expect(requests[1]?.destinationThreadId).toMatch(/^fusion-/);

  await page.setViewportSize({ width: 393, height: 852 });
  const geometry = await dialog.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBe(852);
  await testInfo.attach("conversation-import-phone.png", { body: await page.screenshot(), contentType: "image/png" });
});

test("renders the prompt workspace picker as a real IDE tree", async ({ page }, testInfo: TestInfo) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator('[data-action="browse-prompt-workspace"]').click();

  const explorer = page.getByRole("dialog", { name: "Workspace file explorer" });
  const tree = explorer.getByRole("tree", { name: "Workspace paths" });
  const sourceFolder = tree.locator(".context-tree-row.directory").filter({ hasText: /^src$/ });
  const activeFile = tree.locator(".context-tree-row.file.active").filter({ hasText: "app.tsx" });
  await expect(explorer).toBeVisible();
  await expect(tree).toBeVisible();
  await expect(sourceFolder).toHaveAttribute("aria-expanded", "true");
  await expect(activeFile).toBeVisible();
  await expect(sourceFolder).toHaveCSS("border-top-width", "0px");
  await expect(sourceFolder).toHaveCSS("border-radius", "2px");
  await expect(sourceFolder).toHaveCSS("box-shadow", "none");

  const indentWidth = await activeFile.locator(".context-tree-indent").evaluate((element) => element.getBoundingClientRect().width);
  expect(indentWidth).toBe(15);
  await testInfo.attach("prompt-workspace-tree-desktop.png", {
    body: await explorer.screenshot(),
    contentType: "image/png",
  });

  await sourceFolder.click();
  await expect(sourceFolder).toHaveAttribute("aria-expanded", "false");
  await expect(activeFile).toHaveCount(0);
  const search = explorer.getByPlaceholder("Find a file or folder");
  await search.fill("styles.css");
  const searchResult = tree.locator(".context-tree-row.file").filter({ hasText: "styles.css" });
  await expect(searchResult).toBeVisible();
  await expect(searchResult.locator("em")).toHaveText("src");
  const searchGeometry = await searchResult.evaluate((element) => {
    const glyph = element.querySelector<HTMLElement>(".file-glyph");
    const label = element.querySelector<HTMLElement>(".context-tree-label");
    const parent = element.querySelector<HTMLElement>("em");
    if (!glyph || !label || !parent) throw new Error("Search result columns are incomplete");
    return {
      glyphWidth: glyph.getBoundingClientRect().width,
      glyphRight: glyph.getBoundingClientRect().right,
      labelLeft: label.getBoundingClientRect().left,
      labelRight: label.getBoundingClientRect().right,
      parentLeft: parent.getBoundingClientRect().left,
    };
  });
  expect(searchGeometry.glyphWidth).toBeLessThanOrEqual(20);
  expect(searchGeometry.glyphRight).toBeLessThanOrEqual(searchGeometry.labelLeft);
  expect(searchGeometry.labelRight).toBeLessThanOrEqual(searchGeometry.parentLeft);
  await explorer.getByRole("button", { name: "Close workspace file explorer" }).click();

  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);
  await page.locator('[data-action="browse-prompt-workspace"]').click();
  const mobileExplorer = page.getByRole("dialog", { name: "Workspace file explorer" });
  const mobileRow = mobileExplorer.locator(".context-tree-row").first();
  await expect(mobileExplorer).toBeVisible();
  expect((await mobileRow.boundingBox())?.height).toBeGreaterThanOrEqual(44);
  expect((await mobileExplorer.getByRole("button", { name: "Close workspace file explorer" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
});

test("maps agent memories in a responsive, inspectable Galaxy", async ({ page }, testInfo: TestInfo) => {
  const now = Date.now();
  await page.route("**/api/memory-vault?**", async (route) => {
    const url = new URL(route.request().url());
    if (url.searchParams.get("view") !== "graph") return route.fallback();
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({
      generatedAt: now,
      parsedDocuments: 3,
      truncated: false,
      nodes: [
        { id: "folder:shared", kind: "scope", scope: "shared", label: "Shared", path: "shared", referenceCount: 0 },
        { id: "folder:shared/preferences", kind: "folder", scope: "shared", label: "preferences", path: "shared/preferences", parentId: "folder:shared", referenceCount: 0 },
        { id: "note:shared/preferences/editor.md", kind: "note", scope: "shared", label: "editor", path: "shared/preferences/editor.md", parentId: "folder:shared/preferences", size: 52, updatedAt: now, excerpt: "Use strict TypeScript for Fusion UI.", referenceCount: 1 },
        { id: "folder:workspaces", kind: "scope", scope: "workspace", label: "Workspaces", path: "workspaces", referenceCount: 0 },
        { id: "folder:workspaces/server-example-compute-5", kind: "workspace", scope: "workspace", workspaceKey: "server-example-compute-5", label: "example-compute-5", path: "workspaces/server-example-compute-5", parentId: "folder:workspaces", referenceCount: 0 },
        { id: "note:workspaces/server-example-compute-5/architecture.md", kind: "note", scope: "workspace", workspaceKey: "server-example-compute-5", label: "architecture", path: "workspaces/server-example-compute-5/architecture.md", parentId: "folder:workspaces/server-example-compute-5", size: 84, updatedAt: now, excerpt: "Fusion architecture and model routing.", referenceCount: 1 },
        { id: "folder:handoffs", kind: "scope", scope: "handoffs", label: "Handoffs", path: "handoffs", referenceCount: 0 },
        { id: "note:handoffs/next-agent.md", kind: "note", scope: "handoffs", label: "next-agent", path: "handoffs/next-agent.md", parentId: "folder:handoffs", size: 40, updatedAt: now, excerpt: "Continue the roadmap.", referenceCount: 0 },
      ],
      edges: [
        { id: "h1", source: "folder:shared", target: "folder:shared/preferences", kind: "hierarchy" },
        { id: "h2", source: "folder:shared/preferences", target: "note:shared/preferences/editor.md", kind: "hierarchy" },
        { id: "h3", source: "folder:workspaces", target: "folder:workspaces/server-example-compute-5", kind: "hierarchy" },
        { id: "h4", source: "folder:workspaces/server-example-compute-5", target: "note:workspaces/server-example-compute-5/architecture.md", kind: "hierarchy" },
        { id: "h5", source: "folder:handoffs", target: "note:handoffs/next-agent.md", kind: "hierarchy" },
        { id: "r1", source: "note:shared/preferences/editor.md", target: "note:workspaces/server-example-compute-5/architecture.md", kind: "reference" },
      ],
    }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("button", { name: "Memory Galaxy" }).click();
  const galaxy = page.locator(".memory-galaxy-page");
  await expect(galaxy.getByRole("heading", { name: "Memory Galaxy" })).toBeVisible();
  await expect(galaxy.getByRole("img", { name: /Interactive 3D Memory Galaxy/ })).toBeVisible();
  await expect(page.getByRole("button", { name: "Memory Galaxy", exact: true })).toHaveClass(/active/);
  await expect(galaxy.locator(".galaxy-node")).toHaveCount(8);
  await expect(galaxy.locator(".galaxy-edge.reference")).toHaveCount(1);
  await expect(galaxy.getByRole("button", { name: "Center galaxy" })).toBeVisible();

  await galaxy.getByRole("button", { name: "Browse memory notes" }).click();
  await galaxy.locator(".memory-galaxy-notes").getByRole("button", { name: /editor/ }).click();
  const inspector = galaxy.getByRole("complementary", { name: "Selected memory details" });
  await expect(inspector).toHaveClass(/open/);
  await expect(inspector.getByText("shared/preferences/editor.md", { exact: true })).toBeVisible();
  await expect(inspector.getByText(/strict TypeScript/)).toBeVisible();

  await galaxy.getByRole("textbox", { name: "Search Memory Galaxy" }).fill("architecture");
  await expect(galaxy.locator(".galaxy-node.muted")).not.toHaveCount(0);
  await galaxy.getByRole("button", { name: "Galaxy display settings" }).click();
  await galaxy.getByText("Note links", { exact: true }).click();
  await expect(galaxy.locator(".galaxy-edge.reference")).toHaveCount(0);
  await testInfo.attach("memory-galaxy-desktop.png", { body: await galaxy.screenshot(), contentType: "image/png" });

  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);
  const layout = await galaxy.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(layout.width).toBeLessThanOrEqual(layout.clientWidth + 1);
  expect(layout.height).toBeGreaterThan(500);
  expect((await galaxy.getByRole("textbox", { name: "Search Memory Galaxy" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  expect((await galaxy.getByRole("button", { name: "Zoom in" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  await testInfo.attach("memory-galaxy-phone.png", { body: await galaxy.screenshot(), contentType: "image/png" });
});

test("keeps the terminal prompt, focus edge, and access policy controls precise", async ({ page }, testInfo: TestInfo) => {
  for (const viewport of [{ width: 393, height: 560 }, { width: 1440, height: 900 }]) {
    await page.setViewportSize(viewport);
    if (viewport.width <= 1024) await closeMobileDrawerIfOpen(page);

    const textarea = page.getByRole("textbox", { name: "Message Fusion" });
    await textarea.focus();
    await textarea.fill("First character remains visible");
    await expect(page.getByRole("button", { name: "Send message" })).toHaveCount(1);
    await expect(page.locator(".composer-actions .composer-execution")).toHaveCount(1);
    await expect(page.getByTitle("Voice input")).toHaveCount(0);
    await expect(page.getByTitle("Start voice input")).toHaveCount(0);

    const geometry = await page.evaluate(() => {
      const box = document.querySelector<HTMLElement>(".composer-box");
      const row = document.querySelector<HTMLElement>(".composer-input-row");
      const prompt = document.querySelector<HTMLElement>(".composer-terminal-prompt");
      const input = document.querySelector<HTMLTextAreaElement>(".composer textarea");
      if (!box || !row || !prompt || !input) throw new Error("Composer geometry is incomplete");
      const boxStyle = getComputedStyle(box);
      const inputStyle = getComputedStyle(input);
      const promptRect = prompt.getBoundingClientRect();
      const inputRect = input.getBoundingClientRect();
      return {
        promptRight: promptRect.right,
        inputLeft: inputRect.left,
        boxOutline: boxStyle.outlineStyle,
        boxShadow: boxStyle.boxShadow,
        inputOutline: inputStyle.outlineStyle,
        inputShadow: inputStyle.boxShadow,
        columns: getComputedStyle(row).gridTemplateColumns,
      };
    });

    expect(geometry.promptRight).toBeLessThanOrEqual(geometry.inputLeft + 0.5);
    expect(geometry.columns).toMatch(/^38px /);
    expect(geometry.boxShadow).toContain("rgb");
    expect(geometry.inputOutline).toBe("none");
    expect(geometry.inputShadow).toBe("none");

    if (viewport.width === 393) {
      await testInfo.attach("focused-composer-phone.png", {
        body: await page.screenshot(),
        contentType: "image/png",
      });
    }
  }

  await page.setViewportSize({ width: 393, height: 852 });
  const accessTrigger = page.locator(".approval-mode");
  await expect(accessTrigger).toHaveAttribute("aria-expanded", "false");
  await accessTrigger.click();
  const menu = page.getByRole("menu", { name: "Agent access level" });
  await expect(menu).toBeVisible();
  await expect(menu.getByRole("menuitemradio")).toHaveCount(3);
  await expect(menu.getByRole("menuitemradio", { name: /Ask for Approval/ })).toHaveAttribute("aria-checked", "true");
  await menu.getByRole("menuitemradio", { name: /Approve for Me/ }).click();
  await expect(accessTrigger).toHaveAttribute("title", "Agent access: Approve for Me");
  await accessTrigger.click();
  await menu.getByRole("menuitemradio", { name: /Full Access/ }).click();
  await expect(accessTrigger).toHaveAttribute("title", "Agent access: Full Access");
  await expect(page.locator(".system-pulse")).toHaveCount(0);
});

test("keeps the mobile drawer dismissible inside synthetic safe areas", async ({ page }) => {
  await page.setViewportSize({ width: 393, height: 852 });
  await page.locator("html").evaluate((element) => {
    element.style.setProperty("--safe-top", "59px");
    element.style.setProperty("--safe-right", "0px");
    element.style.setProperty("--safe-bottom", "34px");
    element.style.setProperty("--safe-left", "0px");
  });

  const drawer = page.locator(".app-sidebar");
  const close = page.locator("button.sidebar-close");
  await closeMobileDrawerIfOpen(page);

  await page.locator('.window-nav button[title="Toggle navigation"]').click();
  await expect(drawer).toBeVisible();
  await expect(close).toBeVisible();

  const drawerBox = await drawer.boundingBox();
  const closeBox = await close.boundingBox();
  expect(drawerBox).not.toBeNull();
  expect(closeBox).not.toBeNull();
  expect(drawerBox?.height).toBe(852);
  expect(closeBox?.width).toBeGreaterThanOrEqual(44);
  expect(closeBox?.height).toBeGreaterThanOrEqual(44);

  await close.click();
  await expect(drawer).not.toBeInViewport();
});

test("keeps viewport metadata and mobile settings inside the device contract", async ({ page }) => {
  await page.setViewportSize({ width: 393, height: 560 });
  await closeMobileDrawerIfOpen(page);
  const viewport = page.locator('meta[name="viewport"]');
  await expect(viewport).toHaveAttribute("content", /viewport-fit=cover/);
  await expect(viewport).toHaveAttribute("content", /interactive-widget=resizes-content/);

  await page.locator('.window-controls button[title="Open Settings"]').click();
  const settings = page.locator("dialog.mac-settings-frame");
  await expect(settings).toBeVisible();
  const box = await settings.boundingBox();
  expect(box).not.toBeNull();
  expect(box?.y).toBe(0);
  expect(box?.height).toBe(560);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(394);
  expect(await page.evaluate(() => document.documentElement.scrollHeight)).toBeLessThanOrEqual(561);

  await settings.getByRole("button", { name: "General", exact: true }).click();
  const policySection = page.locator('[aria-labelledby="agent-policy-title"]');
  await expect(policySection).toBeVisible();
  await expect(policySection.getByText("File edits", { exact: true })).toBeVisible();
  await expect(policySection.getByText("Verification", { exact: true })).toBeVisible();
  await expect(policySection.getByText("Agent commands", { exact: true })).toBeVisible();
  for (const button of await policySection.locator('button[role="radio"]').all()) {
    const buttonBox = await button.boundingBox();
    expect(buttonBox?.height).toBeGreaterThanOrEqual(40);
  }
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(394);
});

test("keeps settings sections available while the General page scrolls", async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 480 });
  await page.locator('.window-controls button[title="Open Settings"]').click();

  const settings = page.locator("dialog.mac-settings-frame");
  const body = page.locator(".settings-hub-body");
  const status = settings.getByRole("button", { name: "Status", exact: true });
  await expect(settings).toBeVisible();
  await expect(status).toBeInViewport();

  await body.evaluate((element) => element.scrollTo({ top: element.scrollHeight }));
  await expect(status).toBeInViewport();

  const bounds = await settings.boundingBox();
  const scrollState = await body.evaluate((element) => ({
    clientHeight: element.clientHeight,
    scrollHeight: element.scrollHeight,
    scrollTop: element.scrollTop,
  }));
  expect(bounds).not.toBeNull();
  expect(scrollState.scrollHeight).toBeGreaterThan(scrollState.clientHeight);
  expect(scrollState.scrollTop).toBeGreaterThanOrEqual(scrollState.scrollHeight - scrollState.clientHeight - 2);
  expect(bounds!.y + bounds!.height).toBeLessThanOrEqual(480);
});

test("routes and dismisses the leaf-owned Settings stack without disturbing the workspace", async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 720 });
  await page.locator('.window-controls button[title="Open Settings"]').click();

  const hub = page.getByRole("dialog", { name: "Settings", exact: true });
  await hub.getByRole("button", { name: "Models", exact: true }).click();

  const provider = page.getByRole("dialog", { name: "Provider settings" });
  await expect(provider).toBeVisible();
  await expect(hub).not.toBeVisible();
  await provider.getByRole("button", { name: "Account", exact: true }).click();
  const account = page.getByRole("dialog", { name: "Account", exact: true });
  await expect(account.getByRole("navigation", { name: "Settings section" })).toBeVisible();
  await expect(account.getByRole("button", { name: "Account", exact: true })).toBeFocused();
  await expect(account.getByRole("button", { name: "Edit profile" })).toBeVisible();
  await account.getByRole("button", { name: "Models", exact: true }).click();
  await expect(provider).toBeVisible();

  await page.keyboard.press("Escape");
  await expect(provider).not.toBeVisible();
  await expect(page.locator(".fusion-shell")).toBeVisible();

  await page.locator('.window-controls button[title="Open Settings"]').click();
  await expect(page.getByRole("dialog", { name: "Settings", exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Close settings" }).click();
  await expect(page.getByRole("dialog", { name: "Settings", exact: true })).not.toBeVisible();
});

test("creates identity skills and enables them per workspace", async ({ page }, testInfo: TestInfo) => {
  type MockSkill = {
    id: string;
    name: string;
    description: string;
    instructions: string;
    enabledWorkspaceKeys: string[];
    createdAt: string;
    updatedAt: string;
    enabled: boolean;
  };
  const skills: MockSkill[] = [];
  const mutations: string[] = [];
  await page.route("**/api/skills**", async (route) => {
    const request = route.request();
    const method = request.method();
    const url = new URL(request.url());
    const workspaceKey = url.searchParams.get("workspaceKey") ?? "browser-browser";
    if (method === "GET") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ skills: skills.map((skill) => ({ ...skill, enabled: skill.enabledWorkspaceKeys.includes(workspaceKey) })) }) });
      return;
    }
    const body = request.postDataJSON() as { id?: string; name?: string; description?: string; instructions?: string; workspaceKey?: string; enabled?: boolean };
    mutations.push(method);
    if (method === "POST") {
      const now = new Date().toISOString();
      const skill: MockSkill = {
        id: "11111111-1111-4111-8111-111111111111",
        name: body.name ?? "skill",
        description: body.description ?? "",
        instructions: body.instructions ?? "",
        enabledWorkspaceKeys: body.enabled && body.workspaceKey ? [body.workspaceKey] : [],
        createdAt: now,
        updatedAt: now,
        enabled: Boolean(body.enabled),
      };
      skills.push(skill);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ skill }) });
      return;
    }
    if (method === "PATCH") {
      const skill = skills.find((entry) => entry.id === body.id);
      if (!skill) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: "Skill not found." }) });
      Object.assign(skill, { name: body.name, description: body.description, instructions: body.instructions, enabled: body.enabled });
      if (body.workspaceKey && body.enabled) skill.enabledWorkspaceKeys = [...new Set([...skill.enabledWorkspaceKeys, body.workspaceKey])];
      if (body.workspaceKey && body.enabled === false) skill.enabledWorkspaceKeys = skill.enabledWorkspaceKeys.filter((key) => key !== body.workspaceKey);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ skill }) });
      return;
    }
    if (method === "DELETE") {
      const index = skills.findIndex((entry) => entry.id === body.id);
      if (index < 0) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: "Skill not found." }) });
      skills.splice(index, 1);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ deleted: true }) });
      return;
    }
    await route.fulfill({ status: 405, contentType: "application/json", body: JSON.stringify({ error: "Unsupported mutation." }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator('.window-controls button[title="Open Settings"]').click();
  const settings = page.locator("dialog.mac-settings-frame");
  await settings.getByRole("button", { name: "Skills", exact: true }).click();

  const dialog = page.getByRole("dialog", { name: "Agent skills" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByText("Owned by your Fusion identity")).toBeVisible();
  await expect(dialog.getByText("No skills yet", { exact: true })).toBeVisible();
  await dialog.getByLabel("Skill ID").fill("release-checklist");
  await dialog.getByLabel("When to use it").fill("Use when preparing a production release.");
  await dialog.getByLabel("Instructions").fill("## Release checklist\n\n1. Run focused checks.\n2. Report unresolved risk.");
  await expect(dialog.getByRole("button", { name: "Create skill" })).toBeEnabled();
  await dialog.getByRole("button", { name: "Create skill" }).click();
  await expect(dialog.getByText("Skill created and enabled for this workspace.")).toBeVisible();
  await expect(dialog.getByRole("button", { name: /release-checklist/ })).toContainText("Enabled");
  expect(mutations).toEqual(["POST"]);

  await dialog.getByRole("button", { name: "Close settings" }).click();
  await page.locator('.window-controls button[title="Open Settings"]').click();
  await page.locator("dialog.mac-settings-frame").getByRole("button", { name: "Skills", exact: true }).click();
  await expect(page.getByRole("dialog", { name: "Agent skills" }).getByLabel("Skill ID")).toHaveValue("release-checklist");

  await page.setViewportSize({ width: 393, height: 852 });
  const mobileDialog = page.getByRole("dialog", { name: "Agent skills" });
  const geometry = await mobileDialog.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBe(852);
  expect(await mobileDialog.getByLabel("Skill ID").evaluate((element) => getComputedStyle(element).fontSize)).toBe("16px");
  expect((await mobileDialog.getByRole("button", { name: "Save skill" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  await testInfo.attach("agent-skills-phone.png", { body: await page.screenshot(), contentType: "image/png" });

  await page.setViewportSize({ width: 1440, height: 900 });
  await mobileDialog.getByRole("switch").click();
  await expect(mobileDialog.getByRole("switch")).toHaveAttribute("aria-checked", "false");
  await mobileDialog.getByRole("button", { name: "Save skill" }).click();
  await expect(mobileDialog.getByText("Skill saved.", { exact: true })).toBeVisible();
  await expect(mobileDialog.getByRole("button", { name: /release-checklist/ })).toContainText("Off");
  await mobileDialog.getByRole("button", { name: "Delete skill" }).click();
  await expect(mobileDialog.getByText("Delete this skill permanently?", { exact: true })).toBeVisible();
  await mobileDialog.getByRole("button", { name: "Delete", exact: true }).click();
  await expect(mobileDialog.getByText("Skill deleted.", { exact: true })).toBeVisible();
  await expect(mobileDialog.getByText("No skills yet", { exact: true })).toBeVisible();
  expect(mutations).toEqual(["POST", "PATCH", "DELETE"]);
});

test("builds reusable Mastra workflows and loads a reviewed runbook into the composer", async ({ page }, testInfo: TestInfo) => {
  type MockWorkflow = {
    id: string;
    name: string;
    description: string;
    steps: Array<{ id: string; title: string; instructions: string }>;
    enabledWorkspaceKeys: string[];
    createdAt: string;
    updatedAt: string;
    enabled: boolean;
  };
  const workflows: MockWorkflow[] = [];
  const mutations: string[] = [];
  let compiledObjective = "";
  await page.route("**/api/workflows**", async (route) => {
    const request = route.request();
    const method = request.method();
    const url = new URL(request.url());
    const body = method === "GET" ? null : request.postDataJSON() as {
      id?: string;
      name?: string;
      description?: string;
      steps?: MockWorkflow["steps"];
      workspaceKey?: string;
      workspaceLabel?: string;
      objective?: string;
      enabled?: boolean;
    };
    if (url.pathname.endsWith("/compile")) {
      compiledObjective = body?.objective ?? "";
      const workflow = workflows.find((entry) => entry.id === body?.id);
      await route.fulfill({
        contentType: "application/json",
        body: JSON.stringify({
          workflowRunId: "runbook-test-run",
          compiled: {
            prompt: `Run the reusable Fusion workflow \`${workflow?.name}\`.\n\nCurrent objective:\n${compiledObjective}\n\n## Step 1: ${workflow?.steps[0]?.title}\n${workflow?.steps[0]?.instructions}\n\n## Step 2: ${workflow?.steps[1]?.title}\n${workflow?.steps[1]?.instructions}`,
            stepCount: workflow?.steps.length ?? 0,
          },
        }),
      });
      return;
    }
    const workspaceKey = url.searchParams.get("workspaceKey") ?? "browser-browser";
    if (method === "GET") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ workflows: workflows.map((workflow) => ({ ...workflow, enabled: workflow.enabledWorkspaceKeys.includes(workspaceKey) })) }) });
      return;
    }
    mutations.push(method);
    if (method === "POST") {
      const now = new Date().toISOString();
      const workflow: MockWorkflow = {
        id: "22222222-2222-4222-8222-222222222222",
        name: body?.name ?? "workflow",
        description: body?.description ?? "",
        steps: body?.steps ?? [],
        enabledWorkspaceKeys: body?.enabled && body.workspaceKey ? [body.workspaceKey] : [],
        createdAt: now,
        updatedAt: now,
        enabled: Boolean(body?.enabled),
      };
      workflows.push(workflow);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ workflow }) });
      return;
    }
    if (method === "PATCH") {
      const workflow = workflows.find((entry) => entry.id === body?.id);
      if (!workflow) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: "Workflow not found." }) });
      Object.assign(workflow, { name: body?.name, description: body?.description, steps: body?.steps, enabled: body?.enabled });
      if (body?.workspaceKey && body.enabled) workflow.enabledWorkspaceKeys = [...new Set([...workflow.enabledWorkspaceKeys, body.workspaceKey])];
      if (body?.workspaceKey && body.enabled === false) workflow.enabledWorkspaceKeys = workflow.enabledWorkspaceKeys.filter((key) => key !== body.workspaceKey);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ workflow }) });
      return;
    }
    if (method === "DELETE") {
      const index = workflows.findIndex((entry) => entry.id === body?.id);
      workflows.splice(index, 1);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ deleted: true }) });
      return;
    }
    await route.fulfill({ status: 405, contentType: "application/json", body: JSON.stringify({ error: "Unsupported mutation." }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator('.window-controls button[title="Open Settings"]').click();
  const settings = page.locator("dialog.mac-settings-frame");
  await settings.getByRole("button", { name: "Workflows", exact: true }).click();

  const dialog = page.getByRole("dialog", { name: "Agent workflows" });
  await expect(dialog.getByText("Plan once, review before execution")).toBeVisible();
  await expect(dialog.getByText("No workflows yet", { exact: true })).toBeVisible();
  await dialog.getByLabel("Workflow ID").fill("release-readiness");
  await dialog.getByLabel("Purpose").fill("Prepare a release and return evidence for every gate.");
  await dialog.locator('.workflow-step').first().getByLabel("Title").fill("Inspect");
  await dialog.locator('.workflow-step').first().getByLabel("Instructions").fill("Read the relevant files and summarize the current behavior.");
  await dialog.getByRole("button", { name: "Add step" }).click();
  await dialog.locator('.workflow-step').nth(1).getByLabel("Title").fill("Verify");
  await dialog.locator('.workflow-step').nth(1).getByLabel("Instructions").fill("Run focused checks and preserve the evidence.");
  await dialog.getByRole("button", { name: "Create workflow" }).click();
  await expect(dialog.getByText("Workflow created and enabled for this workspace.")).toBeVisible();
  await expect(dialog.getByRole("button", { name: /release-readiness/ })).toContainText("2 steps");
  expect(mutations).toEqual(["POST"]);

  await dialog.getByLabel("Current objective (optional)").fill("Prepare version 1.0.");
  await dialog.getByRole("button", { name: "Load into composer" }).click();
  await expect(dialog).not.toBeVisible();
  await expect(page.getByLabel("Message Fusion")).toHaveValue(/Run the reusable Fusion workflow `release-readiness`/);
  await expect(page.getByLabel("Message Fusion")).toHaveValue(/Step 2: Verify/);
  expect(compiledObjective).toBe("Prepare version 1.0.");

  await page.locator('.window-controls button[title="Open Settings"]').click();
  await page.locator("dialog.mac-settings-frame").getByRole("button", { name: "Workflows", exact: true }).click();
  const mobileDialog = page.getByRole("dialog", { name: "Agent workflows" });
  await page.setViewportSize({ width: 393, height: 852 });
  const geometry = await mobileDialog.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBe(852);
  expect(await mobileDialog.getByLabel("Workflow ID").evaluate((element) => getComputedStyle(element).fontSize)).toBe("16px");
  expect((await mobileDialog.getByRole("button", { name: "Save workflow" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  await page.waitForTimeout(250);
  await testInfo.attach("agent-workflows-phone.png", { body: await page.screenshot(), contentType: "image/png" });
});

test("connects identity-owned MCP servers with an explicit workspace tool allowlist", async ({ page }, testInfo: TestInfo) => {
  type MockMcpServer = {
    id: string;
    name: string;
    description: string;
    url: string;
    authType: "none" | "bearer" | "header";
    headerName?: string;
    allowedToolNames: string[];
    enabledWorkspaceKeys: string[];
    hasCredential: boolean;
    createdAt: string;
    updatedAt: string;
    enabled: boolean;
  };
  const servers: MockMcpServer[] = [];
  const mutations: string[] = [];
  let discoveryRequests = 0;
  await page.route("**/api/mcp-servers**", async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const method = request.method();
    const body = method === "GET" ? null : request.postDataJSON() as {
      id?: string;
      name?: string;
      description?: string;
      url?: string;
      authType?: MockMcpServer["authType"];
      credential?: string;
      headerName?: string;
      allowedToolNames?: string[];
      workspaceKey?: string;
      enabled?: boolean;
    };
    if (url.pathname.endsWith("/discover")) {
      discoveryRequests += 1;
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ tools: [
        { name: "read_issue", description: "Read one issue without changing it.", readOnly: true, destructive: false },
        { name: "create_issue", description: "Create an issue in the connected tracker.", readOnly: false, destructive: true },
      ] }) });
      return;
    }
    const workspaceKey = url.searchParams.get("workspaceKey") ?? "browser-browser";
    if (method === "GET") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ servers: servers.map((server) => ({ ...server, enabled: server.enabledWorkspaceKeys.includes(workspaceKey) })) }) });
      return;
    }
    mutations.push(method);
    if (method === "POST") {
      const now = new Date().toISOString();
      const server: MockMcpServer = {
        id: "33333333-3333-4333-8333-333333333333",
        name: body?.name ?? "mcp-server",
        description: body?.description ?? "",
        url: body?.url ?? "https://tools.example.test/mcp",
        authType: body?.authType ?? "none",
        headerName: body?.headerName,
        allowedToolNames: body?.allowedToolNames ?? [],
        enabledWorkspaceKeys: body?.enabled && body.workspaceKey ? [body.workspaceKey] : [],
        hasCredential: Boolean(body?.credential),
        createdAt: now,
        updatedAt: now,
        enabled: Boolean(body?.enabled),
      };
      servers.push(server);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ server }) });
      return;
    }
    if (method === "PATCH") {
      const server = servers.find((entry) => entry.id === body?.id);
      if (!server) return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: "MCP server not found." }) });
      Object.assign(server, {
        name: body?.name,
        description: body?.description,
        url: body?.url,
        authType: body?.authType,
        headerName: body?.headerName,
        allowedToolNames: body?.allowedToolNames,
        hasCredential: server.hasCredential || Boolean(body?.credential),
        enabled: body?.enabled,
      });
      if (body?.workspaceKey && body.enabled) server.enabledWorkspaceKeys = [...new Set([...server.enabledWorkspaceKeys, body.workspaceKey])];
      if (body?.workspaceKey && body.enabled === false) server.enabledWorkspaceKeys = server.enabledWorkspaceKeys.filter((key) => key !== body.workspaceKey);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ server }) });
      return;
    }
    if (method === "DELETE") {
      const index = servers.findIndex((entry) => entry.id === body?.id);
      servers.splice(index, 1);
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ deleted: true }) });
      return;
    }
    await route.fulfill({ status: 405, contentType: "application/json", body: JSON.stringify({ error: "Unsupported mutation." }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator('.window-controls button[title="Open Settings"]').click();
  const settings = page.locator("dialog.mac-settings-frame");
  await settings.getByRole("button", { name: "MCP", exact: true }).click();

  const dialog = page.getByRole("dialog", { name: "MCP servers" });
  await expect(dialog.getByText("Explicit access, every time")).toBeVisible();
  await expect(dialog.getByText("No remote tools yet", { exact: true })).toBeVisible();
  await dialog.getByLabel("Server ID").fill("project-tools");
  await dialog.getByLabel("Streamable HTTP or SSE endpoint").fill("https://tools.example.test/mcp");
  await dialog.getByLabel("Authentication").selectOption("bearer");
  await dialog.locator("#mcp-credential").fill("browser-only-secret");
  await dialog.getByRole("button", { name: "Test & discover" }).click();
  await expect(dialog.getByText("2 tools discovered. Select only the tools this workspace needs.")).toBeVisible();
  await expect(dialog.getByText("Read-only", { exact: true })).toBeVisible();
  await expect(dialog.getByText("Destructive", { exact: true })).toBeVisible();
  await dialog.getByText("read_issue", { exact: true }).click();
  await expect(dialog.getByRole("button", { name: "Create server" })).toBeEnabled();
  await dialog.getByRole("button", { name: "Create server" }).click();
  await expect(dialog.getByText("MCP server created for this Fusion identity.")).toBeVisible();
  await expect(dialog.getByRole("button", { name: /project-tools/ })).toContainText("1 selected tools");
  expect(discoveryRequests).toBe(1);
  expect(mutations).toEqual(["POST"]);

  await dialog.getByRole("button", { name: "Close settings" }).click();
  await page.locator('.window-controls button[title="Open Settings"]').click();
  await page.locator("dialog.mac-settings-frame").getByRole("button", { name: "MCP", exact: true }).click();
  await expect(page.getByRole("dialog", { name: "MCP servers" }).locator("#mcp-credential")).toHaveAttribute("placeholder", "Saved — enter only to replace");

  await page.setViewportSize({ width: 393, height: 852 });
  const mobileDialog = page.getByRole("dialog", { name: "MCP servers" });
  const geometry = await mobileDialog.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBe(852);
  expect(await mobileDialog.getByLabel("Server ID").evaluate((element) => getComputedStyle(element).fontSize)).toBe("16px");
  expect((await mobileDialog.getByRole("button", { name: "Save server" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  await testInfo.attach("mcp-servers-phone.png", { body: await page.screenshot(), contentType: "image/png" });

  await page.setViewportSize({ width: 1440, height: 900 });
  await mobileDialog.getByRole("switch").click();
  await mobileDialog.getByRole("button", { name: "Save server" }).click();
  await expect(mobileDialog.getByRole("button", { name: /project-tools/ })).toContainText("Off");
  await mobileDialog.getByRole("button", { name: "Delete server" }).click();
  await expect(mobileDialog.getByText("Delete this server and its credential permanently?", { exact: true })).toBeVisible();
  await mobileDialog.getByRole("button", { name: "Delete", exact: true }).click();
  await expect(mobileDialog.getByText("No remote tools yet", { exact: true })).toBeVisible();
  expect(mutations).toEqual(["POST", "PATCH", "DELETE"]);
});

test("browses every named Memory Vault scope from the sidebar and opens the full editor", async ({ page }, testInfo: TestInfo) => {
  let configuredDefaultFolder = "workspaces/browser-browser";
  const directories = ["shared/empty", "shared/preferences", "workspaces/server-ssh-example-compute-5/decisions"];
  let restoreRequests = 0;
  let editorDocumentContent = "# Preferences\nUse strict TypeScript. See [[architecture]].";
  await page.route("**/api/memory-vault?**", async (route) => {
    const url = new URL(route.request().url());
    if (url.searchParams.has("path")) {
      const requestedPath = url.searchParams.get("path") ?? "shared/preferences/editor.md";
      if (url.searchParams.get("view") === "history") {
        const revisionId = url.searchParams.get("revisionId");
        await route.fulfill({ contentType: "application/json", body: JSON.stringify(revisionId ? {
          revision: { id: revisionId, path: requestedPath, content: "# Preferences\nUse TypeScript with restored history.", size: 48, createdAt: Date.now() - 60_000, reason: "overwrite", hash: "c".repeat(64) },
        } : {
          history: [{ id: `1723500000000-${"c".repeat(8)}-${"c".repeat(4)}-${"c".repeat(4)}-${"c".repeat(4)}-${"c".repeat(12)}`, path: requestedPath, size: 48, createdAt: Date.now() - 60_000, reason: "overwrite", hash: "c".repeat(64) }],
        }) });
        return;
      }
      const isArchitecture = requestedPath.endsWith("architecture.md");
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({
        document: { path: requestedPath, content: isArchitecture ? "# Architecture\nReferenced by editor preferences." : editorDocumentContent, size: 52, updatedAt: Date.now(), hash: isArchitecture ? "b".repeat(64) : "a".repeat(64) },
        provenance: {
          path: requestedPath,
          incoming: isArchitecture ? [{ path: "shared/preferences/editor.md", label: "editor", excerpt: "Use strict TypeScript." }] : [],
          outgoing: isArchitecture ? [] : [{ path: "workspaces/server-ssh-example-compute-5/decisions/architecture.md", label: "architecture", workspaceKey: "server-ssh-example-compute-5", excerpt: "Referenced by editor preferences." }],
          parsedDocuments: 2,
          truncated: false,
        },
      }) });
      return;
    }
    const workspaceKey = url.searchParams.get("workspaceKey") ?? "browser-browser";
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ workspaceKey, defaultWriteFolder: configuredDefaultFolder, inventory: [{ path: "shared/preferences/editor.md", size: 37, updatedAt: Date.now(), hash: "a".repeat(64) }, { path: "workspaces/server-ssh-example-compute-5/decisions/architecture.md", size: 28, updatedAt: Date.now(), hash: "b".repeat(64) }], directories, loaded: [], truncated: false, config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: configuredDefaultFolder }, workspaces: [{ key: "browser-browser", label: "Browser workspace", kind: "browser", connected: true, memoryCount: 0 }, { key: "server-mounted", label: "Storage mount", kind: "mounted", connected: true, memoryCount: 0 }, { key: "server-ssh-example-compute-5", label: "example-compute-5 development", kind: "ssh", connected: true, memoryCount: 1 }] }) });
  });
  await page.route("**/api/memory-vault", async (route) => {
    const body = route.request().postDataJSON() as { action?: string; path?: string; config?: { selectedPaths?: string[]; defaultWriteFolder?: string } };
    if (body.action === "configure" && body.config?.defaultWriteFolder) configuredDefaultFolder = body.config.defaultWriteFolder;
    if (body.action === "deleteDirectory") {
      expect(body.path).toBe("shared/empty");
      directories.splice(directories.indexOf("shared/empty"), 1);
    }
    if (body.action === "restore") {
      restoreRequests += 1;
      editorDocumentContent = "# Preferences\nUse TypeScript with restored history.";
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(body.action === "configure" ? { config: { version: 1, includeShared: true, selectedPaths: body.config?.selectedPaths ?? [], defaultWriteFolder: body.config?.defaultWriteFolder } } : body.action === "deleteDirectory" ? { directory: { deleted: true, path: body.path } } : body.action === "restore" ? { document: { path: body.path, content: "# Preferences\nUse TypeScript with restored history.", size: 48, updatedAt: Date.now(), hash: "d".repeat(64) } } : {}) });
  });
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("tab", { name: "Memory" }).click();
  const sidebar = page.getByRole("tabpanel", { name: "Memory Vault" });
  const sidebarTree = sidebar.getByRole("tree", { name: "Memory folders" });
  await expect(sidebarTree).toBeVisible();
  await expect(sidebarTree.locator(".sidebar-memory-tree-row > span:last-child").filter({ hasText: /^Browser workspace$/ })).toBeVisible();
  await expect(sidebarTree.locator(".sidebar-memory-tree-row > span:last-child").filter({ hasText: /^Storage mount$/ })).toBeVisible();
  await expect(sidebarTree.locator(".sidebar-memory-tree-row > span:last-child").filter({ hasText: /^example-compute-5 development$/ })).toBeVisible();
  await expect(sidebar.locator(".sidebar-memory-group")).toHaveCount(0);
  const composerMemory = page.locator('[data-action="select-agent-memory-folder"]');
  await expect(composerMemory).toBeVisible();
  await composerMemory.click();
  const memoryFolderMenu = page.getByRole("menu", { name: "Default agent memory folder for Browser workspace" });
  const sharedMemoryRoot = memoryFolderMenu.getByRole("menuitemradio", { name: /Shared/ }).first();
  await expect(sharedMemoryRoot).toBeVisible();
  await sharedMemoryRoot.click();
  await expect(composerMemory).toContainText("Shared");
  await sidebar.getByRole("button", { name: "Open Memory Vault editor" }).click();
  const vault = page.locator(".main-stage .memory-vault-pane");
  await expect(vault).toBeVisible();
  const tree = page.locator(".app-sidebar").getByRole("tree", { name: "Memory Vault folders" });
  await expect(vault).not.toHaveAttribute("role", "dialog");
  await expect(tree).toBeVisible();
  await expect(tree.locator(".memory-tree-folder-row strong").filter({ hasText: /^Shared$/ })).toBeVisible();
  await expect(tree.locator(".memory-tree-folder-row strong").filter({ hasText: /^example-compute-5 development$/ })).toBeVisible();
  await expect(tree.locator(".memory-tree-folder-row strong").filter({ hasText: /^preferences$/ })).toBeVisible();
  await expect(tree.locator(".memory-tree-folder-row").first()).toHaveCSS("border-top-width", "0px");
  await expect(tree.locator(".memory-tree-empty").first()).toHaveCSS("background-color", "rgba(0, 0, 0, 0)");
  await tree.locator(".memory-tree-file-open").filter({ hasText: "editor.md" }).click();
  await expect(vault.getByRole("textbox", { name: "Memory note content" })).toContainText("strict TypeScript");
  const connectedMemories = vault.locator(".memory-note-provenance");
  await expect(connectedMemories.getByText("Connected memories")).toBeVisible();
  await expect(connectedMemories.getByText("References")).toBeVisible();
  await expect(connectedMemories.getByRole("button", { name: /architecture/ })).toBeVisible();
  await expect(vault.getByRole("button", { name: "Copy citation" })).toBeVisible();
  await connectedMemories.getByRole("button", { name: /architecture/ }).click();
  await expect(vault.getByText("workspaces/server-ssh-example-compute-5/decisions/architecture.md", { exact: true })).toBeVisible();
  await expect(connectedMemories.getByText("Backlinks")).toBeVisible();
  await expect(connectedMemories.getByRole("button", { name: /editor/ })).toBeVisible();
  await connectedMemories.getByRole("button", { name: /editor/ }).click();
  const versionHistory = vault.locator(".memory-note-history");
  await versionHistory.locator("summary").click();
  await expect(versionHistory.getByRole("listitem").first()).toBeVisible();
  await versionHistory.getByRole("listitem").click();
  await expect(versionHistory.getByText("Use TypeScript with restored history.")).toBeVisible();
  await testInfo.attach("memory-history-desktop.png", { body: await vault.screenshot(), contentType: "image/png" });
  const restoreVersion = versionHistory.getByRole("button", { name: "Restore this version" });
  await restoreVersion.click();
  expect(restoreRequests).toBe(0);
  await expect(versionHistory.getByRole("button", { name: "Confirm restore" })).toBeVisible();
  await versionHistory.getByRole("button", { name: "Confirm restore" }).click();
  expect(restoreRequests).toBe(1);
  await expect(vault.getByText("Memory version restored.", { exact: false })).toBeVisible();
  await testInfo.attach("memory-provenance-desktop.png", { body: await vault.screenshot(), contentType: "image/png" });
  await page.setViewportSize({ width: 393, height: 852 });
  await expect(vault).toBeVisible();
  await expect(versionHistory.getByRole("listitem").first()).toBeVisible();
  await versionHistory.getByRole("listitem").first().click();
  await expect(versionHistory.locator(".memory-history-preview")).toBeVisible();
  const mobileRestoreBounds = await versionHistory.getByRole("button", { name: "Restore this version" }).boundingBox();
  expect(mobileRestoreBounds?.height).toBeGreaterThanOrEqual(44);
  const provenanceSummary = connectedMemories.locator("summary");
  const summaryBounds = await provenanceSummary.boundingBox();
  expect(summaryBounds?.height).toBeGreaterThanOrEqual(44);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(394);
  await testInfo.attach("memory-history-phone.png", { body: await page.screenshot(), contentType: "image/png" });
  await testInfo.attach("memory-provenance-phone.png", { body: await page.screenshot(), contentType: "image/png" });
  await vault.getByRole("button", { name: "Back to memory folders" }).click();
  await expect(tree).toBeInViewport();
  await tree.locator(".memory-tree-file-open").filter({ hasText: "editor.md" }).click();
  await expect(tree).not.toBeInViewport();
  await expect(vault.getByRole("textbox", { name: "Memory note content" })).toBeVisible();
  await page.setViewportSize({ width: 1440, height: 900 });
  await vault.getByRole("button", { name: "Back to memory folders" }).click();
  await expect(tree).toBeInViewport();
  await tree.getByRole("button", { name: "Pin Shared / preferences / editor.md for Browser workspace", exact: true }).click();
  await expect(tree.getByRole("button", { name: "Unpin Shared / preferences / editor.md for Browser workspace", exact: true })).toBeVisible();
  await vault.getByRole("button", { name: "New folder in Shared / preferences" }).click();
  await expect(vault.getByRole("textbox", { name: "Memory folder path" })).toHaveValue("shared/preferences/folder");
  await tree.locator(".memory-tree-folder-row strong").filter({ hasText: /^empty$/ }).click();
  await vault.getByRole("button", { name: "Delete empty folder" }).click();
  await expect(vault.getByRole("button", { name: "Confirm empty-folder delete" })).toBeVisible();
  await vault.getByRole("button", { name: "Confirm empty-folder delete" }).click();
  await expect(vault.getByText("Empty memory folder deleted.", { exact: false })).toBeVisible();
  await tree.locator(".memory-tree-file-open").filter({ hasText: "editor.md" }).click();
  await vault.getByRole("button", { name: "Delete" }).click();
  await vault.getByRole("button", { name: "Confirm delete" }).click();
  await expect(vault.getByText("Recover a deleted note")).toBeVisible();
  const deletedHistory = vault.locator(".memory-note-history");
  await deletedHistory.getByRole("listitem").click();
  await deletedHistory.getByRole("button", { name: "Recover this version" }).click();
  await expect(deletedHistory.getByRole("button", { name: "Confirm restore" })).toBeVisible();
  await deletedHistory.getByRole("button", { name: "Confirm restore" }).click();
  expect(restoreRequests).toBe(2);
  await expect(vault.getByRole("textbox", { name: "Memory note content" })).toContainText("restored history");
});

test("previews and applies a reviewed external Memory folder on desktop and phone", async ({ page }, testInfo: TestInfo) => {
  let appliedEntries = 0;
  const vaultPayload = {
    workspaceKey: "browser-browser",
    defaultWriteFolder: "workspaces/browser-browser",
    inventory: [],
    directories: [],
    loaded: [],
    truncated: false,
    config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: "workspaces/browser-browser" },
    workspaces: [{ key: "browser-browser", label: "Browser workspace", kind: "browser", connected: true, memoryCount: 0 }],
  };
  await page.route("**/api/memory-vault?**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(vaultPayload) });
  });
  await page.route("**/api/memory-vault/import", async (route) => {
    const body = route.request().postDataJSON() as { action: string; sourceLabel: string; destination: string; entries: Array<{ relativePath?: string; targetPath?: string }> };
    if (body.action === "previewImport") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({
        sourceLabel: body.sourceLabel,
        destination: body.destination,
        totalBytes: 75,
        counts: { create: 1, update: 1, unchanged: 0, rejected: 0 },
        items: [
          { relativePath: "00-PROJECT-MEMORY.md", targetPath: `${body.destination}/00-PROJECT-MEMORY.md`, status: "create", incomingHash: "a".repeat(64), incomingExcerpt: "# Project Memory", size: 24 },
          { relativePath: "05-AGENT-HANDOFF.md", targetPath: `${body.destination}/05-AGENT-HANDOFF.md`, status: "update", currentHash: "b".repeat(64), incomingHash: "c".repeat(64), currentExcerpt: "# Previous handoff", incomingExcerpt: "# Current handoff", size: 51 },
        ],
      }) });
      return;
    }
    appliedEntries = body.entries.length;
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({
      sourceLabel: body.sourceLabel,
      destination: body.destination,
      results: body.entries.map((entry) => ({ targetPath: entry.targetPath, status: entry.targetPath?.includes("05-") ? "updated" : "created", hash: "d".repeat(64) })),
    }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("tab", { name: "Memory" }).click();
  await page.getByRole("button", { name: "Open Memory Vault editor" }).click();
  const vault = page.locator(".main-stage .memory-vault-pane");
  await vault.getByRole("button", { name: "Import Markdown into Browser workspace" }).click();
  await expect(vault.getByRole("heading", { name: "Import Markdown" })).toBeVisible();
  const chooserPromise = page.waitForEvent("filechooser");
  await vault.getByRole("button", { name: "Choose Markdown files" }).click();
  const chooser = await chooserPromise;
  await chooser.setFiles([
    { name: "00-PROJECT-MEMORY.md", mimeType: "text/markdown", buffer: Buffer.from("# Project Memory") },
    { name: "05-AGENT-HANDOFF.md", mimeType: "text/markdown", buffer: Buffer.from("# Current handoff") },
  ]);
  await expect(vault.getByText("1 new", { exact: false })).toBeVisible();
  await expect(vault.getByText("1 changed", { exact: false })).toBeVisible();
  const updateRow = vault.locator(".memory-import-item.update");
  await expect(updateRow).toBeVisible();
  await expect(updateRow.getByText("# Previous handoff", { exact: true })).toBeVisible();
  await expect(updateRow.getByText("# Current handoff", { exact: true })).toBeVisible();
  await expect(vault.getByText("1 reviewed change selected", { exact: false })).toBeVisible();
  await updateRow.getByRole("button", { name: /Include 05-AGENT-HANDOFF/ }).click();
  await expect(vault.getByText("2 reviewed changes selected", { exact: false })).toBeVisible();
  await testInfo.attach("memory-import-review-desktop.png", { body: await vault.screenshot(), contentType: "image/png" });
  await vault.getByRole("button", { name: "Apply selected" }).click();
  await expect(vault.getByText("Import finished")).toBeVisible();
  expect(appliedEntries).toBe(2);

  await vault.getByRole("button", { name: "Import another folder" }).click();
  await page.setViewportSize({ width: 393, height: 852 });
  const mobileChoose = vault.getByRole("button", { name: "Choose Markdown files" });
  const mobileBack = vault.getByRole("button", { name: "Back to Memory Vault" });
  expect((await mobileChoose.boundingBox())?.height).toBeGreaterThanOrEqual(44);
  expect((await mobileBack.boundingBox())?.height).toBeGreaterThanOrEqual(44);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(394);
  await testInfo.attach("memory-import-phone.png", { body: await page.screenshot(), contentType: "image/png" });
});

test("reviews and downloads an identity-scoped Memory Vault export on desktop and phone", async ({ page }, testInfo: TestInfo) => {
  let exportRequest: { includeHistory?: boolean } | null = null;
  const vaultPayload = {
    workspaceKey: "browser-browser",
    defaultWriteFolder: "workspaces/browser-browser/project-memory",
    inventory: [{ path: "workspaces/browser-browser/project-memory/00-PROJECT-MEMORY.md", size: 42, updatedAt: Date.now(), hash: "a".repeat(64) }],
    directories: ["workspaces/browser-browser/project-memory"],
    loaded: [],
    truncated: false,
    config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: "workspaces/browser-browser/project-memory" },
    workspaces: [{ key: "browser-browser", label: "Browser workspace", kind: "browser", connected: true, memoryCount: 1 }],
  };
  await page.route("**/api/memory-vault?**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(vaultPayload) });
  });
  await page.route("**/api/memory-vault/export", async (route) => {
    exportRequest = route.request().postDataJSON() as { includeHistory?: boolean };
    await route.fulfill({
      status: 200,
      headers: { "Content-Type": "application/json", "Content-Disposition": "attachment; filename=\"fusion-memory-vault-2026-08-15.json\"" },
      body: JSON.stringify({ kind: "fusion.memory-vault", version: 1, documents: [], directories: [], workspaceConfigs: [], stats: { documents: 0, directories: 0, revisions: 0, bytes: 0 } }),
    });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("tab", { name: "Memory" }).click();
  await page.getByRole("button", { name: "Open Memory Vault editor" }).click();
  const vault = page.locator(".main-stage .memory-vault-pane");
  await vault.getByRole("button", { name: "Export Memory Vault" }).click();
  await expect(vault.getByRole("heading", { name: "Export Memory Vault" })).toBeVisible();
  await expect(vault.getByText("Credentials, provider keys", { exact: false })).toBeVisible();
  await vault.getByRole("checkbox", { name: /Include version history/ }).check();
  const downloadPromise = page.waitForEvent("download");
  await vault.getByRole("button", { name: "Download .json" }).click();
  const download = await downloadPromise;
  expect(download.suggestedFilename()).toBe("fusion-memory-vault-2026-08-15.json");
  expect(exportRequest).toEqual({ includeHistory: true });
  await expect(vault.getByText("Portable Memory Vault downloaded with version history.")).toBeVisible();
  await testInfo.attach("memory-export-desktop.png", { body: await vault.screenshot(), contentType: "image/png" });

  await page.setViewportSize({ width: 393, height: 852 });
  const geometry = await vault.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBeGreaterThan(600);
  expect(geometry.height).toBeLessThan(852);
  expect((await vault.getByRole("button", { name: "Download .json" }).boundingBox())?.height).toBeGreaterThanOrEqual(36);
  await testInfo.attach("memory-export-phone.png", { body: await page.screenshot(), contentType: "image/png" });
});

test("previews and restores a portable Memory Vault archive without silently replacing notes", async ({ page }, testInfo: TestInfo) => {
  interface ArchiveApplyRequest {
    action: string;
    workspaceMappings: Array<{ sourceWorkspaceKey: string; targetWorkspaceKey: string }>;
    selectedPaths?: string[];
    importWorkspaceConfigs?: boolean;
    importHistory?: boolean;
  }
  const applyRequests: ArchiveApplyRequest[] = [];
  const vaultPayload = {
    workspaceKey: "browser-browser",
    defaultWriteFolder: "workspaces/browser-browser/project-memory",
    inventory: [],
    directories: [],
    loaded: [],
    truncated: false,
    config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: "workspaces/browser-browser/project-memory" },
    workspaces: [
      { key: "browser-browser", label: "Browser workspace", kind: "browser", connected: true, memoryCount: 0 },
      { key: "server-example-compute-5", label: "example-compute-5", kind: "server", connected: false, memoryCount: 2 },
    ],
  };
  const archive = {
    kind: "fusion.memory-vault",
    version: 1,
    exportedAt: "2026-08-15T12:00:00.000Z",
    ownerScope: "workos-user",
    documents: [
      { path: "workspaces/source-project/new.md", content: "# New note", size: 10, hash: "a".repeat(64), updatedAt: 1 },
      { path: "workspaces/source-project/existing.md", content: "# Imported replacement", size: 22, hash: "b".repeat(64), updatedAt: 2 },
    ],
    directories: ["workspaces/source-project"],
    workspaceConfigs: [{ workspaceKey: "source-project", config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: "workspaces/source-project" } }],
    stats: { documents: 2, directories: 1, revisions: 1, bytes: 40 },
    history: [{ path: "workspaces/source-project/existing.md", revisions: [{ id: "revision-1", path: "workspaces/source-project/existing.md", content: "# Older", size: 7, hash: "c".repeat(64), createdAt: 1 }] }],
  };
  await page.route("**/api/memory-vault?**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(vaultPayload) });
  });
  await page.route("**/api/memory-vault/archive-import", async (route) => {
    const body = route.request().postDataJSON() as ArchiveApplyRequest;
    const target = body.workspaceMappings[0]?.targetWorkspaceKey ?? "source-project";
    if (body.action === "previewArchive") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({
        planId: "reviewed-plan",
        exportedAt: archive.exportedAt,
        sourceWorkspaces: ["source-project"],
        items: [
          { sourcePath: "workspaces/source-project/new.md", targetPath: `workspaces/${target}/new.md`, status: "create", incomingExcerpt: "# New note" },
          { sourcePath: "workspaces/source-project/existing.md", targetPath: `workspaces/${target}/existing.md`, status: "update", currentHash: "d".repeat(64), currentExcerpt: "# Current destination", incomingExcerpt: "# Imported replacement" },
        ],
        directories: 1,
        workspaceConfigs: 1,
        historyAvailable: true,
        revisions: 1,
        bytes: 40,
        counts: { create: 1, update: 1, unchanged: 0 },
      }) });
      return;
    }
    applyRequests.push(body);
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ imported: 2, created: 1, updated: 1, directories: 1, workspaceConfigs: 1, revisions: 1, skipped: 0 }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("tab", { name: "Memory" }).click();
  await page.getByRole("button", { name: "Open Memory Vault editor" }).click();
  const vault = page.locator(".main-stage .memory-vault-pane");
  await vault.getByRole("button", { name: "Restore portable Memory Vault archive" }).click();
  await expect(vault.getByRole("heading", { name: "Restore Memory Vault" })).toBeVisible();
  const chooserPromise = page.waitForEvent("filechooser");
  await vault.getByRole("button", { name: "Choose Fusion archive" }).click();
  const chooser = await chooserPromise;
  await chooser.setFiles({ name: "fusion-memory-vault.json", mimeType: "application/json", buffer: Buffer.from(JSON.stringify(archive)) });
  await expect(vault.getByText("1 new", { exact: false })).toBeVisible();
  await expect(vault.getByText("1 replace", { exact: false })).toBeVisible();
  const createToggle = vault.getByRole("button", { name: "Exclude workspaces/source-project/new.md" });
  const replacementToggle = vault.getByRole("button", { name: "Include workspaces/source-project/existing.md" });
  await expect(createToggle).toHaveAttribute("aria-pressed", "true");
  await expect(replacementToggle).toHaveAttribute("aria-pressed", "false");
  await replacementToggle.click();
  await vault.getByRole("checkbox", { name: /Restore agent context settings/ }).check();
  await vault.getByRole("checkbox", { name: /Restore version history/ }).check();
  await testInfo.attach("memory-archive-restore-review-desktop.png", { body: await vault.screenshot(), contentType: "image/png" });
  await vault.getByRole("button", { name: "Restore reviewed archive" }).click();
  await expect(vault.getByText("Memory Vault restored")).toBeVisible();
  expect(applyRequests.at(-1)?.selectedPaths).toEqual(["workspaces/source-project/new.md", "workspaces/source-project/existing.md"]);
  expect(applyRequests.at(-1)?.importWorkspaceConfigs).toBe(true);
  expect(applyRequests.at(-1)?.importHistory).toBe(true);

  await page.setViewportSize({ width: 393, height: 852 });
  const geometry = await vault.evaluate((element) => ({ scrollWidth: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.scrollWidth).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBeGreaterThan(600);
  expect(geometry.height).toBeLessThan(852);
  expect((await vault.getByRole("button", { name: "Return to vault" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  await testInfo.attach("memory-archive-restore-phone.png", { body: await page.screenshot(), contentType: "image/png" });
});

test("opens exact Memory citations from an assistant response", async ({ page }) => {
  await page.route("**/api/chat?list=threads", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: [{ id: "memory-citation-thread", title: "Cited memory answer", updatedAt: Date.now() }] }) });
  });
  await page.route("**/api/chat?threadId=memory-citation-thread&**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify([{ id: "memory-citation-message", role: "assistant", parts: [{ type: "text", text: "Use the established preference [Memory: shared/preferences/editor.md]." }] }]) });
  });
  await page.route("**/api/memory-vault?**", async (route) => {
    const url = new URL(route.request().url());
    const requestedPath = url.searchParams.get("path");
    if (requestedPath) {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({
        document: { path: requestedPath, content: "# Editor preference\nUse strict TypeScript.", size: 41, updatedAt: Date.now(), hash: "a".repeat(64) },
        provenance: { path: requestedPath, incoming: [], outgoing: [], parsedDocuments: 1, truncated: false },
      }) });
      return;
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({
      workspaceKey: "browser-browser",
      defaultWriteFolder: "workspaces/browser-browser",
      inventory: [{ path: "shared/preferences/editor.md", size: 41, updatedAt: Date.now(), hash: "a".repeat(64) }],
      directories: ["shared/preferences"],
      loaded: [],
      truncated: false,
      config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: "workspaces/browser-browser" },
      workspaces: [{ key: "browser-browser", label: "Browser workspace", kind: "browser", connected: true, memoryCount: 0 }],
    }) });
  });

  await page.reload();
  await page.getByText("Cited memory answer", { exact: true }).click();
  const citation = page.getByRole("button", { name: "Open memory citation shared/preferences/editor.md" });
  await expect(citation).toBeVisible();
  await citation.click();
  const vault = page.locator(".main-stage .memory-vault-pane");
  await expect(vault).toBeVisible();
  await expect(vault.getByText("shared/preferences/editor.md", { exact: true })).toBeVisible();
  await expect(vault.getByRole("textbox", { name: "Memory note content" })).toContainText("strict TypeScript");
});

test("renders safe Markdown, keeps reasoning togglable, and preserves the complete code-card workflow", async ({ page }) => {
  const generatedSource = Array.from(
    { length: 190 },
    (_, index) => `export const generatedLine${index + 1} = ${index + 1};`,
  ).join("\n");
  await page.route("**/api/chat?list=threads", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: [{ id: "markdown-reasoning-thread", title: "Formatted model answer", updatedAt: Date.now() }] }) });
  });
  await page.route("**/api/chat?threadId=markdown-reasoning-thread&**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify([{
      id: "markdown-reasoning-message",
      role: "assistant",
      parts: [
        { type: "reasoning", text: "Compare the available evidence before answering.", state: "done" },
        { type: "text", text: `## Browser result\n\nThis is **confirmed** from the snapshot.\n\n- First detail\n- Second detail\n\n[Open the source](https://example.com).\n\n\`\`\`tsx path=src/generated.tsx\n${generatedSource}\n\`\`\`\n\n\`\`\`bash\nprintf 'context-valid run'\n\`\`\`\n\n<tool_call>\n{\"name\":\"mcp_browser_browser_snapshot\",\"arguments\":{}}\n</tool_calls>` },
      ],
    }]) });
  });

  await page.reload();
  await page.getByText("Formatted model answer", { exact: true }).click();
  await expect(page.getByRole("heading", { name: "Browser result" })).toBeVisible();
  await expect(page.getByText("confirmed", { exact: true })).toHaveCSS("font-weight", /^(?:6[0-9]{2}|7[0-9]{2}|bold)$/);
  await expect(page.locator(".message-markdown li")).toHaveCount(2);
  await expect(page.getByRole("link", { name: "Open the source" })).toHaveAttribute("href", "https://example.com");

  const reasoning = page.locator("details.model-reasoning");
  await expect(reasoning).not.toHaveAttribute("open", "");
  await reasoning.locator("summary").click();
  await expect(reasoning).toHaveAttribute("open", "");
  await expect(reasoning).toContainText("Compare the available evidence");
  await expect(page.getByText("Tool request not executed", { exact: true })).toBeVisible();
  await expect(page.locator(".message-body")).not.toContainText("<tool_call>");

  const codeBlock = page.getByRole("region", { name: /tsx code block/ });
  const codeHeader = codeBlock.locator(":scope > header");
  await expect(codeBlock).toBeVisible();
  await expect(codeHeader).toHaveCSS("position", "sticky");
  await expect(codeHeader.getByText("src/generated.tsx", { exact: true })).toBeVisible();
  await expect(codeBlock.locator(".chat-code-line-number").first()).toHaveText("1");
  await expect(codeBlock).toHaveAttribute("aria-label", /showing lines 1 through 160 of 190/);

  const copyCode = codeBlock.getByRole("button", { name: "Copy all tsx code" });
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"]);
  await copyCode.focus();
  await page.keyboard.press("Enter");
  await expect(copyCode).toContainText("Copied");
  const clipboardSource = await page.evaluate(() => navigator.clipboard.readText());
  expect(clipboardSource.replaceAll("\r\n", "\n")).toBe(generatedSource);

  await codeBlock.getByRole("button", { name: "Show next lines" }).click();
  await expect(codeBlock.locator(".chat-code-line-number").first()).toHaveText("161");
  await expect(codeBlock).toHaveAttribute("aria-label", /showing lines 161 through 190 of 190/);

  // Run is intentionally absent in a Browser workspace: only a connected direct
  // terminal may execute shell code from an assistant card.
  const shellBlock = page.getByRole("region", { name: "bash code block" });
  await expect(shellBlock).toBeVisible();
  await expect(shellBlock.getByRole("button", { name: /Run the complete shell code/ })).toHaveCount(0);

  for (const viewport of [
    { label: "desktop", width: 1_440, height: 900 },
    { label: "phone", width: 393, height: 852 },
    { label: "200% zoom equivalent", width: 640, height: 500 },
    { label: "400% zoom equivalent", width: 320, height: 512 },
  ]) {
    await page.setViewportSize({ width: viewport.width, height: viewport.height });
    if (viewport.width <= 1_024) await closeMobileDrawerIfOpen(page);
    await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth), viewport.label)
      .toBeLessThanOrEqual(viewport.width + 1);
    await codeBlock.scrollIntoViewIfNeeded();
    await expect(codeHeader).toBeVisible();
    if (viewport.width <= 393) {
      for (const action of await codeBlock.locator("button").all()) {
        const box = await action.boundingBox();
        expect(box?.height, `${viewport.label} code action height`).toBeGreaterThanOrEqual(44);
      }
    }
  }

  await page.setViewportSize({ width: 1_440, height: 900 });
  const proposeApply = page.getByRole("button", { name: "Review the complete src/generated.tsx source before applying it to the workspace" });
  await expect(proposeApply).toBeVisible();
  await proposeApply.focus();
  await page.keyboard.press("Enter");
  const review = page.getByRole("dialog", { name: "Review before writing" });
  await expect(review).toBeVisible();
  await expect(review).toContainText("Nothing has been written yet");
  await review.getByRole("button", { name: "Reject" }).click();
  await expect(review).not.toBeVisible();

  await proposeApply.click();
  await review.getByRole("button", { name: "Apply to workspace" }).click();
  await expect(review).not.toBeVisible();
  const openWorkspace = page.getByRole("button", { name: "Code workspace", exact: true });
  if (await openWorkspace.isVisible().catch(() => false)) await openWorkspace.click();
  await expect(page.getByRole("button", { name: "Open src/generated.tsx" })).toBeVisible();

  await page.addInitScript(() => {
    window.localStorage.setItem(
      "fusion-account:fusion-local-owner:fusion-workspace-preference",
      JSON.stringify({ mode: "server", connectionId: "mounted", label: "terminal workspace" }),
    );
  });
  await page.route("**/api/workspace", async (route) => {
    await route.fulfill({
      contentType: "application/json",
      body: JSON.stringify({
        enabled: true,
        connectionId: "mounted",
        connectionKind: "mounted",
        label: "terminal workspace",
        mountLabel: "/workspace",
        files: [{ path: "src/app.tsx", language: "typescript", content: "export default function App() { return null; }", version: 1 }],
        directories: ["src"],
        git: { repository: false, branch: null },
      }),
    });
  });
  await page.reload();
  await page.setViewportSize({ width: 1_440, height: 900 });
  await openChatSurface(page);
  let contextualRun = page.getByRole("region", { name: "bash code block" }).getByRole("button", { name: "Run the complete shell code in the direct terminal" });
  await expect(contextualRun).toBeVisible();
  await contextualRun.focus();
  await expect(contextualRun).toBeFocused();

  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);
  contextualRun = page.getByRole("region", { name: "bash code block" }).getByRole("button", { name: "Run the complete shell code in the direct terminal" });
  await contextualRun.scrollIntoViewIfNeeded();
  await expect(contextualRun).toBeVisible();
  expect((await contextualRun.boundingBox())?.height, "phone Run action height").toBeGreaterThanOrEqual(44);
});

test("projects durable Mastra steps into a compact ordered execution timeline", async ({ page }) => {
  await page.route("**/api/chat?list=threads", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: [{ id: "execution-timeline-thread", title: "Execution timeline", updatedAt: Date.now() }] }) });
  });
  await page.route("**/api/chat?threadId=execution-timeline-thread&**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify([{
      id: "execution-timeline-message",
      role: "assistant",
      parts: [
        { type: "step-start" },
        { type: "reasoning", text: "Inspect the workspace first.", state: "done" },
        { type: "tool-readFile", toolCallId: "timeline-read", state: "output-available", input: { path: "src/app.tsx" }, output: "source" },
        { type: "step-start" },
        { type: "tool-verifyWorkspace", toolCallId: "timeline-verify", state: "output-available", input: { command: "npm test" }, output: { exitCode: 0, stdout: "passed" } },
        { type: "step-start" },
        { type: "text", text: "Verification passed.", state: "done" },
      ],
    }]) });
  });

  await page.reload();
  await page.getByText("Execution timeline", { exact: true }).click();
  const timeline = page.locator("details.execution-timeline");
  await expect(timeline).toBeVisible();
  await expect(timeline.locator("summary")).toContainText("3 steps · 2 tools");
  await expect(timeline).not.toHaveAttribute("open", "");
  await timeline.locator("summary").click();
  await expect(timeline).toHaveAttribute("open", "");
  await expect(timeline.locator(".execution-step")).toHaveCount(3);
  await expect(timeline).toContainText("Read file");
  await expect(timeline).toContainText("Verify workspace");
  await expect(timeline).toContainText("Final answer ready");
});

test("manages owner-scoped citation retention and cleanup", async ({ page }, testInfo: TestInfo) => {
  let storage = {
    retentionDays: 30 as 7 | 30 | 90,
    allowedRetentionDays: [7, 30, 90] as const,
    recordCount: 18,
    sourceCount: 42,
    usedBytes: 1_572_864,
    maxRecords: 500,
    maxBytes: 67_108_864,
    oldestAt: "2026-08-01T12:00:00.000Z" as string | null,
    newestAt: "2026-08-15T12:00:00.000Z" as string | null,
  };
  const mutations: string[] = [];
  await page.route("**/api/citations/storage", async (route) => {
    const method = route.request().method();
    if (method === "GET") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ storage }) });
      return;
    }
    const body = route.request().postDataJSON() as { retentionDays?: 7 | 30 | 90; scope?: "expired" | "all"; confirmation?: string };
    mutations.push(`${method}:${body.scope ?? body.retentionDays}`);
    if (method === "PATCH" && body.retentionDays) storage = { ...storage, retentionDays: body.retentionDays };
    if (method === "DELETE" && body.scope === "all" && body.confirmation === "DELETE CITATION EVIDENCE") {
      storage = { ...storage, recordCount: 0, sourceCount: 0, usedBytes: 0, oldestAt: null, newestAt: null };
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ storage, removedRecords: body.scope === "all" ? 18 : 0, removedBytes: body.scope === "all" ? 1_572_864 : 0 }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator('.window-controls button[title="Open Settings"]').click();
  const settings = page.locator("dialog.mac-settings-frame");
  await settings.getByRole("button", { name: "Citations", exact: true }).click();
  const dialog = page.getByRole("dialog", { name: "Citation storage" });
  await expect(dialog).toContainText("18");
  await expect(dialog).toContainText("42");
  await dialog.getByRole("radio", { name: /7 days/ }).click();
  await expect(dialog.getByRole("radio", { name: /7 days/ })).toHaveAttribute("aria-checked", "true");
  await dialog.getByRole("button", { name: "Delete all evidence" }).click();
  await expect(dialog.getByText("This cannot be undone.")).toBeVisible();
  expect(mutations).toEqual(["PATCH:7"]);
  await dialog.getByRole("button", { name: "Confirm delete all" }).click();
  await expect(dialog).toContainText("0");
  expect(mutations).toEqual(["PATCH:7", "DELETE:all"]);

  await page.setViewportSize({ width: 393, height: 852 });
  const geometry = await dialog.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth, height: element.getBoundingClientRect().height }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.height).toBeLessThanOrEqual(852);
  expect((await dialog.getByRole("button", { name: "Remove expired evidence" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  await testInfo.attach("citation-storage-phone.png", { body: await page.screenshot(), contentType: "image/png" });
});

test("inspects identity-scoped file and terminal evidence from an assistant response", async ({ page }) => {
  const evidenceId = "cite_abcdefghijklmnopqrst";
  await page.route("**/api/chat?list=threads", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: [{ id: "artifact-citation-thread", title: "Cited workspace answer", updatedAt: Date.now() }] }) });
  });
  await page.route("**/api/chat?threadId=artifact-citation-thread&**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify([{
      id: "artifact-citation-message",
      role: "assistant",
      parts: [{ type: "text", text: `I read [File: ${evidenceId}/file_abcdefgh|src/app.tsx#L1-L2] and verified it with [Terminal: ${evidenceId}/terminal_abcdefgh|npm test].` }],
    }]) });
  });
  await page.route("**/api/citations?**", async (route) => {
    const url = new URL(route.request().url());
    const kind = url.searchParams.get("kind");
    const citation = kind === "terminal"
      ? { kind: "terminal", label: "npm test", command: "npm test", cwd: "src", exitCode: 0, stdout: "All tests passed.", stderr: "", truncated: false }
      : { kind: "file", label: "src/app.tsx", path: "src/app.tsx", language: "typescript", content: "export const app = true;\n", lineStart: 1, lineEnd: 2, lineCount: 2, bytes: 25, truncated: false };
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ citation }) });
  });

  await page.reload();
  await page.getByText("Cited workspace answer", { exact: true }).click();
  const fileCitation = page.getByRole("button", { name: "Inspect File · src/app.tsx#L1-L2 citation" });
  await expect(fileCitation).toBeVisible();
  await fileCitation.click();
  const inspector = page.getByRole("dialog", { name: "File evidence" });
  await expect(inspector).toBeVisible();
  await expect(inspector.getByText("export const app = true;", { exact: true })).toBeVisible();
  await expect(inspector.getByRole("button", { name: "Open in workspace" })).toBeVisible();
  await inspector.getByRole("button", { name: "Done" }).click();

  await page.getByRole("button", { name: "Inspect Terminal · npm test citation" }).click();
  const terminalInspector = page.getByRole("dialog", { name: "Terminal evidence" });
  await expect(terminalInspector.getByText("All tests passed.", { exact: true })).toBeVisible();
  await expect(terminalInspector.getByText("cwd: src", { exact: true })).toBeVisible();
  await page.setViewportSize({ width: 393, height: 852 });
  expect((await terminalInspector.getByRole("button", { name: "Done" }).boundingBox())?.height).toBeGreaterThanOrEqual(44);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(394);
});

test("deletes a saved chat from Mastra before removing it from the sidebar", async ({ page }) => {
  const deletedThreadIds: string[] = [];
  await page.route("**/api/chat?list=threads", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: deletedThreadIds.length === 0 ? [{ id: "delete-contract-thread", title: "Disposable saved chat", updatedAt: Date.now() }] : [] }) });
  });
  await page.route("**/api/chat?threadId=delete-contract-thread&**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify([{ id: "delete-contract-message", role: "user", parts: [{ type: "text", text: "delete me" }] }]) });
  });
  await page.route("**/api/chat", async (route) => {
    if (route.request().method() !== "DELETE") return route.fallback();
    const body = route.request().postDataJSON() as { threadId?: string };
    if (body.threadId) deletedThreadIds.push(body.threadId);
    await route.fulfill({ status: 204, body: "" });
  });
  await page.reload();
  await page.getByRole("button", { name: "Manage Disposable saved chat" }).click();
  const manager = page.getByRole("dialog", { name: "Manage chat" });
  await expect(manager.getByText("Archiving hides this chat without deleting its history. Deleting removes it from your chat list.", { exact: true })).toBeVisible();
  await manager.getByRole("button", { name: "Delete chat" }).click();
  await expect(manager).not.toBeVisible();
  expect(deletedThreadIds).toEqual(["delete-contract-thread"]);
  await expect(page.getByText("Disposable saved chat", { exact: true })).toHaveCount(0);
  await page.reload();
  await expect(page.getByText("Disposable saved chat", { exact: true })).toHaveCount(0);
});

test("persists chat rename, pin, archive, and restore across reloads", async ({ page }, testInfo: TestInfo) => {
  const now = Date.now();
  const savedThreads = [
    { id: "presentation-active-thread", title: "Durable chat", updatedAt: now, pinned: false, archived: false },
    { id: "presentation-archived-thread", title: "Older archived chat", updatedAt: now - 1_000, pinned: false, archived: true },
  ];
  const mutations: Array<{ threadId: string; title?: string; pinned?: boolean; archived?: boolean }> = [];

  await page.route("**/api/chat?list=threads", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ threads: savedThreads }) });
  });
  await page.route("**/api/chat", async (route) => {
    if (route.request().method() !== "PATCH") return route.fallback();
    const body = route.request().postDataJSON() as { threadId: string; title?: string; pinned?: boolean; archived?: boolean };
    mutations.push(body);
    const thread = savedThreads.find((candidate) => candidate.id === body.threadId);
    if (!thread) {
      await route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({ error: "Chat not found." }) });
      return;
    }
    if (body.title !== undefined) thread.title = body.title;
    if (body.pinned !== undefined) thread.pinned = body.pinned;
    if (body.archived !== undefined) thread.archived = body.archived;
    thread.updatedAt = Date.now();
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ thread }) });
  });

  await page.reload();
  await page.getByRole("button", { name: "Manage Durable chat" }).click();
  const manager = page.getByRole("dialog", { name: "Manage chat" });
  await manager.getByRole("textbox", { name: "Chat name" }).fill("Release readiness");
  await manager.getByRole("button", { name: "Save name" }).click();
  await expect(manager).not.toBeVisible();
  await expect(page.getByText("Release readiness", { exact: true })).toBeVisible();

  await page.getByRole("button", { name: "Manage Release readiness" }).click();
  await manager.getByRole("button", { name: "Pin chat" }).click();
  await expect(manager.getByRole("button", { name: "Unpin chat" })).toBeVisible();
  await manager.getByRole("button", { name: "Close session manager" }).click();
  await expect(page.getByText(/^Pinned\b/)).toBeVisible();

  await page.getByRole("button", { name: "Manage Release readiness" }).click();
  await manager.getByRole("button", { name: "Archive chat" }).click();
  await expect(manager).not.toBeVisible();
  await expect(page.getByText("Release readiness", { exact: true })).toHaveCount(0);

  const archivedToggle = page.getByRole("button", { name: /Archived chats/ });
  await expect(archivedToggle).toBeVisible();
  await archivedToggle.click();
  await expect(page.getByText("Release readiness", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Manage Release readiness" }).click();
  await manager.getByRole("button", { name: "Restore chat" }).click();
  await expect(page.getByText("Release readiness", { exact: true })).toHaveCount(0);
  await page.getByRole("button", { name: /Back to recent chats/ }).click();
  await expect(page.getByText("Release readiness", { exact: true })).toBeVisible();

  await page.reload();
  await expect(page.getByText("Release readiness", { exact: true })).toBeVisible();
  await expect(page.getByText(/^Pinned\b/)).toBeVisible();
  expect(mutations).toEqual([
    { threadId: "presentation-active-thread", title: "Release readiness" },
    { threadId: "presentation-active-thread", pinned: true },
    { threadId: "presentation-active-thread", archived: true },
    { threadId: "presentation-active-thread", archived: false },
  ]);

  const screenshotPath = testInfo.outputPath("chat-presentation-durability.png");
  await page.screenshot({ path: screenshotPath });
  await testInfo.attach("chat-presentation-durability.png", { path: screenshotPath, contentType: "image/png" });
});

test("keeps formatting and symbol navigation local, visible, and keyboard reachable", async ({ page }) => {
  const pageErrors: string[] = [];
  page.on("pageerror", (error) => pageErrors.push(error.message));
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByTitle("Open IDE").click();
  await expect(page.locator(".monaco-editor")).toBeVisible({ timeout: 15_000 });

  const format = page.locator(".editor-tab-actions [data-action='format-document']");
  const outline = page.locator(".editor-tab-actions [data-action='symbol-outline']");
  await expect(format).toBeEnabled();
  await expect(outline).toBeEnabled();

  await format.click();
  await expect(page.locator(".app-notice")).toContainText(/already formatted|Formatted .* locally with Prettier/);

  const quickOutline = page.locator(".quick-input-widget");
  await expect(async () => {
    await outline.click();
    await expect(quickOutline).toBeVisible({ timeout: 2_000 });
  }).toPass({ timeout: 15_000 });
  await page.keyboard.press("Escape");
  await expect(quickOutline).not.toBeVisible();
  expect(pageErrors).toEqual([]);
});

test("attaches bounded code and image context with removable previews", async ({ page }, testInfo: TestInfo) => {
  let submittedMessages: UIMessage[] = [];
  await page.route("**/api/chat", async (route) => {
    if (route.request().method() !== "POST") return route.fallback();
    submittedMessages = (route.request().postDataJSON() as { messages?: UIMessage[] }).messages ?? [];
    await route.fulfill({ status: 200, contentType: "text/event-stream", body: "data: [DONE]\n\n" });
  });
  await page.setViewportSize({ width: 1440, height: 900 });

  await page.getByTitle("Attach context").click();
  await expect(page.getByRole("menu", { name: "Attach context" })).toBeVisible();
  const attachmentInput = page.locator("input[data-action='attach-chat-files']");
  await attachmentInput.setInputFiles([
    { name: "brief.md", mimeType: "text/markdown", buffer: Buffer.from("# Brief\nKeep the route typed.\n") },
    { name: "reference.png", mimeType: "image/png", buffer: Buffer.from([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0]) },
  ]);
  const tray = page.locator(".composer-attachment-tray");
  await expect(tray).toContainText("2 attachments");
  await expect(tray).toContainText("brief.md");
  await expect(tray).toContainText("reference.png");
  await tray.getByRole("button", { name: "Remove reference.png" }).click();
  await expect(tray).toContainText("1 attachment");

  await page.getByLabel("Message Fusion").fill("Use the attached brief.");
  await page.getByRole("button", { name: "Send message" }).click();
  await expect.poll(() => submittedMessages.length).toBeGreaterThan(0);
  const submittedFiles = submittedMessages.at(-1)?.parts.filter((part) => part.type === "file") ?? [];
  expect(submittedFiles).toHaveLength(1);
  expect(submittedFiles[0]).toEqual(expect.objectContaining({ filename: "brief.md", mediaType: "text/markdown" }));
  await expect(page.locator(".message-row.user .chat-attachment-card")).toContainText("brief.md");
  await testInfo.attach("chat-attachment-desktop.png", { body: await page.screenshot(), contentType: "image/png" });

  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);
  const attachTarget = page.getByTitle("Attach context");
  await expect(attachTarget).toBeVisible();
  const size = await attachTarget.evaluate((element) => ({ width: element.getBoundingClientRect().width, height: element.getBoundingClientRect().height }));
  expect(size.width).toBeGreaterThanOrEqual(44);
  expect(size.height).toBeGreaterThanOrEqual(44);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(394);
});

test("offers inline and responsive side-by-side review without horizontal page overflow", async ({ page }, testInfo: TestInfo) => {
  await page.route("**/api/chat?**", async (route) => {
    await route.fulfill({
      contentType: "application/json",
      body: JSON.stringify([{
        id: "review-contract-message",
        role: "assistant",
        parts: [{
          type: "tool-applyCodeChange",
          toolCallId: "review-contract-tool",
          state: "approval-requested",
          input: {
            path: "src/app.tsx",
            language: "typescript",
            mode: "overwrite",
            explanation: "Improve the greeting while preserving the component contract.",
            content: "export function Welcome({ name }: { name: string }) {\n  return <main>Hello, {name}. Ready to build.</main>;\n}\n",
          },
          approval: { id: "review-contract-approval" },
        }],
      }]),
    });
  });
  await page.reload();

  const review = page.locator(".approval-panel");
  await expect(review).toBeVisible();
  const switcher = page.getByRole("group", { name: "Diff layout" });
  await expect(switcher.getByRole("button", { name: "Inline" })).toHaveAttribute("aria-pressed", "true");
  await switcher.getByRole("button", { name: "Side by side" }).click();
  await expect(switcher.getByRole("button", { name: "Side by side" })).toHaveAttribute("aria-pressed", "true");
  await expect(review.locator(".diff-split-grid")).toBeVisible();

  for (const viewport of [{ width: 393, height: 852 }, { width: 1440, height: 900 }]) {
    await page.setViewportSize(viewport);
    if (viewport.width <= 1024) await closeMobileDrawerIfOpen(page);
    await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(viewport.width + 1);
    if (viewport.width === 393) {
      const columns = await review.locator(".diff-split-grid").evaluate((element) => getComputedStyle(element).gridTemplateColumns);
      expect(columns.trim().split(/\s+/)).toHaveLength(1);
      await testInfo.attach("stacked-side-by-side-review-phone.png", { body: await page.screenshot(), contentType: "image/png" });
    }
  }
});

test("restores a suspended approval after reload and posts its exact durable identity", async ({ page }) => {
  const approvalId = "11111111-1111-4111-8111-111111111111::recovered-tool-call";
  let approvalResponse: { id?: string; approved?: boolean } | null = null;
  await page.route("**/api/chat**", async (route) => {
    if (route.request().method() === "GET") {
      await route.fulfill({
        contentType: "application/json",
        body: JSON.stringify([{
          id: "fusion-restored-approval-contract",
          role: "assistant",
          metadata: { recoveredApprovalCount: 1 },
          parts: [{
            type: "tool-applyCodeChange",
            toolCallId: "recovered-tool-call",
            state: "approval-requested",
            input: {
              path: "src/app.tsx",
              language: "typescript",
              mode: "overwrite",
              explanation: "Prove the reload-safe approval contract.",
              content: "export const recoveryContract = true;\n",
            },
            approval: { id: approvalId },
          }],
        }]),
      });
      return;
    }

    const body = route.request().postDataJSON() as { messages?: UIMessage[] };
    const latest = body.messages?.at(-1);
    const part = latest?.parts.find((candidate) => "approval" in candidate && candidate.approval?.id === approvalId);
    if (part && "approval" in part) approvalResponse = part.approval as { id?: string; approved?: boolean };
    await route.fulfill({
      status: 200,
      contentType: "text/event-stream",
      body: "data: [DONE]\n\n",
    });
  });

  await page.reload();
  await expect(page.getByText("Approval restored", { exact: true })).toBeVisible();
  await expect(page.getByText("This action survived the reconnect. Review it before continuing.")).toBeVisible();
  await page.getByRole("button", { name: "Reject change" }).click();
  await expect.poll(() => approvalResponse).toEqual({ id: approvalId, approved: false });
});

test("streams direct terminal output without creating an AI request", async ({ page }) => {
  await page.addInitScript(() => {
    window.localStorage.setItem("fusion-ide-open", "true");
    window.localStorage.setItem("fusion-account:fusion-local-owner:fusion-workspace-layout", JSON.stringify({ version: 2, order: ["ide", "chat", "browser", "ide-secondary", "chat-secondary"], open: { ide: true, chat: true, browser: false, "ide-secondary": false, "chat-secondary": false }, sizes: { ide: 50, chat: 50, browser: 0, "ide-secondary": 0, "chat-secondary": 0 } }));
    window.localStorage.setItem("fusion-account:fusion-local-owner:fusion-workspace-preference", JSON.stringify({ mode: "server", connectionId: "mounted", label: "terminal workspace" }));
    class ContractWebSocket extends EventTarget {
      static readonly OPEN = 1;
      readyState = 0;
      constructor(readonly url: string) {
        super();
        setTimeout(() => {
          this.readyState = 1;
          this.dispatchEvent(new Event("open"));
          this.dispatchEvent(new MessageEvent("message", { data: JSON.stringify({ type: "ready", sessionId: "contract-session", reconnecting: false, running: false }) }));
        }, 0);
      }
      send(raw: string) {
        const message = JSON.parse(raw) as { type: string; command?: string };
        const contractWindow = window as typeof window & { __terminalMessages?: Array<{ type: string; command?: string }> };
        contractWindow.__terminalMessages ??= [];
        contractWindow.__terminalMessages.push(message);
        if (message.type === "run") {
          this.dispatchEvent(new MessageEvent("message", { data: JSON.stringify({ type: "started", sessionId: "contract-session", command: message.command, cwd: "." }) }));
          this.dispatchEvent(new MessageEvent("message", { data: JSON.stringify({ type: "output", stream: "stdout", data: "streamed output\r\n", sequence: 1 }) }));
          this.dispatchEvent(new MessageEvent("message", { data: JSON.stringify({ type: "exit", exitCode: 0, signal: null }) }));
        }
      }
      close() { this.readyState = 3; this.dispatchEvent(new Event("close")); }
    }
    Object.defineProperty(window, "WebSocket", { configurable: true, value: ContractWebSocket });
  });
  await page.route("**/api/workspace", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ enabled: true, connectionId: "mounted", connectionKind: "mounted", label: "terminal workspace", mountLabel: "/workspace", files: [{ path: "README.md", language: "markdown", content: "# Terminal", version: 1 }], directories: [], git: { repository: false, branch: null } }) });
  });
  await page.route("**/api/terminal/session", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ ticket: "contract-ticket", path: "/terminal-socket", expiresAt: Date.now() + 45_000 }) });
  });
  let legacyTerminalRequests = 0;
  await page.route("**/api/terminal", async (route) => { legacyTerminalRequests += 1; await route.abort(); });
  await page.reload();
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByRole("tab", { name: "Files" }).click();
  await page.getByRole("button", { name: "Open server terminal" }).click();
  await page.getByLabel("Direct terminal command").fill("printf streamed");
  await page.getByRole("button", { name: "Run", exact: true }).click();
  await expect(page.getByLabel("Direct terminal output")).toContainText("streamed output");
  await page.getByRole("button", { name: "Toggle command history" }).click();
  await expect(page.getByLabel("Command history").getByRole("button", { name: /printf streamed/ })).toBeVisible();
  await page.getByLabel("Command history").getByRole("button", { name: /printf streamed/ }).click();
  await expect(page.getByLabel("Direct terminal command")).toHaveValue("printf streamed");
  await page.getByRole("button", { name: "New terminal session" }).click();
  await expect(page.getByRole("tab", { name: "shell 2" })).toHaveAttribute("aria-selected", "true");
  await expect(page.getByLabel("Direct terminal output")).not.toContainText("streamed output");
  await page.getByRole("tab", { name: "shell 1" }).click();
  await expect(page.getByLabel("Direct terminal output")).toContainText("streamed output");
  const messages = await page.evaluate(() => (window as typeof window & { __terminalMessages?: Array<{ type: string; command?: string }> }).__terminalMessages ?? []);
  expect(messages).toContainEqual(expect.objectContaining({ type: "run", command: "printf streamed" }));
  expect(legacyTerminalRequests).toBe(0);
});

test("reveals repository source control only when Git is real and keeps diffs readable", async ({ page }, testInfo: TestInfo) => {
  const mutationRequests: Array<{ action: string; paths?: string[]; message?: string; name?: string; branch?: string; startPoint?: string; workspaceRoot?: string }> = [];
  let sourceStatus = { repository: true as const, branch: "feature/source-control", detached: false, upstream: "origin/feature/source-control", ahead: 2, behind: 1, clean: false, changes: [{ path: "src/app.ts", staged: null as string | null, unstaged: "M" as string | null, untracked: false }], branches: [{ name: "feature/source-control", current: true }, { name: "main", current: false }], history: [{ hash: "abcdef123456", shortHash: "abcdef1", subject: "Source control baseline", author: "Fusion Test", authoredAt: "2026-08-15T12:00:00.000Z" }], worktrees: [] as Array<{ name: string; branch: string | null; head: string; current: boolean; dirty: boolean }> };
  const remoteId = "11111111-1111-4111-8111-111111111111";
  const pushRequests: Array<{ action: string; remoteId: string; branch: string }> = [];
  await page.route("**/api/git-remotes", async (route) => {
    if (route.request().method() === "GET") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ remotes: [{ id: remoteId, name: "contract-origin", provider: "gitea", baseUrl: "https://git.example.test", repository: "fusion/contract", username: "fusion", enabledWorkspaceKeys: ["server-mounted"], hasToken: true, remoteUrl: "https://git.example.test/fusion/contract.git" }] }) });
      return;
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ error: "unexpected remote mutation" }) });
  });
  await page.route("**/api/source-control/push", async (route) => {
    const body = route.request().postDataJSON() as { action: string; remoteId: string; branch: string };
    pushRequests.push(body);
    if (body.action === "preview") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ remoteId, remoteName: "contract-origin", remoteUrl: "https://git.example.test/fusion/contract.git", branch: body.branch, localHead: "a".repeat(40), remoteHead: "b".repeat(40), commits: [{ hash: "a".repeat(40), shortHash: "aaaaaaa", subject: "Reviewed contract change", author: "Fusion Test", authoredAt: "2026-08-16T12:00:00.000Z" }], truncated: false, reviewToken: "review-token-" + "x".repeat(48) }) });
      return;
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ pushed: true }) });
  });
  await page.addInitScript(() => {
    window.localStorage.setItem("fusion-ide-open", "true");
    window.localStorage.setItem("fusion-account:fusion-local-owner:fusion-workspace-layout", JSON.stringify({ version: 2, order: ["ide", "chat", "browser", "ide-secondary", "chat-secondary"], open: { ide: true, chat: true, browser: false, "ide-secondary": false, "chat-secondary": false }, sizes: { ide: 50, chat: 50, browser: 0, "ide-secondary": 0, "chat-secondary": 0 } }));
    window.localStorage.setItem("fusion-account:fusion-local-owner:fusion-workspace-preference", JSON.stringify({ mode: "server", connectionId: "mounted", label: "contract repo" }));
  });
  await page.route("**/api/workspace**", async (route) => {
    const workspaceRoot = new URL(route.request().url()).searchParams.get("workspaceRoot") ?? ".";
    const worktreeName = workspaceRoot.split("/").at(-1) ?? "contract repo";
    await route.fulfill({
      contentType: "application/json",
      body: JSON.stringify({ enabled: true, connectionId: "mounted", connectionKind: "mounted", workspaceRoot, label: workspaceRoot === "." ? "contract repo" : worktreeName, mountLabel: workspaceRoot === "." ? "/workspace" : `/workspace/${workspaceRoot}`, files: [{ path: "src/app.ts", language: "typescript", content: workspaceRoot === "." ? "export const value = 2;\n" : "export const isolated = true;\n", version: 1 }], directories: ["src"], git: { repository: true, branch: workspaceRoot === "." ? sourceStatus.branch : sourceStatus.worktrees.find((worktree) => worktree.name === worktreeName)?.branch ?? null } }),
    });
  });
  await page.route("**/api/source-control**", async (route) => {
    if (new URL(route.request().url()).pathname.endsWith("/push")) return route.fallback();
    if (route.request().method() === "POST") {
      const mutation = route.request().postDataJSON() as { action: string; paths?: string[]; message?: string; name?: string; branch?: string; startPoint?: string; workspaceRoot?: string };
      mutationRequests.push(mutation);
      if (mutation.action === "stage") sourceStatus = { ...sourceStatus, changes: [{ path: "src/app.ts", staged: "M", unstaged: null, untracked: false }] };
      else if (mutation.action === "commit") sourceStatus = { ...sourceStatus, clean: true, changes: [] };
      else if (mutation.action === "switch-branch" && mutation.name) sourceStatus = { ...sourceStatus, branch: mutation.name, ahead: 0, behind: 0, branches: sourceStatus.branches.map((branch) => ({ ...branch, current: branch.name === mutation.name })) };
      else if (mutation.action === "create-worktree" && mutation.name && mutation.branch) sourceStatus = { ...sourceStatus, worktrees: [{ name: mutation.name, branch: mutation.branch, head: "abcdef123456", current: false, dirty: false }] };
      else if (mutation.action === "remove-worktree" && mutation.name) sourceStatus = { ...sourceStatus, worktrees: sourceStatus.worktrees.filter((worktree) => worktree.name !== mutation.name) };
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ action: mutation.action, output: "", status: sourceStatus }) });
      return;
    }
    const url = new URL(route.request().url());
    if (url.searchParams.has("path")) {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ path: "src/app.ts", scope: "working", diff: "diff --git a/src/app.ts b/src/app.ts\n--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1 +1 @@\n-export const value = 1;\n+export const value = 2;\n", truncated: false }) });
      return;
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(sourceStatus) });
  });
  await page.reload();
  await page.setViewportSize({ width: 1440, height: 900 });
  const sourceControl = page.getByRole("button", { name: "Open Source Control", exact: true });
  await expect(sourceControl).toBeVisible();
  await sourceControl.click();
  const panel = page.getByLabel("Source Control");
  await expect(panel.getByText("feature/source-control", { exact: true }).first()).toBeVisible();
  await expect(panel.getByText("origin/feature/source-control", { exact: true })).toBeVisible();
  await expect(panel.getByText("Source control baseline", { exact: true })).toBeVisible();
  await panel.getByRole("button", { name: "Create or switch branch" }).click();
  const branchDialog = page.getByRole("dialog", { name: "Create or switch branch" });
  const branchName = branchDialog.getByLabel("Branch name");
  await expect(branchName).toHaveValue("feature/source-control");
  await branchName.fill("main");
  await branchDialog.getByRole("button", { name: "Switch branch" }).click();
  await expect(branchDialog).not.toBeVisible();
  await expect(panel.getByText("main", { exact: true }).first()).toBeVisible();
  await panel.getByTitle("View working-tree diff for src/app.ts").click();
  await expect(page.getByLabel("Git diff for src/app.ts")).toBeVisible();
  await expect(page.getByRole("region", { name: "working diff for src/app.ts", exact: true })).toContainText("+export const value = 2;");
  await page.getByLabel("Close Git diff").click();
  await panel.getByRole("button", { name: "Stage src/app.ts" }).click();
  await expect(panel.getByLabel("Commit staged changes")).toBeVisible();
  await panel.getByLabel("Commit staged changes").fill("Test source-control mutation");
  await panel.getByRole("button", { name: "Commit", exact: true }).click();
  await expect(panel.getByText("Working tree clean", { exact: true })).toBeVisible();
  await panel.getByRole("button", { name: "Create isolated worktree" }).click();
  const worktreeDialog = page.getByRole("dialog", { name: "Create isolated worktree" });
  const worktreeName = worktreeDialog.getByLabel("Worktree name");
  const worktreeBranch = worktreeDialog.getByLabel("New branch");
  await worktreeName.fill("contract-task");
  await expect(worktreeName).toHaveValue("contract-task");
  await worktreeBranch.fill("worktree/contract-task");
  await expect(worktreeBranch).toHaveValue("worktree/contract-task");
  await worktreeBranch.press("Tab");
  await worktreeDialog.getByRole("button", { name: "Create & open" }).click();
  await expect(page.getByRole("button", { name: "contract repo · contract-task" }).first()).toBeVisible();
  await expect(page.locator(".editor-tabs")).toContainText("app.ts");
  await page.getByRole("button", { name: "Open Source Control", exact: true }).click();
  const worktreePanel = page.getByLabel("Source Control");
  await expect(worktreePanel.getByText("contract-task", { exact: true })).toBeVisible();
  await worktreePanel.getByRole("button", { name: /Base repository Return/ }).click();
  await expect(page.locator(".chat-project").getByRole("button", { name: "contract repo", exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Open Source Control", exact: true }).click();
  await page.getByLabel("Source Control").getByRole("button", { name: "Remove worktree contract-task" }).click();
  const removeDialog = page.getByRole("dialog", { name: "Remove worktree?" });
  await removeDialog.getByRole("button", { name: "Remove worktree", exact: true }).click();
  await page.getByLabel("Source Control").getByRole("button", { name: "Review branch push" }).click();
  let pushDialog = page.getByRole("dialog", { name: "Review branch push" });
  await expect(pushDialog).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(pushDialog).not.toBeVisible();
  await page.getByLabel("Source Control").getByRole("button", { name: "Review branch push" }).click();
  pushDialog = page.getByRole("dialog", { name: "Review branch push" });
  await pushDialog.getByRole("button", { name: "Preview push" }).click();
  await expect(pushDialog.getByText("Reviewed contract change", { exact: true })).toBeVisible();
  await expect(pushDialog.getByText("https://git.example.test/fusion/contract.git", { exact: true })).toBeVisible();
  await pushDialog.getByRole("button", { name: "Push reviewed commits" }).click();
  await expect(pushDialog).not.toBeVisible();
  expect(mutationRequests).toEqual([
    { action: "switch-branch", name: "main", workspaceRoot: "." },
    { action: "stage", paths: ["src/app.ts"], workspaceRoot: "." },
    { action: "commit", message: "Test source-control mutation", workspaceRoot: "." },
    { action: "create-worktree", name: "contract-task", branch: "worktree/contract-task", startPoint: "main", workspaceRoot: "." },
    { action: "remove-worktree", name: "contract-task", workspaceRoot: "." },
  ]);
  expect(pushRequests.map((request) => request.action)).toEqual(["preview", "apply"]);
  await testInfo.attach("source-control-desktop.png", { body: await page.screenshot(), contentType: "image/png" });
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(1441);
});

test("manages a bounded mounted-workspace preview through the authenticated proxy", async ({ page }) => {
  let running = false;
  await page.addInitScript(() => {
    window.localStorage.setItem("fusion-ide-open", "true");
    window.localStorage.setItem("fusion-account:fusion-local-owner:fusion-workspace-layout", JSON.stringify({ version: 2, order: ["ide", "chat", "browser", "ide-secondary", "chat-secondary"], open: { ide: true, chat: true, browser: false, "ide-secondary": false, "chat-secondary": false }, sizes: { ide: 50, chat: 50, browser: 0, "ide-secondary": 0, "chat-secondary": 0 } }));
    window.localStorage.setItem("fusion-account:fusion-local-owner:fusion-workspace-preference", JSON.stringify({ mode: "server", connectionId: "mounted", label: "preview workspace" }));
  });
  await page.route("**/api/workspace**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ enabled: true, connectionId: "mounted", connectionKind: "mounted", workspaceRoot: ".", label: "preview workspace", mountLabel: "/workspace", files: [{ path: "package.json", language: "json", content: '{"scripts":{"preview":"node preview.mjs"}}', version: 1 }], directories: [], git: { repository: false, branch: null } }) });
  });
  await page.route("**/api/previews?**", async (route) => {
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ discovery: { packageManager: "npm", scripts: ["preview"] }, runtime: { preview: { enabled: true, implementation: "isolated-preview-worker" } }, previews: running ? [{ id: "11111111-1111-4111-8111-111111111111", script: "preview", status: "running", logs: "Preview listening on loopback\n", proxyPath: "/api/previews/11111111-1111-4111-8111-111111111111/proxy/" }] : [] }) });
  });
  await page.route("**/api/previews", async (route) => {
    const body = route.request().postDataJSON() as { action: string };
    running = body.action === "start";
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ id: "11111111-1111-4111-8111-111111111111", script: "preview", status: running ? "running" : "stopped", logs: "Preview listening on loopback\n", proxyPath: "/api/previews/11111111-1111-4111-8111-111111111111/proxy/" }) });
  });
  await page.route("**/api/previews/11111111-1111-4111-8111-111111111111/proxy/**", async (route) => {
    await route.fulfill({ contentType: "text/html", body: "<html><body>MANAGED_PREVIEW_OK</body></html>" });
  });
  await page.reload();
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.getByTitle("Live Preview").click();
  const preview = page.getByRole("dialog", { name: "Live Preview" });
  await expect(preview.getByText("preview", { exact: true }).first()).toBeVisible();
  await preview.getByRole("button", { name: /preview npm run preview/ }).click();
  await expect(preview.getByLabel("Preview process logs")).toContainText("loopback");
  await expect(preview.locator('iframe[title="Fusion managed process preview"]')).toBeVisible();
  await preview.getByRole("button", { name: "Stop selected preview" }).click();
  await expect(preview.getByText("Start a discovered package preview", { exact: true })).toBeVisible();
});

test("administers deployment quotas and incident controls without exposing identities", async ({ page }, testInfo: TestInfo) => {
  const controls = {
    version: 1,
    agentExecution: { suspended: false, reason: null as string | null, updatedAt: null as string | null },
    browserSessions: { suspended: false, reason: null as string | null, updatedAt: null as string | null },
    subscriptionRuntimes: { suspended: false, reason: null as string | null, updatedAt: null as string | null },
  };
  const mutations: Array<{ control: string; suspended: boolean; reason?: string }> = [];

  await page.route("**/api/admin", async (route) => {
    if (route.request().method() === "POST") {
      const body = route.request().postDataJSON() as { control: keyof typeof controls; suspended: boolean; reason?: string };
      mutations.push(body);
      if (body.suspended && !body.reason?.trim()) {
        await route.fulfill({ status: 400, contentType: "application/json", body: JSON.stringify({ error: "Suspending a capability requires a reason for the audit record." }) });
        return;
      }
      Object.assign(controls[body.control] as object, {
        suspended: body.suspended,
        reason: body.suspended ? body.reason ?? null : null,
        updatedAt: new Date().toISOString(),
      });
      await route.fulfill({ contentType: "application/json", body: JSON.stringify(controls) });
      return;
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({
      generatedAt: new Date().toISOString(),
      storage: {
        stores: [
          { store: "model-budgets", records: 12, bytes: 24_576, newestAt: "2026-08-16T10:00:00.000Z" },
          { store: "chat-shares", records: 0, bytes: 0, newestAt: null },
        ],
        totalRecords: 12,
        totalBytes: 24_576,
      },
      quotas: {
        ceiling: { monthlyRequestLimit: 1000, monthlyEstimatedInputTokens: 2_000_000, allowedProviderModes: ["server", "codex-subscription"] },
        consumption: { identities: 12, requests: 3480, estimatedInputTokens: 918_244, identitiesAtRequestLimit: 2, identitiesAtInputLimit: 1, unreadableRecords: 0 },
      },
      retention: { governanceAudit: { retentionDays: 90, maxEventsPerOwner: 2000 } },
      membership: { total: 4, byRole: { admin: 1, member: 2, viewer: 1 }, suspended: 0 },
      keyring: { currentKeyId: "primary", readableKeyIds: ["primary", "rotated-2026-07"], previousKeyCount: 1 },
      marketplace: { enabled: false, publishers: [], revokedEntries: [] },
      incidentControls: controls,
    }) });
  });

  type MockMember = {
    id: string;
    email: string | null;
    userId: string | null;
    role: string;
    status: string;
    expiresAt: string | null;
    acceptedAt: string | null;
    expired: boolean;
  };
  const members: MockMember[] = [
    { id: "11111111-1111-4111-8111-111111111111", email: "active@example.test", userId: "…a1b2c3d4", role: "member", status: "active", expiresAt: null, acceptedAt: "2026-08-01T00:00:00.000Z", expired: false },
  ];
  const membershipRequests: Array<{ method: string; body: Record<string, unknown> }> = [];
  await page.route("**/api/memberships", async (route) => {
    const request = route.request();
    if (request.method() === "GET") {
      await route.fulfill({ contentType: "application/json", body: JSON.stringify({ members }) });
      return;
    }
    const body = request.postDataJSON() as Record<string, unknown>;
    membershipRequests.push({ method: request.method(), body });
    if (request.method() === "POST") {
      members.push({
        id: "22222222-2222-4222-8222-222222222222",
        email: String(body.email),
        userId: null,
        role: String(body.role),
        status: "invited",
        expiresAt: new Date(Date.now() + 14 * 86_400_000).toISOString(),
        acceptedAt: null,
        expired: false,
      });
    }
    if (request.method() === "PATCH") {
      const target = members.find((member) => member.id === body.id);
      if (target && typeof body.status === "string") target.status = body.status;
      if (target && typeof body.role === "string") target.role = body.role;
    }
    if (request.method() === "DELETE") {
      const index = members.findIndex((member) => member.id === body.id);
      if (index >= 0) members.splice(index, 1);
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify({ ok: true }) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.locator('.window-controls button[title="Open Settings"]').click();
  const settings = page.locator("dialog.mac-settings-frame");
  await settings.getByRole("button", { name: "Admin", exact: true }).click();

  const admin = page.getByRole("dialog", { name: "Administration" });
  await expect(admin).toBeVisible();
  await expect(admin.getByText("3,480", { exact: true })).toBeVisible();
  await expect(admin.getByText("918,244", { exact: true })).toBeVisible();
  await expect(admin.getByText("model-budgets", { exact: true })).toBeVisible();
  await expect(admin.getByText(/Current key/)).toContainText("primary");
  // With no publisher keys configured, the surface must say installation is off
  // rather than implying a marketplace exists.
  await expect(admin.getByText(/Marketplace installation is disabled/)).toBeVisible();

  // Suspending requires a stated reason before the request is even sent.
  await admin.getByRole("button", { name: "Suspend" }).first().click();
  const submit = admin.getByRole("button", { name: "Suspend capability" });
  await expect(submit).toBeDisabled();
  await admin.getByLabel(/Reason for suspending/).fill("Provider incident 4821");
  await submit.click();
  await expect.poll(() => mutations).toEqual([{ control: "agentExecution", suspended: true, reason: "Provider incident 4821" }]);
  await expect(admin.getByText("Suspended: Provider incident 4821", { exact: true })).toBeVisible();

  // Restoring clears the suspension without needing a reason.
  await admin.getByRole("button", { name: "Restore", exact: true }).click();
  await expect.poll(() => mutations.at(-1)).toMatchObject({ control: "agentExecution", suspended: false });
  await expect(admin.getByText("Suspended: Provider incident 4821", { exact: true })).not.toBeVisible();

  // An invitation is created as a pre-authorization, not an active member.
  await expect(admin.getByText("active@example.test", { exact: true })).toBeVisible();
  await admin.getByLabel("Invite by email").fill("invited@example.test");
  await admin.getByLabel("Invited role").selectOption("viewer");
  await admin.getByRole("button", { name: "Invite" }).click();
  await expect.poll(() => membershipRequests.at(0)).toMatchObject({
    method: "POST",
    body: { email: "invited@example.test", role: "viewer", invite: true },
  });
  const invitedRow = admin.locator(".admin-member-row").filter({ hasText: "invited@example.test" });
  await expect(invitedRow).toContainText("Invited");
  await expect(invitedRow).not.toContainText("Active");

  // Suspending an active member is a role-preserving state change.
  await admin.getByRole("button", { name: "Suspend active@example.test" }).click();
  await expect.poll(() => membershipRequests.at(-1)).toMatchObject({ method: "PATCH", body: { status: "suspended" } });
  await expect(admin.locator(".admin-member-row").filter({ hasText: "active@example.test" })).toContainText("Suspended");

  // The browser never receives a raw WorkOS user ID.
  expect(await admin.textContent()).not.toContain("a1b2c3d4-");

  await testInfo.attach("administration-desktop.png", { body: await admin.screenshot(), contentType: "image/png" });

  await page.setViewportSize({ width: 393, height: 852 });
  const geometry = await admin.evaluate((element) => ({ width: element.scrollWidth, clientWidth: element.clientWidth }));
  expect(geometry.width).toBeLessThanOrEqual(geometry.clientWidth + 1);
  for (const button of await admin.locator(".admin-control-row > button").all()) {
    expect((await button.boundingBox())?.height).toBeGreaterThanOrEqual(44);
  }
  await testInfo.attach("administration-phone.png", { body: await page.screenshot(), contentType: "image/png" });
});
