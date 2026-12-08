import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";
import type { ConnectedServersPayload } from "../src/lib/connected-servers-types";

test.skip(process.env.FUSION_WEB_CODE_WORKSPACE !== "false", "Run against the companion server.");

async function stubCleanProfile(page: import("@playwright/test").Page) {
  const servers: ConnectedServersPayload = {
    selection: "all",
    servers: [{ id: "a".repeat(64), kind: "local", label: "This server", archived: false,
      canDisconnect: false, memoryCount: 0, chatCount: 0 }],
    pairingScope: "b".repeat(64),
    chatSyncEnabled: false,
    canAddServer: false,
    connectionsUnavailable: false,
    defaultWorkspaceId: null,
    defaultWorkspaceLabel: "This server",
    defaultFolderOptions: [],
  };
  await page.route((url) => url.pathname === "/api/status", (route) => route.fulfill({ json: {
    online: true, model: "fixture-phone-model", modelAvailable: true,
  } }));
  await page.route("**/api/connected-servers**", (route) => route.fulfill({ json: servers }));
}

test("mobile drawer opens the existing pairing form in two taps", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await stubCleanProfile(page);
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toHaveAttribute("data-hydrated", "true");
  await page.getByRole("button", { name: "Toggle navigation" }).click();
  const drawer = page.locator(".app-sidebar");
  await expect(drawer).toBeVisible();
  await drawer.getByRole("button", { name: "Connect a server" }).click();

  await expect(drawer).toBeHidden();
  const settings = page.getByRole("dialog", { name: "Connected servers", exact: true });
  await expect(settings).toBeVisible();
  await expect(settings.getByRole("form", { name: "Pair a control node" })).toBeVisible();
  await expect(settings.getByLabel("Server address")).toBeFocused();
  await expect(settings.getByLabel("Pairing code")).toHaveAttribute("placeholder", "ABC123");
  await expect(settings.getByRole("button", { name: "Pair server" })).toBeVisible();
  await settings.getByRole("button", { name: "Cancel" }).click();
  await expect(settings.getByText("No servers paired yet. Add one with its address and six-character code.")).toBeVisible();
});

test("desktop sidebar hides the mobile shortcut", async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 800 });
  await stubCleanProfile(page);
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toHaveAttribute("data-hydrated", "true");
  await expect(page.locator(".app-sidebar").getByRole("button", { name: "Connect a server" })).toBeHidden();
});
