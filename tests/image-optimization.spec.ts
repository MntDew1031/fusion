import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";

const avatarPath = "/icons/fusion-192.png";

test("profile avatars render directly with the Next image optimizer disabled", async ({ page, request }) => {
  await page.goto("/settings/profile");
  const avatarUrl = new URL(avatarPath, page.url()).href;
  const settings = page.getByRole("dialog");
  await settings.getByRole("button", { name: "Edit profile", exact: true }).click();
  await settings.getByRole("textbox", { name: "Avatar URL" }).fill(avatarUrl);
  await settings.getByRole("button", { name: "Save profile", exact: true }).click();

  const avatar = settings.locator(".profile-avatar img");
  await expect(avatar).toBeVisible();
  await expect(avatar).toHaveJSProperty("currentSrc", avatarUrl);
  await expect(avatar).toHaveJSProperty("naturalWidth", 192);

  const optimizer = await request.get("/_next/image", {
    params: { url: avatarPath, w: 64, q: 75 },
  });
  expect(optimizer.status()).toBe(404);
});
