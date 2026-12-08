import { expect } from "@playwright/test";
import { test } from "./local-network-fixture";

test("hosted workspace lists metadata, confirms restore, and refreshes Undo", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  const checkpoint = { id: "fixture-edit", label: "Before reviewed edit", createdAt: 1, undo: false, fileCount: 1 };
  const undo = { id: "fixture-undo", label: "Before restore", createdAt: 2, undo: true, fileCount: 1 };
  const attempts: Array<{ action: string; checkpointId: string; connectionId: string; workspaceRoot: string }> = [];
  let hostedCheckpoints = [checkpoint];
  let content = "fixture after edit";
  let conflict = true;
  await page.addInitScript(() => {
    const prefix = "fusion-account:fusion-local-owner:";
    window.localStorage.setItem(`${prefix}fusion-workspace-preference`, JSON.stringify({ mode: "server", connectionId: "mounted" }));
    window.localStorage.setItem("fusion-ide-open", "true");
    window.localStorage.setItem(`${prefix}fusion-workspace-checkpoints`, JSON.stringify([{
      id: "legacy-mounted", label: "Legacy mounted snapshot", createdAt: 1, source: "agent", activePath: "fixture.txt",
      workspaceKey: "server-mounted", files: [{ path: "fixture.txt", language: "plaintext", content: "legacy marker", version: 1 }],
    }]));
  });
  await page.route("**/api/workspace", async (route) => {
    if (route.request().method() === "GET") {
      await route.fulfill({ json: {
        enabled: true, connectionId: "mounted", connectionKind: "mounted", workspaceRoot: ".", label: "Fixture hosted workspace",
        files: [{ path: "fixture.txt", language: "plaintext", content, version: 1 }], hostedCheckpoints,
      } });
      return;
    }
    const attempt = route.request().postDataJSON();
    attempts.push(attempt);
    if (conflict) {
      await route.fulfill({ status: 409, json: { error: "Restore conflict. A file changed again." } });
      return;
    }
    content = attempt.checkpointId === checkpoint.id ? "fixture before edit" : "fixture after edit";
    hostedCheckpoints = [undo, checkpoint];
    await route.fulfill({ json: { checkpoint: undo } });
  });

  await page.goto("/?settings=vault");
  const vault = page.getByRole("dialog", { name: "Workspace Vault" });
  await expect(vault.getByText(checkpoint.label)).toBeVisible();
  await expect(vault.getByText("Legacy mounted snapshot")).toHaveCount(0);
  await expect(vault.getByRole("button", { name: "Create checkpoint" })).toHaveCount(0);
  await expect.poll(() => page.evaluate(() => {
    const saved = JSON.parse(window.localStorage.getItem("fusion-account:fusion-local-owner:fusion-workspace-checkpoints") ?? "[]");
    return saved.map(({ id }: { id: string }) => id);
  })).toEqual(["legacy-mounted"]);

  const restore = vault.getByRole("button", { name: "Restore", exact: true });
  page.once("dialog", async (dialog) => {
    expect(dialog.message()).toContain("Restore this checkpoint?");
    await dialog.dismiss();
  });
  await restore.click();
  expect(attempts).toEqual([]);

  page.once("dialog", (dialog) => dialog.accept());
  await restore.click();
  await expect(vault.getByRole("alert")).toHaveText("Restore conflict. A file changed again.");
  await expect(vault.getByRole("button", { name: "Undo", exact: true })).toHaveCount(0);

  conflict = false;
  page.once("dialog", (dialog) => dialog.accept());
  await restore.click();
  const undoButton = vault.getByRole("button", { name: "Undo", exact: true });
  await expect(undoButton).toBeEnabled();
  await expect(vault.getByRole("alert")).toHaveCount(0);
  page.once("dialog", async (dialog) => {
    expect(dialog.message()).toContain("Undo this restore?");
    await dialog.accept();
  });
  await undoButton.click();
  await expect(page.getByText("Restore undone.", { exact: true })).toBeVisible();

  await vault.getByRole("button", { name: "Close Workspace Vault" }).click();
  const editor = page.locator(".monaco-editor .view-lines");
  await editor.click();
  await page.keyboard.press("End");
  await page.keyboard.insertText(" local draft");
  await expect(editor).toContainText("local draft");
  await page.getByTitle("Explorer", { exact: true }).click();
  await page.getByRole("button", { name: "Open Workspace Vault" }).click();
  page.once("dialog", (dialog) => dialog.accept());
  await restore.click();
  await expect(vault.getByRole("alert")).toHaveText("Save or discard your unsaved editor changes before restoring a checkpoint.");
  await vault.getByRole("button", { name: "Close Workspace Vault" }).click();
  await expect(editor).toContainText("local draft");

  expect(attempts).toEqual([checkpoint.id, checkpoint.id, undo.id].map((checkpointId) => ({
    action: "restore", checkpointId, connectionId: "mounted", workspaceRoot: ".",
  })));
});
