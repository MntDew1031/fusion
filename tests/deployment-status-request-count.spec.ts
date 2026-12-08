import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";
import { fixtureModel } from "../scripts/local-test-network.mjs";

const alternateModel = "fusion-alternate-model";

test("loading context overrides does not repeat the selected model status request", async ({ page }) => {
  let releaseOverrides!: () => void;
  const overridesReady = new Promise<void>((resolve) => { releaseOverrides = resolve; });
  const statusRequests: string[] = [];
  const statusPayload = {
    online: true,
    modelAvailable: true,
    model: `fixture/${fixtureModel}`,
    deploymentModelId: fixtureModel,
    selectedModelId: fixtureModel,
    models: [fixtureModel, alternateModel],
    catalog: [fixtureModel, alternateModel].map((id) => ({
      id, name: id, contextWindow: null, maxOutputTokens: null,
      supportsReasoning: null, supportsFunctionCalling: true, supportsVision: false,
    })),
  };
  await page.route((url) => url.pathname === "/api/provider-context-overrides", async (route) => {
    if (route.request().method() !== "GET") return route.fallback();
    await overridesReady;
    await route.fulfill({ json: { overrides: { [JSON.stringify(["server", fixtureModel])]: 48_000 } } });
  });
  await page.route((url) => url.pathname === "/api/status", async (route) => {
    statusRequests.push(new URL(route.request().url()).search);
    await route.fulfill({ json: statusPayload });
  });

  const selectedStatus = page.waitForResponse((response) =>
    new URL(response.url()).pathname === "/api/status"
      && new URL(response.url()).searchParams.get("modelId") === fixtureModel);
  await page.goto("/");
  await selectedStatus;
  releaseOverrides();

  const picker = page.locator('button[title^="Active model:"]');
  await picker.click();
  const models = page.getByRole("listbox", { name: "Available models" });
  await expect(models.getByRole("option", { name: /fusion-fixture-model.*48K.*set by you/i })).toBeVisible();
  // Give the effect scheduled by the override render time to fire before asserting absence.
  await page.waitForTimeout(250);
  expect(statusRequests.filter((search) => search === `?modelId=${fixtureModel}`)).toHaveLength(1);

  await models.getByRole("option", { name: /fusion-alternate-model/i }).click();
  await expect.poll(() => statusRequests.filter((search) => search === `?modelId=${alternateModel}`).length).toBe(1);
});
