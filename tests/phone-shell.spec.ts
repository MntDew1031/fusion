import { expect, type Page } from "@playwright/test";
import { mkdir } from "node:fs/promises";
import path from "node:path";
import { test } from "./local-network-fixture";

const evidenceRoot = process.env.FUSION_PHONE_SHELL_EVIDENCE ??
  path.join("test-results", "phone-shell");
const fixtureModel = "fixture-phone-model";
const thread = { id: "phone-shell-chat", title: "Phone layout notes", updatedAt: 3 };

type PhoneCase = {
  name: string;
  width: number;
  height: number;
  insets: { top: number; right: number; bottom: number; left: number };
  standalone?: boolean;
};

const cases: PhoneCase[] = [
  { name: "390x844-safari", width: 390, height: 844, insets: { top: 0, right: 0, bottom: 0, left: 0 } },
  { name: "390x844-standalone", width: 390, height: 844, insets: { top: 59, right: 6, bottom: 34, left: 6 }, standalone: true },
  { name: "844x390-landscape", width: 844, height: 390, insets: { top: 0, right: 47, bottom: 21, left: 47 } },
  { name: "812x390-landscape", width: 812, height: 390, insets: { top: 0, right: 47, bottom: 21, left: 47 } },
  { name: "768x1024-tablet", width: 768, height: 1024, insets: { top: 24, right: 0, bottom: 20, left: 0 } },
];

async function capture(page: Page, name: string) {
  await mkdir(evidenceRoot, { recursive: true });
  await page.screenshot({ path: path.join(evidenceRoot, `${name}.png`), animations: "disabled" });
}

async function openFixture(page: Page, scenario: PhoneCase) {
  await page.route("**/api/status**", (route) => route.fulfill({ json: {
    model: fixtureModel, deploymentModelId: fixtureModel, models: [fixtureModel], online: true, modelAvailable: true,
  } }));
  await page.route("**/api/connected-servers**", (route) => route.fulfill({ json: {
    selection: "all", servers: [{ id: "a".repeat(64), kind: "local", label: "This server", archived: false }],
  } }));
  await page.route("**/api/chat?**", (route) => {
    const query = new URL(route.request().url()).searchParams;
    return route.fulfill({ json: query.has("list") ? { threads: [thread] } : query.has("server") ? { thread } : [] });
  });
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toHaveAttribute("data-hydrated", "true");
  await expect(page.getByRole("button", { name: fixtureModel + " is available" })).toBeVisible();
  await page.locator("html").evaluate((root, insets) => {
    for (const [edge, value] of Object.entries(insets)) root.style.setProperty(`--safe-${edge}`, `${value}px`);
  }, scenario.insets);

  if (scenario.standalone) {
    // The browser context cannot launch an installed PWA. Enable only the
    // production standalone media rules while preserving the app's declarations.
    await page.evaluate(() => {
      function visit(rules: CSSRuleList) {
        for (const rule of Array.from(rules)) {
          if (rule instanceof CSSMediaRule && /\(display-mode:\s*standalone\)/.test(rule.conditionText)) {
            rule.media.mediaText = rule.media.mediaText.replace(/\(display-mode:\s*standalone\)/, "(min-width: 0px)");
          }
          if ("cssRules" in rule) visit((rule as CSSGroupingRule).cssRules);
        }
      }
      for (const sheet of Array.from(document.styleSheets)) {
        if (!sheet.href || new URL(sheet.href).origin === location.origin) visit(sheet.cssRules);
      }
    });
  }
}

async function shellGeometry(page: Page) {
  return page.evaluate(() => {
    const composer = document.querySelector<HTMLElement>(".composer-box");
    const drawer = document.querySelector<HTMLElement>(".app-sidebar");
    if (!composer || !drawer) throw new Error("Phone shell elements are missing");
    const c = composer.getBoundingClientRect();
    const d = drawer.getBoundingClientRect();
    return {
      composer: { left: c.left, right: c.right, top: c.top, bottom: c.bottom, width: c.width, height: c.height },
      drawer: { left: d.left, right: d.right, top: d.top, bottom: d.bottom, width: d.width, height: d.height },
      documentWidth: document.documentElement.scrollWidth,
      viewportWidth: document.documentElement.clientWidth,
      bodyWidth: document.body.scrollWidth,
      visualBottom: (visualViewport?.offsetTop ?? 0) + (visualViewport?.height ?? innerHeight),
    };
  });
}

async function expectTextAtLeastElevenPixels(page: Page) {
  const tiny = await page.evaluate(() => {
    const result: string[] = [];
    for (const element of document.querySelectorAll<HTMLElement>("body *")) {
      const text = [...element.childNodes].filter((node) => node.nodeType === Node.TEXT_NODE)
        .map((node) => node.textContent ?? "").join("").trim();
      if (!text) continue;
      const style = getComputedStyle(element);
      if (style.display === "none" || style.visibility !== "visible" || Number(style.opacity) < 0.1) continue;
      const box = element.getBoundingClientRect();
      if (box.width < 1 || box.height < 1 || box.right <= 0 || box.left >= innerWidth || box.bottom <= 0 || box.top >= innerHeight) continue;
      const size = Number.parseFloat(style.fontSize);
      if (size < 11) result.push(`${element.tagName.toLowerCase()} ${JSON.stringify(text.slice(0, 48))}: ${size}px`);
    }
    return result;
  });
  expect(tiny, "Visible text below 11px").toEqual([]);
}

