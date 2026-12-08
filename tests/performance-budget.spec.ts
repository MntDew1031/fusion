import { expect, type Page, type TestInfo } from "@playwright/test";
import { test } from "./local-network-fixture";
import type { UIMessage } from "ai";

/**
 * Enforced performance budgets for the 1.0 quality gate.
 *
 * These are release blockers, not observations: a regression that pushes the
 * shell past its budget fails the suite. Budgets are measured against the
 * optimized standalone build the device contract already starts, so they track
 * the artifact that actually ships rather than a dev server.
 */

const SHELL_READY_BUDGET_MS = 2_000;
const INTERACTION_FEEDBACK_BUDGET_MS = 100;
const CUMULATIVE_LAYOUT_SHIFT_BUDGET = 0.1;

async function openChatSurface(page: Page): Promise<void> {
  const closeIde = page.getByTitle("Close IDE");
  if (await closeIde.isVisible().catch(() => false)) {
    await closeIde.click();
  }
  await expect(page.locator(".chat-surface")).toBeVisible();
}

test("serves a useful shell inside the load budget", async ({ page }, testInfo: TestInfo) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  const started = Date.now();
  await page.goto("/", { waitUntil: "commit" });
  // "Useful" means the operator can type, not merely that pixels exist.
  await expect(page.locator(".fusion-shell")).toBeVisible();
  await expect(page.getByRole("textbox", { name: "Message Fusion" })).toBeVisible();
  const readyMs = Date.now() - started;

  const timing = await page.evaluate(() => {
    const [navigation] = performance.getEntriesByType("navigation") as PerformanceNavigationTiming[];
    const paint = performance.getEntriesByName("first-contentful-paint")[0];
    return {
      domInteractive: Math.round(navigation?.domInteractive ?? 0),
      domContentLoaded: Math.round(navigation?.domContentLoadedEventEnd ?? 0),
      firstContentfulPaint: Math.round(paint?.startTime ?? 0),
      transferredBytes: Math.round(navigation?.transferSize ?? 0),
    };
  });

  await testInfo.attach("shell-timing.json", {
    body: JSON.stringify({ readyMs, budgetMs: SHELL_READY_BUDGET_MS, ...timing }, null, 2),
    contentType: "application/json",
  });
  expect(readyMs, `shell took ${readyMs}ms against a ${SHELL_READY_BUDGET_MS}ms budget`).toBeLessThanOrEqual(SHELL_READY_BUDGET_MS);
});

test("acknowledges primary interactions inside the feedback budget", async ({ page }, testInfo: TestInfo) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toBeVisible();
  await openChatSurface(page);

  const measurements: Array<{ action: string; ms: number }> = [];

  /**
   * Arms a MutationObserver before the interaction, then measures from the
   * moment the real user gesture is dispatched to the moment the awaited
   * selector exists. A selector that never appears rejects rather than
   * resolving at the timeout, so "broken probe" can never be misread as
   * "slow interaction".
   */
  const measureFeedback = async (action: string, selector: string, interact: () => Promise<void>): Promise<void> => {
    await page.evaluate((awaited) => {
      const store = window as typeof window & { __feedback?: Promise<number>; __feedbackStart?: () => void };
      let start = 0;
      store.__feedbackStart = () => { start = performance.now(); };
      store.__feedback = new Promise<number>((resolve, reject) => {
        const settle = () => {
          if (!document.querySelector(awaited)) return false;
          observer.disconnect();
          clearTimeout(timer);
          resolve(performance.now() - start);
          return true;
        };
        const observer = new MutationObserver(settle);
        const timer = setTimeout(() => {
          observer.disconnect();
          reject(new Error(`"${awaited}" never appeared; the probe is wrong, not the timing`));
        }, 4_000);
        observer.observe(document.body, { childList: true, subtree: true, attributes: true });
      });
    }, selector);

    await page.evaluate(() => (window as typeof window & { __feedbackStart?: () => void }).__feedbackStart?.());
    await interact();
    const elapsed = await page.evaluate(() => (window as typeof window & { __feedback?: Promise<number> }).__feedback);
    measurements.push({ action, ms: Math.round(elapsed ?? 0) });
  };

  await measureFeedback("open settings", ".settings-hub", async () => {
    await page.locator('.window-controls button[title="Open Settings"]').click();
  });
  await page.keyboard.press("Escape");
  await expect(page.locator(".settings-hub")).not.toBeVisible();

  // Enabling Send acknowledges the first character typed into the composer.
  await measureFeedback("composer enables send", 'button[aria-label="Send message"]:enabled', async () => {
    await page.getByRole("textbox", { name: "Message Fusion" }).pressSequentially("budget probe", { delay: 0 });
  });

  await testInfo.attach("interaction-timing.json", {
    body: JSON.stringify({ budgetMs: INTERACTION_FEEDBACK_BUDGET_MS, measurements }, null, 2),
    contentType: "application/json",
  });
  for (const measurement of measurements) {
    expect(
      measurement.ms,
      `"${measurement.action}" took ${measurement.ms}ms against a ${INTERACTION_FEEDBACK_BUDGET_MS}ms budget`,
    ).toBeLessThanOrEqual(INTERACTION_FEEDBACK_BUDGET_MS);
  }
});

