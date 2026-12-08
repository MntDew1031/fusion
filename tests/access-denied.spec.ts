import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";

test("renders a private, responsive recovery surface without workspace data", async ({ page }) => {
  await page.goto("/access-denied");
  await expect(page.getByRole("heading", { name: "This workspace is private." })).toBeVisible();
  await expect(page.getByRole("link", { name: "Sign in again" })).toHaveAttribute("href", "/sign-in");
  await expect(page.locator(".fusion-shell")).toHaveCount(0);
  await expect(page.getByText("No workspace data was loaded.")).toBeVisible();
  await expect(page.locator(".access-denied-card [role=alert]")).toContainText("session expired");

  for (const viewport of [{ width: 375, height: 667 }, { width: 1440, height: 900 }]) {
    await page.setViewportSize(viewport);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(viewport.width);
    expect(await page.locator(".access-denied-action").evaluate((element) => element.getBoundingClientRect().height)).toBeGreaterThanOrEqual(44);
  }
});
