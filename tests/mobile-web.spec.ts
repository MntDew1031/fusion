import { expect, type Page } from "@playwright/test";
import path from "node:path";
import { test } from "./local-network-fixture";

const sizes = [{ width: 375, height: 812 }, { width: 430, height: 932 }];
const shortModel = "llama3.2:latest";
const longModel = "fixture-very-long-model-name";
const local = "a".repeat(64);

test.skip(process.env.FUSION_WEB_CODE_WORKSPACE !== "false", "Run against the companion server.");

async function capture(page: Page, name: string) {
  const directory = process.env.FUSION_MOBILE_SCREENSHOTS;
  const stage = process.env.FUSION_MOBILE_STAGE;
  if (directory && stage) {
    await page.screenshot({ path: path.join(directory, stage + "-" + name + ".png"), animations: "disabled" });
  }
}

async function openChat(page: Page) {
  await page.route("**/api/status**", (route) => route.fulfill({ json: {
    model: shortModel, deploymentModelId: shortModel, models: [shortModel, longModel], online: true, modelAvailable: true,
  } }));
  await page.route("**/api/connected-servers**", (route) => route.fulfill({ json: {
    selection: "all",
    servers: [
      { id: local, kind: "local", label: "This server", archived: false },
      { id: "b".repeat(64), kind: "ssh", label: "Synthetic Studio Workspace", archived: false },
    ],
  } }));
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toHaveAttribute("data-hydrated", "true");
  await expect(page.getByRole("button", { name: shortModel + " is available" })).toBeVisible();
}

for (const viewport of sizes) {
  test.describe(String(viewport.width), () => {
    test.use({ viewport, isMobile: true, hasTouch: true });

    test("phone composer keeps its controls and send on one row", async ({ page }) => {
      await openChat(page);
      await capture(page, viewport.width + "-safari-chat");
      const composer = page.locator(".composer-footer");
      const attach = composer.getByRole("button", { name: "Attach context" });
      const access = composer.getByRole("button", { name: /Agent access:/ });
      const server = composer.locator('[aria-label="Chat server: This server"]');
      const model = composer.getByRole("button", { name: shortModel + " is available" });
      const send = composer.getByRole("button", { name: "Send message" });
      await expect(send).toBeInViewport();
      const boxes = await Promise.all([attach, access, server, model, send].map(async (control) => (await control.boundingBox())!));
      const centers = boxes.map(({ y, height }) => y + height / 2);
      expect.soft(Math.max(...centers) - Math.min(...centers)).toBeLessThanOrEqual(1);
      expect.soft(boxes.map(({ x }) => x)).toEqual(boxes.map(({ x }) => x).sort((a, b) => a - b));
      for (const [index, box] of boxes.entries()) {
        expect.soft(Math.min(box.width, box.height), "composer hit area " + index).toBeGreaterThanOrEqual(44);
      }
      expect.soft(boxes[4].x + boxes[4].width).toBeLessThanOrEqual(viewport.width);
      expect.soft(await composer.evaluate((element) => element.scrollWidth <= element.clientWidth && document.documentElement.scrollWidth === innerWidth)).toBe(true);
      const label = model.getByText(shortModel, { exact: true });
      expect.soft(await label.evaluate((element) => element.scrollWidth <= element.clientWidth)).toBe(true);
      await model.click();
      const long = page.getByRole("option", { name: new RegExp(longModel) });
      await expect(long).toBeVisible();
      await long.click();
      const longPicker = composer.getByRole("button", { name: longModel + " is available" });
      await expect(longPicker).toBeVisible();
      await longPicker.click();
      await expect(long).toBeVisible();
    });

    for (const standalone of [false, true]) {
      test((standalone ? "standalone with forced safe insets" : "Safari-sized view") + " keeps the drawer accessible", async ({ page }) => {
        await openChat(page);
        await expect(page.locator('meta[name="viewport"]')).toHaveAttribute("content", /viewport-fit=cover/);
        const toggle = page.getByRole("button", { name: "Toggle navigation" });
        const sidebar = page.locator(".app-sidebar");
        const mode = standalone ? "standalone-insets" : "safari";
        if (standalone) {
          expect(await page.evaluate(() => matchMedia("(display-mode: standalone)").matches)).toBe(false);
          await page.addStyleTag({ content: ":root { --safe-top: 59px; --safe-bottom: 34px; --safe-left: 6px; --safe-right: 6px; }" });
          await capture(page, viewport.width + "-" + mode + "-chat");
          for (const [selector, property, minimum] of [
            [".window-bar", "paddingTop", 59],
            [".workspace-icon-rail", "paddingBottom", 34],
            [".composer", "paddingBottom", 34],
          ] as const) {
            const value = await page.locator(selector).evaluate((element, name) => parseFloat(getComputedStyle(element)[name]), property);
            expect.soft(value, selector).toBeGreaterThanOrEqual(minimum);
          }
        }
        await toggle.click();
        await expect(sidebar.getByRole("button", { name: "Search chats" })).toBeVisible();
        await capture(page, viewport.width + "-" + mode + "-drawer");
        for (const selector of [".sidebar-logo", ".sidebar-close", "[aria-label='Search chats']", "[aria-label='Start a new chat']", ".workspace-server-picker"]) {
          const box = (await sidebar.locator(selector).boundingBox())!;
          expect.soft(box.y, selector).toBeGreaterThanOrEqual(standalone ? 59 : 0);
        }
        await sidebar.getByRole("button", { name: "Close navigation" }).click();
        await expect(sidebar).toBeHidden();
        await toggle.click();
        await page.touchscreen.tap(viewport.width - 12, viewport.height / 2);
        await expect(sidebar).toBeHidden();
      });
    }
  });
}

