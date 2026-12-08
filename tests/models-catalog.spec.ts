import { expect, type Page } from "@playwright/test";
import path from "node:path";
import { test } from "./local-network-fixture";

const modelPicker = (page: Page) => page.locator('button[title^="Active model:"]');
const modelList = (page: Page) => page.getByRole("listbox", { name: "Available models" });
const openModels = async (page: Page) => {
  const titlebarSettings = page.getByRole("button", { name: "Open Settings" }).first();
  if (await titlebarSettings.isVisible()) await titlebarSettings.click();
  else await page.getByRole("button", { name: "Settings", exact: true }).first().click();
  await page.getByRole("dialog", { name: "Settings", exact: true })
    .getByRole("button", { name: "Models", exact: true }).click();
};

test.skip(process.env.FUSION_TEST_MODEL_CATALOG !== "1", "Requires the guarded model catalog fixture.");

test("provider sizes, unknown size, override and model abilities reach Chat", async ({ page, request }) => {
  const empty = await request.patch("/api/provider-context-overrides", {
    data: { mode: "server", baseUrl: "", modelId: "fixture-unknown", contextWindowTokens: null },
  });
  // The baseline has no settings API. Reach the visual regression assertion.
  if (!empty.ok()) expect(empty.status()).toBe(404);
  await page.goto("/");
  await modelPicker(page).click();
  await expect(modelList(page).getByRole("option", { name: /Fixture Reasoning.*131K/ })).toBeVisible();
  await expect(modelList(page).getByRole("option", { name: /fixture-unknown.*unknown/i })).toBeVisible();
  await modelList(page).getByRole("option", { name: /fixture-unknown/i }).click();
  await openModels(page);
  await page.getByRole("spinbutton", { name: "Context size override" }).fill("48000");
  await Promise.all([
    page.waitForResponse((response) => response.url().endsWith("/api/provider-context-overrides")
      && response.request().method() === "PATCH" && response.ok()),
    page.getByRole("button", { name: "Save provider" }).click(),
  ]);
  await page.reload();
  await modelPicker(page).click();
  await expect(modelList(page).getByRole("option", { name: /fixture-unknown.*48K.*set by you/i })).toBeVisible();
  await modelList(page).getByRole("option", { name: /fixture-unknown/i }).click();
  await expect(page.getByRole("meter", { name: "Context used" })).toHaveAttribute("max", "36000");
  await modelPicker(page).click();
  await modelList(page).getByRole("option", { name: /Fixture Text Only/ }).click();
  await expect(page.getByRole("meter", { name: "Context used" })).toHaveAttribute("max", "14336");
  await expect(page.getByText(/tools and the browser agent will not work/i)).toHaveCount(1);
  await modelPicker(page).click();
  await expect(page.getByRole("checkbox", { name: "Show model reasoning" })).toHaveCount(0);
  await page.getByRole("combobox", { name: "Search or enter a model ID" }).press("Escape");

  const textbox = page.getByRole("textbox", { name: "Message Fusion" });
  await textbox.fill("Reply through the guarded text-only fixture.");
  await page.getByRole("button", { name: "Send message" }).click();
  await expect(page.locator(".message-row.assistant").last()).toContainText("The fixture reply.");
  await expect(page.getByText(/tools and the browser agent will not work/i)).toHaveCount(1);
});

for (const theme of ["dark", "light"] as const) {
  for (const width of [1440, 390]) {
    test(`model catalog evidence ${theme} ${width}`, async ({ page, request }) => {
      const evidence = process.env.FUSION_MODEL_SCREENSHOTS;
      test.skip(!evidence, "Run only when saving model catalog evidence.");
      await page.setViewportSize({ width, height: 900 });
      await page.emulateMedia({ colorScheme: theme });
      const modelId = "fixture-unknown";
      const write = await request.patch("/api/provider-context-overrides", {
        data: { mode: "server", baseUrl: "", modelId, contextWindowTokens: 48_000 },
      });
      expect(write.ok()).toBe(true);
      const status = await request.get("/api/status");
      expect(status.ok()).toBe(true);
      const catalog = await status.json();
      const save = (name: string) => page.screenshot({ path: path.join(evidence!, `${name}-${theme}-${width}.png`), animations: "disabled" });
      await page.goto("/");
      await modelPicker(page).click();
      const reasoning = modelList(page).getByRole("option", { name: /Fixture Reasoning.*131K/ });
      await expect(reasoning).toBeVisible();
      await save("picker");
      await modelList(page).getByRole("option", { name: /fixture-unknown.*48K/i }).click();
      await openModels(page);
      await expect(page.getByRole("spinbutton", { name: "Context size override" })).toHaveValue("48000");
      await save("override");
      const cancel = page.getByRole("button", { name: "Cancel", exact: true });
      if (await cancel.isVisible()) await cancel.click();
      else await page.getByRole("button", { name: "Close settings", exact: true }).click();
      await page.getByRole("button", { name: "Inspect prompt context contributions" }).click();
      await expect(page.getByRole("meter", { name: "Context used" })).toHaveAttribute("max", "36000");
      await save("context");

      // The catalog integration test exercises a real fake-upstream outage.
      // Pin the outage timestamp here so evidence is repeatable across viewports.
      await page.route((url) => url.pathname === "/api/status", (route) => route.fulfill({
        json: { ...catalog, stale: true, online: false, lastUpdated: "2026-11-13T12:00:00.000Z" },
      }));
      await page.reload();
      await modelPicker(page).click();
      await expect(page.getByText(/last updated/i)).toBeVisible();
      await expect(page.getByText(/provider offline/i)).toBeVisible();
      await expect(modelList(page).getByRole("option", { name: /fixture-unknown/i })).toHaveAttribute("aria-selected", "true");
      await save("stale");
    });
  }
}
