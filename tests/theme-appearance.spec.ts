import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";
import { THEME_STORAGE_KEY } from "../src/lib/theme";

const lightCanvas = "rgb(255, 255, 255)";
const darkCanvas = "rgb(24, 24, 24)";

for (const { stored, system, expected } of [
  { stored: null, system: "light", expected: lightCanvas },
  { stored: null, system: "dark", expected: darkCanvas },
  { stored: "system", system: "dark", expected: darkCanvas },
  { stored: "light", system: "dark", expected: lightCanvas },
  { stored: "dark", system: "light", expected: darkCanvas },
] as const) {
  test(`first styled frame uses ${stored ?? "default"} appearance with a ${system} system`, async ({ page }) => {
    await page.emulateMedia({ colorScheme: system });
    // The pre-hydration path must work even if none of the application JS runs.
    await page.route(/\/_next\/static\/.*\.js(?:\?|$)/, (route) => route.abort());
    await page.addInitScript(({ key, value }) => {
      if (value !== null) localStorage.setItem(key, value);
      const samples: string[] = [];
      Object.defineProperty(window, "fusionThemeSamples", { value: samples });
      function sampleBeforePaint() {
        if (document.body && getComputedStyle(document.documentElement).getPropertyValue("--spectrum-canvas")) {
          samples.push(getComputedStyle(document.body).backgroundColor);
        }
        if (samples.length < 3) requestAnimationFrame(sampleBeforePaint);
      }
      requestAnimationFrame(sampleBeforePaint);
    }, { key: THEME_STORAGE_KEY, value: stored });

    await page.goto("/");
    await expect.poll(() => page.evaluate(() => Reflect.get(window, "fusionThemeSamples")))
      .toEqual([expected, expected, expected]);
  });
}

test("Settings remembers a browser appearance and System follows OS changes", async ({ page }) => {
  await page.emulateMedia({ colorScheme: "dark" });
  await page.goto("/");
  const openSettings = page.locator(".workspace-icon-rail").getByRole("button", { name: "Settings", exact: true });
  await openSettings.click();
  const appearance = page.getByRole("combobox", { name: "Appearance", exact: true });
  const body = page.locator("body");
  await expect(appearance).toHaveValue("system");
  await expect(body).toHaveCSS("background-color", darkCanvas);

  await appearance.selectOption("light");
  await expect(body).toHaveCSS("background-color", lightCanvas);
  await page.reload();
  await expect(body).toHaveCSS("background-color", lightCanvas);
  await openSettings.click();
  await expect(appearance).toHaveValue("light");

  await appearance.selectOption("dark");
  await page.emulateMedia({ colorScheme: "light" });
  await expect(body).toHaveCSS("background-color", darkCanvas);
  await appearance.selectOption("system");
  await expect(body).toHaveCSS("background-color", lightCanvas);
  await page.emulateMedia({ colorScheme: "dark" });
  await expect(body).toHaveCSS("background-color", darkCanvas);
});