test("desktop composer screenshot reference", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await openChat(page);
  await capture(page, "1440-desktop");
});

test("only a standalone mobile shell and drawer use the large viewport", async ({ page }) => {
  await page.setViewportSize(sizes[0]);
  await openChat(page);
  await page.getByRole("button", { name: "Toggle navigation" }).click();
  await expect(page.locator(".sidebar-scrim")).toBeVisible();

  const bounds = await page.evaluate(() => {
    const standalone: CSSMediaRule[] = [];
    function visit(rules: CSSRuleList) {
      for (const rule of Array.from(rules)) {
        if (rule instanceof CSSMediaRule && /\(display-mode:\s*standalone\)/.test(rule.conditionText)) {
          standalone.push(rule);
        }
        if (rule instanceof CSSStyleRule) {
          if (rule.selectorText.includes(".fusion-shell") && rule.style.height.includes("100dvh")) {
            // Recreate the 62-point shortfall measured on the iPhone 16 Pro Simulator.
            rule.style.height = rule.style.height.replace("100dvh", "calc(100dvh - 62px)");
          }
          if (rule.selectorText === ".sidebar-layer" && rule.style.position === "fixed") {
            rule.style.bottom = "62px";
          }
        } else if ("cssRules" in rule) {
          visit((rule as CSSGroupingRule).cssRules);
        }
      }
    }
    for (const sheet of Array.from(document.styleSheets)) {
      if (!sheet.href || new URL(sheet.href).origin === location.origin) visit(sheet.cssRules);
    }
    const bottoms = () => [".workspace-icon-rail", ".app-sidebar", ".sidebar-scrim"].map(selector =>
      document.querySelector(selector)!.getBoundingClientRect().bottom);
    const browser = bottoms();
    for (const rule of standalone) {
      rule.media.mediaText = rule.media.mediaText.replace(/\(display-mode:\s*standalone\)/, "(min-width: 0px)");
    }
    const opened = bottoms();
    const shell = document.querySelector(".fusion-shell")!;
    shell.classList.add("app-sidebar-collapsed");
    return { browser, standalone: opened, collapsedRail: bottoms()[0], height: innerHeight };
  });

  expect(bounds.browser).toEqual(Array(3).fill(bounds.height - 62));
  expect(bounds.standalone).toEqual(Array(3).fill(bounds.height));
  expect(bounds.collapsedRail).toBe(bounds.height);
});

test("the release build rejects a non-HTTPS node address", async ({ page }) => {
  test.skip(Boolean(process.env.FUSION_TEST_NODE_ORIGIN), "Run against the release build without the node fixture.");
  const response = await page.goto("/");
  expect(response?.headers()["content-security-policy"]).not.toMatch(/http:\/\/127\.0\.0\.1/);
  await page.getByRole("navigation", { name: "Fusion", exact: true }).getByRole("button", { name: "Settings", exact: true }).click();
  await page.getByRole("button", { name: "Connected servers", exact: true }).click();
  const settings = page.getByRole("dialog", { name: "Connected servers", exact: true });
  await settings.getByRole("button", { name: "Add server", exact: true }).click();
  await settings.getByLabel("Server address").fill("http://127.0.0.1:31675");
  await settings.getByLabel("Pairing code").fill("ABC123");
  await settings.getByRole("button", { name: "Pair server", exact: true }).click();
  await expect(settings.getByRole("alert")).toContainText("Enter an exact HTTPS server address");
});
