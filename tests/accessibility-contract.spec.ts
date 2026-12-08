import { expect, type Page, type TestInfo } from "@playwright/test";
import { test } from "./local-network-fixture";

/**
 * WCAG 2.2 AA contract for the 1.0 quality gate.
 *
 * The device contract proves layout survives every supported viewport. This
 * file proves the same surfaces stay operable for users who zoom, disable
 * animation, navigate by keyboard, or run a device with side insets. Contrast
 * is measured from the composited render rather than trusted from the palette
 * table in docs/design-system.md.
 */

interface ContrastFinding {
  readonly text: string;
  readonly selector: string;
  readonly ratio: number;
  readonly required: number;
  readonly foreground: string;
  readonly background: string;
}

async function openChatSurface(page: Page): Promise<void> {
  const closeIde = page.getByTitle("Close IDE");
  if (await closeIde.isVisible().catch(() => false)) {
    await closeIde.click();
  }
  await expect(page.locator(".chat-surface")).toBeVisible();
  await expect(page.locator(".composer")).toBeVisible();
}

async function closeMobileDrawerIfOpen(page: Page): Promise<void> {
  const drawer = page.locator(".app-sidebar");
  const drawerStartsOpen = await drawer.evaluate((element) => element.getBoundingClientRect().x >= 0);
  if (drawerStartsOpen) {
    // This helper establishes a closed-drawer test fixture; the device suite
    // separately proves the visible close control itself. A forced click avoids
    // racing the drawer's off-canvas transition between geometry and action.
    await page.locator("button.sidebar-close").click({ force: true });
    await expect(drawer).not.toBeInViewport();
  }
}

interface ContrastAudit {
  readonly inspected: number;
  readonly findings: ContrastFinding[];
}

/**
 * Walks every rendered text node, resolves the real composited background by
 * climbing translucent ancestors, and returns the pairs that fall under the
 * WCAG AA threshold for their computed size. `inspected` exists so a surface
 * that renders nothing cannot pass as a surface that renders perfectly.
 */
async function measureContrast(page: Page): Promise<ContrastAudit> {
  return page.evaluate(() => {
    const channel = (value: number): number => {
      const ratio = value / 255;
      return ratio <= 0.03928 ? ratio / 12.92 : ((ratio + 0.055) / 1.055) ** 2.4;
    };
    const parse = (color: string): [number, number, number, number] | null => {
      const match = color.match(/rgba?\(([^)]+)\)/);
      if (!match) return null;
      const parts = match[1].split(",").map((part) => Number.parseFloat(part.trim()));
      if (parts.length < 3 || parts.some((part) => Number.isNaN(part))) return null;
      return [parts[0], parts[1], parts[2], parts.length > 3 ? parts[3] : 1];
    };
    const luminance = ([r, g, b]: [number, number, number, number]): number =>
      0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b);
    const over = (
      top: [number, number, number, number],
      bottom: [number, number, number, number],
    ): [number, number, number, number] => {
      const alpha = top[3];
      return [
        top[0] * alpha + bottom[0] * (1 - alpha),
        top[1] * alpha + bottom[1] * (1 - alpha),
        top[2] * alpha + bottom[2] * (1 - alpha),
        1,
      ];
    };
    const backgroundOf = (element: Element): [number, number, number, number] => {
      const stack: [number, number, number, number][] = [];
      let node: Element | null = element;
      while (node) {
        const parsed = parse(getComputedStyle(node).backgroundColor);
        if (parsed && parsed[3] > 0) {
          stack.push(parsed);
          if (parsed[3] >= 1) break;
        }
        node = node.parentElement;
      }
      // Anything still translucent composites onto the document canvas.
      let base: [number, number, number, number] = [0, 0, 0, 1];
      const bodyColor = parse(getComputedStyle(document.body).backgroundColor);
      if (bodyColor && bodyColor[3] >= 1) base = bodyColor;
      for (let index = stack.length - 1; index >= 0; index -= 1) base = over(stack[index], base);
      return base;
    };
    const describe = (element: Element): string => {
      const tag = element.tagName.toLowerCase();
      const className = typeof element.className === "string" && element.className
        ? `.${element.className.trim().split(/\s+/).slice(0, 2).join(".")}`
        : "";
      return `${tag}${className}`;
    };

    const findings: Array<{
      text: string;
      selector: string;
      ratio: number;
      required: number;
      foreground: string;
      background: string;
    }> = [];
    const seen = new Set<string>();
    let inspected = 0;

    for (const element of document.querySelectorAll<HTMLElement>("body *")) {
      const ownText = [...element.childNodes]
        .filter((node) => node.nodeType === Node.TEXT_NODE)
        .map((node) => node.textContent ?? "")
        .join("")
        .trim();
      if (!ownText) continue;

      const style = getComputedStyle(element);
      if (style.visibility === "hidden" || style.display === "none") continue;
      if (Number.parseFloat(style.opacity) < 0.1) continue;
      const box = element.getBoundingClientRect();
      if (box.width < 1 || box.height < 1) continue;
      // Off-screen scroll content is still content; only skip clipped-away nodes.
      if (box.bottom < -2000 || box.top > 4000) continue;

      const foreground = parse(style.color);
      if (!foreground) continue;
      const background = backgroundOf(element);
      const composited = foreground[3] < 1 ? over(foreground, background) : foreground;

      inspected += 1;
      const size = Number.parseFloat(style.fontSize);
      const weight = Number.parseInt(style.fontWeight, 10) || 400;
      const isLarge = size >= 24 || (size >= 18.66 && weight >= 700);
      const required = isLarge ? 3 : 4.5;

      const lighter = Math.max(luminance(composited), luminance(background));
      const darker = Math.min(luminance(composited), luminance(background));
      const ratio = (lighter + 0.05) / (darker + 0.05);
      if (ratio >= required) continue;

      const selector = describe(element);
      const key = `${selector}|${ownText.slice(0, 40)}`;
      if (seen.has(key)) continue;
      seen.add(key);
      findings.push({
        text: ownText.slice(0, 60),
        selector,
        ratio: Math.round(ratio * 100) / 100,
        required,
        foreground: `rgb(${composited.slice(0, 3).map(Math.round).join(", ")})`,
        background: `rgb(${background.slice(0, 3).map(Math.round).join(", ")})`,
      });
    }
    return { inspected, findings };
  });
}