for (const scenario of cases) {
  test.describe(scenario.name, () => {
    test.use({ viewport: { width: scenario.width, height: scenario.height }, isMobile: true, hasTouch: true });

    test("keeps the composer, drawer and text within the phone shell", async ({ page }, testInfo) => {
      await openFixture(page, scenario);
      const prefix = `${testInfo.project.name}-${scenario.name}`;
      await capture(page, `${prefix}-closed`);
      const closed = await shellGeometry(page);
      expect.soft(closed.documentWidth, "document horizontal scroll").toBeLessThanOrEqual(closed.viewportWidth + 1);
      expect.soft(closed.bodyWidth, "body horizontal scroll").toBeLessThanOrEqual(closed.viewportWidth + 1);
      expect.soft(closed.composer.width, "composer width").toBeGreaterThan(0);
      expect.soft(Math.abs(closed.composer.left - (scenario.width - closed.composer.right)), "equal composer side gaps").toBeLessThanOrEqual(1);
      for (const name of ["Chat", "Memory", "Browser", "Settings"]) {
        const button = page.locator(".workspace-icon-rail").getByRole("button", { name, exact: true });
        const box = await button.boundingBox();
        expect.soft(Math.round(Math.min(box?.width ?? 0, box?.height ?? 0) * 100) / 100, name + " tab hit area").toBeGreaterThanOrEqual(44);
      }
      if (scenario.width >= 600) {
        await expect.soft(page.locator(".approval-mode span")).toBeVisible();
        const label = page.locator(".composer-actions .model-picker .model-name-full");
        await expect.soft(label).toHaveText(fixtureModel);
        expect.soft(await label.evaluate((el) => el.clientWidth > 0 && el.scrollWidth <= el.clientWidth), "full model name fits").toBe(true);
        await expect.soft(page.locator(".empty-copy")).toHaveCSS("text-wrap-style", "balance");
      }
      expect.soft(closed.composer.left, "composer left").toBeGreaterThanOrEqual(-1);
      expect.soft(closed.composer.right, "composer right").toBeLessThanOrEqual(scenario.width + 1);
      expect.soft(closed.composer.top, "composer top").toBeGreaterThanOrEqual(0);
      expect.soft(closed.composer.bottom, "composer bottom").toBeLessThanOrEqual(closed.visualBottom + 1);
      await expect(page.locator(".app-sidebar"), "closed drawer should be hidden").toBeHidden();
      await expectTextAtLeastElevenPixels(page);

      await page.getByRole("button", { name: "Toggle navigation" }).click();
      await expect(page.locator(".app-sidebar")).toBeVisible();
      await capture(page, `${prefix}-open`);
      const open = await shellGeometry(page);
      expect.soft(open.drawer.left, "drawer left").toBeGreaterThanOrEqual(-1);
      expect.soft(open.drawer.right, "drawer right").toBeLessThanOrEqual(scenario.width + 1);
      expect.soft(open.drawer.top, "drawer top").toBeGreaterThanOrEqual(-1);
      expect.soft(open.drawer.bottom, "drawer bottom").toBeLessThanOrEqual(scenario.height + 1);
      await expectTextAtLeastElevenPixels(page);
      await page.locator(".app-sidebar .sidebar-close").click();
      await expect(page.locator(".app-sidebar"), "closed drawer should be hidden again").toBeHidden();

      await page.getByRole("button", { name: "Toggle navigation" }).click();
      const sidebar = page.locator(".app-sidebar");
      await sidebar.getByRole("button", { name: /^Phone layout notes/ }).click();
      await expect(sidebar, "choosing a chat closes the drawer").toBeHidden();
      await page.getByRole("button", { name: "Toggle navigation" }).click();
      for (const control of [
        sidebar.getByRole("button", { name: "Server: All servers" }),
        sidebar.getByRole("button", { name: "Pin " + thread.title }),
        sidebar.getByRole("button", { name: "Manage " + thread.title }),
      ]) {
        const box = await control.boundingBox();
        const name = await control.getAttribute("aria-label");
        expect.soft(Math.round(Math.min(box?.width ?? 0, box?.height ?? 0) * 100) / 100, (name ?? "server picker") + " hit area").toBeGreaterThanOrEqual(44);
      }
    });

    if (scenario.width !== 768) {
      test("keeps the focused composer above the simulated keyboard", async ({ page }, testInfo) => {
        await openFixture(page, scenario);
        const editor = page.locator(".composer-input-row textarea");
        await editor.focus();
        await expect.soft(editor).toHaveCSS("font-size", "16px", { timeout: 1000 });
        const keyboardTop = scenario.height === 390 ? 240 : 480;
        await page.evaluate((height) => {
          if (!visualViewport) throw new Error("visualViewport is required for keyboard simulation");
          Object.defineProperty(visualViewport, "height", { configurable: true, get: () => height });
          visualViewport.dispatchEvent(new Event("resize"));
        }, keyboardTop);
        await capture(page, `${testInfo.project.name}-${scenario.name}-keyboard`);
        await expect.poll(async () => (await shellGeometry(page)).composer.bottom).toBeLessThanOrEqual(keyboardTop + 1);
        const keyboard = await shellGeometry(page);
        expect.soft(keyboard.composer.top).toBeGreaterThanOrEqual(0);
        expect.soft(keyboard.composer.bottom).toBeLessThanOrEqual(keyboard.visualBottom + 1);
        await page.evaluate(() => {
          if (!visualViewport) return;
          Reflect.deleteProperty(visualViewport, "height");
          visualViewport.dispatchEvent(new Event("resize"));
        });
        await expect.poll(async () => (await shellGeometry(page)).composer.bottom).toBeGreaterThan(keyboardTop + 1);
      });
    }
  });
}