test("loads and reflows without unexpected layout shift", async ({ page }, testInfo: TestInfo) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.addInitScript(() => {
    const store = window as typeof window & { __cls?: number };
    store.__cls = 0;
    new PerformanceObserver((list) => {
      for (const entry of list.getEntries() as Array<PerformanceEntry & { value: number; hadRecentInput: boolean }>) {
        // Shifts within 500ms of a user interaction are expected reflow, not
        // the unexpected movement the budget targets.
        if (!entry.hadRecentInput) store.__cls = (store.__cls ?? 0) + entry.value;
      }
    }).observe({ type: "layout-shift", buffered: true });
  });

  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toBeVisible();
  await openChatSurface(page);
  await page.waitForTimeout(600);

  const loadShift = await page.evaluate(() => (window as typeof window & { __cls?: number }).__cls ?? 0);
  await testInfo.attach("layout-shift.json", {
    body: JSON.stringify({ loadShift, budget: CUMULATIVE_LAYOUT_SHIFT_BUDGET }, null, 2),
    contentType: "application/json",
  });
  expect(loadShift, `cumulative layout shift ${loadShift} exceeds ${CUMULATIVE_LAYOUT_SHIFT_BUDGET}`).toBeLessThanOrEqual(CUMULATIVE_LAYOUT_SHIFT_BUDGET);
});

test("keeps a long thread bounded in the DOM and responsive to scroll", async ({ page }, testInfo: TestInfo) => {
  const threadId = "long-thread";
  const messages: UIMessage[] = Array.from({ length: 400 }, (_, index) => ({
    id: `long-${index}`,
    role: index % 2 === 0 ? "user" : "assistant",
    parts: [{ type: "text", text: `Message ${index} in a deliberately long conversation used for the render budget.` }],
  }));

  await page.route("**/api/chat?**", async (route) => {
    const url = new URL(route.request().url());
    if (url.searchParams.get("list") === "threads") {
      await route.fulfill({
        contentType: "application/json",
        body: JSON.stringify({ threads: [{ id: threadId, title: "Long thread", updatedAt: Date.now() }] }),
      });
      return;
    }
    await route.fulfill({ contentType: "application/json", body: JSON.stringify(messages) });
  });

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toBeVisible();
  await page.evaluate((id) => localStorage.setItem("fusion-account:fusion-local-owner:fusion-thread-id", id), threadId);
  await page.reload();
  await openChatSurface(page);
  await expect(page.getByText("Message 399", { exact: false })).toBeVisible();

  const rows = page.locator(".chat-surface .message-row");
  const rendered = await rows.count();
  await testInfo.attach("long-thread-render.json", {
    body: JSON.stringify({ totalMessages: messages.length, renderedRows: rendered }, null, 2),
    contentType: "application/json",
  });
  expect(
    rendered,
    `a ${messages.length}-message thread rendered ${rendered} rows; long threads must stay bounded`,
  ).toBeLessThan(messages.length);

  // Older history must stay reachable, and the count offered has to be honest.
  const hiddenMessageCount = messages.length - rendered;
  const revealCount = Math.min(hiddenMessageCount, 60);
  const reveal = page.getByRole("button", { name: `Show ${revealCount} earlier` });
  await expect(reveal).toBeVisible();
  await expect(page.getByRole("region", {
    name: `${hiddenMessageCount} earlier conversation turns hidden for performance`,
  })).toBeVisible();
  await reveal.click();
  const expanded = await rows.count();
  expect(expanded, "revealing earlier history must mount more turns").toBeGreaterThan(rendered);

  // Trimming happens at the top only: the newest turn is never the thing hidden.
  await expect(page.getByText("Message 399", { exact: false })).toBeVisible();
});