test.beforeEach(async ({ page }) => {
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toBeVisible();
  await openChatSurface(page);
});

for (const colorScheme of ["dark", "light"] as const) test(`meets AA text contrast on the chat surface and in Settings in ${colorScheme}`, async ({ page }, testInfo: TestInfo) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.emulateMedia({ colorScheme });
  await page.route("**/api/chat?list=threads", (route) => route.fulfill({
    json: { threads: [{ id: "contrast-fixture", title: "Contrast fixture", updatedAt: Date.now() }] },
  }));
  await page.route("**/api/chat?threadId=contrast-fixture&**", (route) => route.fulfill({
    json: [
      { id: "contrast-user", role: "user", parts: [{ type: "text", text: "Which details should we verify?" }] },
      { id: "contrast-reply", role: "assistant", parts: [{ type: "text", text: "## Review checklist\n\n- Reading order\n- Focus indicators\n- Muted labels" }] },
    ],
  }));
  await page.reload();
  await page.getByRole("button", { name: /^Contrast fixture/ }).click();
  await expect(page.getByRole("heading", { name: "Review checklist" })).toBeVisible();
  const chat = await measureContrast(page);
  await testInfo.attach("contrast-chat.json", { body: JSON.stringify(chat, null, 2), contentType: "application/json" });
  const minimumChatSamples = process.env.FUSION_WEB_CODE_WORKSPACE === "false" ? 25 : 30;
  expect(chat.inspected, "chat surface produced too few text nodes to be a real audit").toBeGreaterThan(minimumChatSamples);
  expect(chat.findings, `chat surface contrast failures: ${JSON.stringify(chat.findings, null, 2)}`).toEqual([]);

  await page.locator('.window-controls button[title="Open Settings"]').click();
  await expect(page.locator(".settings-hub")).toBeVisible();
  const settings = await measureContrast(page);
  await testInfo.attach("contrast-settings.json", { body: JSON.stringify(settings, null, 2), contentType: "application/json" });
  expect(settings.inspected, "settings produced too few text nodes to be a real audit").toBeGreaterThan(60);
  expect(settings.findings, `settings contrast failures: ${JSON.stringify(settings.findings, null, 2)}`).toEqual([]);
});

