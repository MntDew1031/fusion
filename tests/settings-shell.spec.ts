import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";

const codeWorkspaceEnabled = process.env.FUSION_WEB_CODE_WORKSPACE !== "false";
const codeSections = [
  ["governance", "Governance", "Extension revocation"],
  ["citations", "Citations", "Citation storage"],
  ["audit", "Audit", "Audit history"],
  ["budgets", "Budgets", "Model budgets"],
  ["shares", "Shares", "Shares and projects"],
] as const;

test("settings deep links respect the code workspace flag", async ({ page }) => {
  for (const [index, [route, section, heading]] of codeSections.entries()) {
    await page.goto(index === 0 ? `/settings/${route}` : `/?settings=${route}`);
    const dialog = page.locator("dialog.mac-settings-frame");
    await expect(dialog).toBeVisible();
    const sections = dialog.getByRole("navigation", { name: "Settings section" });
    const row = sections.getByRole("button", { name: section, exact: true, includeHidden: true });
    if (codeWorkspaceEnabled) {
      await expect(row).toHaveAttribute("aria-current", "page");
      await expect(dialog.getByRole("heading", { name: heading })).toBeVisible();
    } else {
      await expect(row).toHaveCount(0);
      await expect(dialog.getByRole("button", { name: "General", exact: true })).toHaveAttribute("aria-current", "page");
      await expect(dialog.getByRole("heading", { name: "Appearance" })).toBeVisible();
      await expect(sections.getByRole("button")).toHaveText([
        "General", "Account", "Models", "Memory", "Connected servers", "Skills", "MCP", "Workflows", "Status", "Admin",
      ]);
    }
  }
});

test("Status stays inside one Settings dialog and Escape restores its opener", async ({ page }) => {
  await page.goto("/");
  const opener = codeWorkspaceEnabled
    ? page.getByRole("button", { name: "Open Settings", exact: true }).first()
    : page.getByRole("navigation", { name: "Fusion" }).getByRole("button", { name: "Settings", exact: true });
  await opener.click();
  const dialog = page.locator("dialog.mac-settings-frame");
  await expect(dialog).toBeVisible();
  const status = dialog.getByRole("button", { name: "Status", exact: true });
  await expect(status).toBeVisible();
  await status.click();
  await expect(page.getByRole("dialog")).toHaveCount(1);
  await expect(dialog.getByRole("heading", { name: "Status", exact: true })).toBeVisible();
  const close = dialog.getByRole("button", { name: "Close settings", exact: true });
  await expect(close).toHaveCount(1);
  await close.focus();
  await page.keyboard.press("Shift+Tab");
  await expect.poll(() => dialog.evaluate((element) => element.contains(document.activeElement))).toBe(true);
  await page.keyboard.press("Tab");
  await expect(close).toBeFocused();
  await dialog.getByRole("button", { name: "Account", exact: true }).click();
  const edit = dialog.getByRole("button", { name: "Edit profile" });
  await edit.click();
  await expect(page.getByRole("dialog")).toHaveCount(1);
  await expect(dialog.getByRole("textbox", { name: "Display name" })).toBeFocused();
  await dialog.getByRole("button", { name: "Cancel", exact: true }).click();
  await expect(edit).toBeFocused();
  await dialog.getByRole("button", { name: "General", exact: true }).click();
  await expect(dialog.getByRole("heading", { name: "Appearance" })).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(dialog).toHaveCount(0);
  await expect(opener).toBeFocused();
});

test("phone Settings starts with a list and Back returns to the selected section", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto("/");
  const opener = codeWorkspaceEnabled
    ? page.getByRole("button", { name: "Open Settings", exact: true }).first()
    : page.getByRole("navigation", { name: "Fusion" }).getByRole("button", { name: "Settings", exact: true });
  await opener.click();
  const dialog = page.locator("dialog.mac-settings-frame");
  const sections = dialog.getByRole("navigation", { name: "Settings section" });
  const status = sections.getByRole("button", { name: "Status", exact: true });
  await expect(dialog.getByRole("heading", { name: "Appearance" })).toBeHidden();
  await expect(sections).toBeVisible();
  await status.click();
  await expect(sections).toBeHidden();
  await expect(dialog.getByRole("heading", { name: "Status", exact: true })).toBeVisible();
  const back = dialog.getByRole("button", { name: "Back to Settings sections" });
  await expect(back).toBeFocused();
  await back.click();
  await expect(sections).toBeVisible();
  await expect(status).toBeFocused();
});