test("reflows without horizontal scrolling at 200% and 400% zoom", async ({ page }, testInfo: TestInfo) => {
  // A 1280 px layout viewed at 200% zoom exposes 640 CSS px; at 400%, 320 px.
  // WCAG 2.2 SC 1.4.10 requires content to reflow to 320 px without a second
  // scroll axis.
  for (const zoom of [{ label: "200%", width: 640, height: 400 }, { label: "400%", width: 320, height: 512 }]) {
    await page.setViewportSize({ width: zoom.width, height: zoom.height });
    await closeMobileDrawerIfOpen(page);

    const overflow = await page.evaluate(() => ({
      scrollWidth: document.documentElement.scrollWidth,
      clientWidth: document.documentElement.clientWidth,
    }));
    expect(overflow.scrollWidth, `${zoom.label} horizontal overflow`).toBeLessThanOrEqual(overflow.clientWidth + 1);

    // The primary action must survive the reflow, not merely avoid overflow.
    await expect(page.getByRole("textbox", { name: "Message Fusion" }), zoom.label).toBeVisible();
    await testInfo.attach(`reflow-${zoom.width}.png`, { body: await page.screenshot(), contentType: "image/png" });
  }
});

test("keeps focus visible and escapable across the primary keyboard path", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });

  // SC 2.4.7: every reachable control renders a non-color-only focus indicator.
  const withoutIndicator: string[] = [];
  for (let step = 0; step < 25; step += 1) {
    await page.keyboard.press("Tab");
    const focused = await page.evaluate(() => {
      const element = document.activeElement as HTMLElement | null;
      if (!element || element === document.body) return null;
      const style = getComputedStyle(element);
      const outlineWidth = Number.parseFloat(style.outlineWidth) || 0;
      const hasOutline = style.outlineStyle !== "none" && outlineWidth > 0;
      const hasShadow = style.boxShadow !== "none" && style.boxShadow.length > 0;
      const hasBorderCue = Number.parseFloat(style.borderWidth) > 0;
      return {
        tag: element.tagName.toLowerCase(),
        label: element.getAttribute("aria-label") ?? element.textContent?.trim().slice(0, 30) ?? "",
        indicated: hasOutline || hasShadow || hasBorderCue,
      };
    });
    if (focused && !focused.indicated) withoutIndicator.push(`${focused.tag} "${focused.label}"`);
  }
  expect(withoutIndicator, `controls without a visible focus indicator: ${withoutIndicator.join(", ")}`).toEqual([]);

  // SC 2.1.2: a dialog must not trap keyboard users.
  await page.locator('.window-controls button[title="Open Settings"]').click();
  await expect(page.locator(".settings-hub")).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(page.locator(".settings-hub")).not.toBeVisible();
});

test("moves focus into Settings and restores the exact opener on close", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  const opener = page.getByRole("button", { name: "Open Settings" }).first();

  // Safari intentionally does not focus pointer-activated buttons. Prevent the
  // browser's default pointer focus in Chromium to reproduce that contract and
  // prove Fusion explicitly records the real settings trigger.
  await page.getByRole("textbox", { name: "Message Fusion" }).focus();
  await page.evaluate(() => {
    document.addEventListener("mousedown", (event) => event.preventDefault(), {
      capture: true,
      once: true,
    });
  });
  await opener.click();

  const dialog = page.getByRole("dialog", { name: "Settings" });
  await expect(dialog).toBeVisible();
  await expect.poll(async () => dialog.evaluate((element) => element.contains(document.activeElement))).toBe(true);

  // WebKit may report the opener as focused for one frame and then move focus
  // back to the document root while completing aria-modal teardown. Native
  // Safari has produced this reset substantially later than Chromium, so
  // recreate the late reset and keep the bounded fallback under test.
  await page.evaluate(() => {
    document.body.tabIndex = -1;
    window.setTimeout(() => document.body.focus(), 800);
  });
  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();
  await page.waitForTimeout(1_700);
  await expect(opener).toBeFocused();
});

test("moves focus into the Command Deck and restores the exact opener on close", async ({ page }) => {
  const opener = page.getByRole("button", { name: "Open Command Deck" }).first();

  await opener.focus();
  await expect(opener).toBeFocused();
  await opener.press("Enter");

  const dialog = page.getByRole("dialog", { name: "Command palette" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("combobox")).toBeFocused();

  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();
  await expect(opener).toBeFocused();
});

test("moves focus into the pane manager and restores the exact opener on close", async ({ page }) => {
  const opener = page.getByRole("button", { name: "Arrange workspace panes" });

  await opener.focus();
  await expect(opener).toBeFocused();
  await opener.press("Enter");

  const dialog = page.getByRole("dialog", { name: "Workspace pane layout" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("button", { name: /Chat Conversation only/ })).toBeFocused();

  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();
  await expect(opener).toBeFocused();
});

test("moves focus into composer shortcuts and restores the exact opener on close", async ({ page }) => {
  const opener = page.getByRole("button", { name: "Keyboard shortcuts" });

  await opener.focus();
  await expect(opener).toBeFocused();
  await opener.press("Enter");

  const dialog = page.getByRole("dialog", { name: "Composer keyboard shortcuts" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("button", { name: "Close keyboard shortcuts" })).toBeFocused();

  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();
  await expect(opener).toBeFocused();
});

test("moves focus into the prompt context inspector and returns it to the composer", async ({ page }) => {
  await page.setViewportSize({ width: 650, height: 844 });
  const opener = page.getByRole("button", { name: "Inspect prompt context contributions" });
  await opener.press("Enter");

  const dialog = page.getByRole("dialog", { name: "Prompt context" });
  await expect(dialog.getByRole("button", { name: "Close context inspector" })).toBeFocused();
  const bounds = await dialog.boundingBox();
  expect(bounds?.x ?? -1).toBeGreaterThanOrEqual(0);
  expect((bounds?.x ?? 650) + (bounds?.width ?? 1)).toBeLessThanOrEqual(650);

  await page.keyboard.press("Escape");
  await expect(dialog).toHaveCount(0);
  await expect(opener).toBeFocused();
});

test("restores the Command Deck opener after a pointer-style dismissal", async ({ page }) => {
  const opener = page.getByRole("button", { name: "Open Command Deck" }).first();

  // Safari and embedded browser surfaces do not consistently move focus to a
  // button before dispatching its click. Exercise that path deliberately.
  await opener.evaluate((element) => (element as HTMLButtonElement).click());

  const dialog = page.getByRole("dialog", { name: "Command palette" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("combobox")).toBeFocused();

  await dialog.getByRole("button", { name: "Close command palette" }).click();
  await expect(dialog).not.toBeVisible();
  await expect(opener).toBeFocused();
});

test("keeps every surface inside synthetic landscape side insets", async ({ page }, testInfo: TestInfo) => {
  // Landscape on a notched phone reports nonzero left/right insets. The device
  // contract already covers top/bottom; this covers the horizontal pair.
  await page.setViewportSize({ width: 852, height: 393 });
  await page.locator("html").evaluate((element) => {
    element.style.setProperty("--safe-top", "0px");
    element.style.setProperty("--safe-right", "47px");
    element.style.setProperty("--safe-bottom", "21px");
    element.style.setProperty("--safe-left", "47px");
  });
  await closeMobileDrawerIfOpen(page);

  const geometry = await page.evaluate(() => {
    const composer = document.querySelector<HTMLElement>(".composer-box");
    const shell = document.querySelector<HTMLElement>(".fusion-shell");
    if (!composer || !shell) throw new Error("Shell contract elements are missing");
    return {
      scrollWidth: document.documentElement.scrollWidth,
      clientWidth: document.documentElement.clientWidth,
      composerLeft: composer.getBoundingClientRect().left,
      composerRight: composer.getBoundingClientRect().right,
      shellBottom: shell.getBoundingClientRect().bottom,
    };
  });

  expect(geometry.scrollWidth).toBeLessThanOrEqual(geometry.clientWidth + 1);
  expect(geometry.composerLeft, "composer must clear the left inset").toBeGreaterThanOrEqual(47);
  expect(geometry.composerRight, "composer must clear the right inset").toBeLessThanOrEqual(852 - 47);
  expect(Math.abs(geometry.shellBottom - 393)).toBeLessThanOrEqual(1);
  await testInfo.attach("landscape-side-insets.png", { body: await page.screenshot(), contentType: "image/png" });
});

test("keeps the essential mobile controls at least 44 by 44 CSS pixels", async ({ page }, testInfo: TestInfo) => {
  await page.setViewportSize({ width: 393, height: 852 });
  await closeMobileDrawerIfOpen(page);

  const undersized = await page.locator([
    ".window-nav button:visible",
    ".window-controls button:visible",
    ".composer-box button:visible",
  ].join(", ")).evaluateAll((elements) => elements.flatMap((element) => {
    const bounds = element.getBoundingClientRect();
    if (bounds.width >= 44 && bounds.height >= 44) return [];
    return [{
      label: element.getAttribute("aria-label")
        ?? element.getAttribute("title")
        ?? element.textContent?.trim().slice(0, 40)
        ?? element.tagName,
      width: Math.round(bounds.width * 10) / 10,
      height: Math.round(bounds.height * 10) / 10,
    }];
  }));

  expect(undersized, `essential mobile controls below 44px: ${JSON.stringify(undersized, null, 2)}`).toEqual([]);
  await testInfo.attach("mobile-touch-targets.png", { body: await page.screenshot(), contentType: "image/png" });
});

test.describe("forced colors", () => {
  test.use({ contextOptions: { forcedColors: "active" } });

  test("keeps focus and status boundaries visible without relying on authored color", async ({ page }, testInfo: TestInfo) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    expect(await page.evaluate(() => matchMedia("(forced-colors: active)").matches)).toBe(true);

    const settings = page.getByRole("button", { name: "Open Settings" }).first();
    await settings.focus();
    const focusStyle = await settings.evaluate((element) => {
      const style = getComputedStyle(element);
      return { outlineStyle: style.outlineStyle, outlineWidth: Number.parseFloat(style.outlineWidth) || 0 };
    });
    expect(focusStyle.outlineStyle).not.toBe("none");
    expect(focusStyle.outlineWidth).toBeGreaterThanOrEqual(2);

    await settings.press("Enter");
    const dialog = page.getByRole("dialog", { name: "Settings" });
    await expect(dialog).toBeVisible();
    const selectedScale = dialog.getByRole("radio", { checked: true }).first();
    const selectedStyle = await selectedScale.evaluate((element) => {
      const style = getComputedStyle(element);
      return { borderStyle: style.borderStyle, borderWidth: Number.parseFloat(style.borderWidth) || 0 };
    });
    expect(selectedStyle.borderStyle).not.toBe("none");
    expect(selectedStyle.borderWidth).toBeGreaterThanOrEqual(1);
    await testInfo.attach("forced-colors-settings.png", { body: await page.screenshot(), contentType: "image/png" });
  });
});

test.describe("reduced motion", () => {
  // Playwright 1.62 exposes reducedMotion through contextOptions rather than as
  // a top-level test option; setting it at the top level is silently ignored.
  test.use({ contextOptions: { reducedMotion: "reduce" } });

  test("neutralizes transitions and never auto-orbits the Memory Galaxy", async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    expect(
      await page.evaluate(() => matchMedia("(prefers-reduced-motion: reduce)").matches),
      "reduced-motion emulation did not reach the page",
    ).toBe(true);

    const animated = await page.evaluate(() => {
      const offenders: Array<{ selector: string; transition: string; animation: string }> = [];
      for (const element of document.querySelectorAll<HTMLElement>("body *")) {
        const style = getComputedStyle(element);
        const longest = (value: string): number =>
          Math.max(...value.split(",").map((part) => {
            const seconds = Number.parseFloat(part);
            return Number.isNaN(seconds) ? 0 : part.includes("ms") ? seconds : seconds * 1000;
          }), 0);
        const transition = longest(style.transitionDuration);
        const animation = longest(style.animationDuration);
        if (transition > 1 || animation > 1) {
          offenders.push({
            selector: element.tagName.toLowerCase() + (typeof element.className === "string" && element.className ? `.${element.className.trim().split(/\s+/)[0]}` : ""),
            transition: style.transitionDuration,
            animation: style.animationDuration,
          });
        }
      }
      return offenders.slice(0, 12);
    });
    expect(animated, `elements still animating under reduced motion: ${JSON.stringify(animated)}`).toEqual([]);

    await page.getByRole("button", { name: "Memory Galaxy" }).click();
    const galaxy = page.locator(".memory-galaxy-page");
    await expect(galaxy.getByRole("heading", { name: "Memory Galaxy" })).toBeVisible();

    // Auto-orbit is opt-in, and reduced-motion users must never receive camera
    // movement they did not request.
    const before = await galaxy.locator(".galaxy-node").first().boundingBox();
    await page.waitForTimeout(1200);
    const after = await galaxy.locator(".galaxy-node").first().boundingBox();
    expect(Math.abs((before?.x ?? 0) - (after?.x ?? 0)), "galaxy drifted under reduced motion").toBeLessThanOrEqual(1);
    expect(Math.abs((before?.y ?? 0) - (after?.y ?? 0)), "galaxy drifted under reduced motion").toBeLessThanOrEqual(1);
  });
});
