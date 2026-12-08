import { expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { test } from "./local-network-fixture";
import type { ConnectedServersPayload } from "../src/lib/connected-servers-types";

test.skip(process.env.FUSION_WEB_CODE_WORKSPACE !== "false", "Run against the companion server.");

test("Connected servers uses readable places, updates Memory, and confirms disconnect and deletion", async ({ page }, testInfo) => {
  const sshKey = "server-ssh-11111111-1111-4111-8111-111111111111";
  const archivedKey = "server-ssh-22222222-2222-4222-8222-222222222222";
  const localId = "a".repeat(64);
  const sshId = "b".repeat(64);
  const archivedId = "c".repeat(64);
  const nestedFolderId = "d".repeat(64);
  const data: ConnectedServersPayload = {
    servers: [
      { id: localId, kind: "local", label: "fixture.fusion.test", archived: false, canDisconnect: false, memoryCount: 3, chatCount: 2 },
      { id: sshId, kind: "ssh", label: "example-compute-5 · saved", host: "fixture@example-compute-5.test", archived: false, canDisconnect: true, memoryCount: 1, status: "unknown", statusReason: "Connection has not been checked." },
      { id: archivedId, kind: "archived", label: "example-compute-5 · previous", archived: true, canDisconnect: false, memoryCount: 4, deleteState: "e".repeat(64) },
    ],
    selection: sshId,
    defaultWorkspaceId: sshId,
    defaultWorkspaceLabel: "example-compute-5 · saved",
    defaultFolderOptions: [{ id: nestedFolderId, label: "Design server / Design" }],
    canAddServer: false,
    chatSyncEnabled: true,
    connectionsUnavailable: false,
  };
  let defaultFolder = "workspaces/" + sshId;
  const actions: string[] = [];
  const exportedNotes = { kind: "fusion.memory-vault", documents: [{ path: `workspaces/${archivedId}/brief.md`, content: "Archived fixture note." }] };
  await page.route((url) => url.pathname === "/api/status", (route) => route.fulfill({ json: { online: true, model: "fusion-fixture-model", modelAvailable: true } }));
  await page.route("**/api/connected-servers**", async (route) => {
    if (route.request().method() === "POST") {
      const { action, id, label, confirmation, expectedState } = route.request().postDataJSON() as { action: string; id: string; label?: string; confirmation?: string; expectedState?: string };
      expect(id === sshId || id === archivedId || (action === "default" && id === nestedFolderId)).toBe(true);
      actions.push(action);
      if (action === "export") {
        expect(id).toBe(archivedId);
        await route.fulfill({ json: exportedNotes });
        return;
      }
      if (action === "delete") {
        expect(id).toBe(archivedId);
        expect(confirmation).toBe("DELETE");
        expect(expectedState).toBe("e".repeat(64));
        data.servers = data.servers.filter((server) => server.id !== id);
      }
      const ssh = data.servers[1];
      if (action === "rename" && label) ssh.label = label;
      if (action === "archive") ssh.archived = true;
      if (action === "restore") ssh.archived = false;
      if (action === "default") {
        defaultFolder = "workspaces/" + sshId + (id === nestedFolderId ? "/Design" : "");
        data.defaultWorkspaceId = id;
        data.defaultWorkspaceLabel = id === nestedFolderId ? "Design server / Design" : ssh.label;
      }
      if (action === "disconnect") data.servers[1] = {
        id: sshId, kind: "archived", label: ssh.label, archived: true, canDisconnect: false, memoryCount: 1,
      };
    }
    await route.fulfill({ json: data });
  });
  await page.route("**/api/memory-vault**", (route) => route.fulfill({ json: {
    workspaceKey: sshId,
    defaultWriteFolder: defaultFolder,
    inventory: [
      { path: "workspaces/" + sshId + "/brief.md", size: 12, updatedAt: 1, hash: "a".repeat(64) },
    ],
    directories: ["workspaces/" + sshId + "/Design"],
    loaded: [],
    truncated: false,
    config: { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: defaultFolder },
    workspaces: [
      { key: sshId, serverId: sshId, serverLabel: data.servers[1].label, label: data.servers[1].label, kind: data.servers[1].kind, connected: !data.servers[1].archived, memoryCount: 1 },
    ],
  } }));

  await page.goto("/");
  const rail = page.getByRole("navigation", { name: "Fusion", exact: true });
  const openServers = async () => {
    await rail.getByRole("button", { name: "Settings", exact: true }).click();
    await page.getByRole("button", { name: "Connected servers", exact: true }).click();
  };
  await openServers();
  const dialog = page.getByRole("dialog", { name: "Connected servers", exact: true });
  await expect(dialog.getByText("Chats sync with the Fusion Mac app, and notes stay on this server.", { exact: true })).toBeVisible();
  const list = dialog.getByRole("list", { name: "Server locations" });
  const local = list.getByRole("listitem").filter({ has: page.getByText("This server", { exact: true }) });
  await expect(local).toContainText("fixture.fusion.test");
  await expect(local).toContainText("3 notes");
  await expect(local).toContainText("2 chats");
  await expect(list.getByRole("listitem").filter({ hasText: "example-compute-5 · previous" })).toContainText("4 notes");
  const ssh = list.getByRole("listitem").filter({ hasText: /example-compute-5 · saved|Design server/ });
  await expect(ssh).toContainText("fixture@example-compute-5.test");
  await expect(ssh).toContainText("1 note");
  await expect(ssh.getByRole("button", { name: "Delete permanently", exact: true })).toHaveCount(0);
  await ssh.getByRole("button", { name: "Rename" }).click();
  await ssh.getByRole("textbox", { name: "Display name" }).fill("Design server");
  await ssh.getByRole("button", { name: "Save name" }).click();
  await expect(ssh).toContainText("Design server");
  await ssh.getByRole("button", { name: "Archive", exact: true }).click();
  await ssh.getByRole("button", { name: "Restore", exact: true }).click();
  await page.getByLabel("Agent writes notes to").selectOption(sshId);
  await expect.poll(() => actions).toEqual(["rename", "archive", "restore", "default"]);
  await page.keyboard.press("Escape");

  await rail.getByRole("button", { name: "Memory", exact: true }).click();
  await expect(page.getByRole("combobox", { name: "Automatic context for" })).toHaveCount(0);
  const editorDefault = page.locator(".memory-editor-empty");
  await expect(editorDefault.getByText("Agent default folder", { exact: true })).toBeVisible();
  await expect(editorDefault.getByText("Design server", { exact: true })).toBeVisible();
  await expect(page.locator("body")).not.toContainText(sshKey);
  await expect(page.locator("body")).not.toContainText(archivedKey);

  await openServers();
  const defaultFolderPicker = page.getByLabel("Agent writes notes to");
  await defaultFolderPicker.selectOption({ label: "Design server / Design" });
  await expect(defaultFolderPicker).toHaveValue(nestedFolderId);
  await page.keyboard.press("Escape");
  await expect(editorDefault.getByText("Design server / Design", { exact: true })).toBeVisible();

  await openServers();
  await ssh.getByRole("button", { name: "Disconnect", exact: true }).click();
  await expect(ssh).toContainText("Your notes are kept in an archived workspace.");
  expect(actions).not.toContain("disconnect");
  await ssh.getByRole("button", { name: "Confirm disconnect" }).click();
  await expect(ssh).toContainText("Archived workspace");
  await expect(ssh).toContainText("1 note");
  await expect(ssh.getByRole("button", { name: "Disconnect", exact: true })).toHaveCount(0);
  await expect(list).not.toContainText(sshKey);
  expect(actions.at(-1)).toBe("disconnect");
  const archived = list.getByRole("listitem").filter({ hasText: "example-compute-5 · previous" });
  await archived.getByRole("button", { name: "Delete permanently", exact: true }).click();
  const confirmationForm = archived.getByRole("form", { name: "Delete example-compute-5 · previous", exact: true });
  await expect(confirmationForm.getByText("Permanently delete example-compute-5 · previous, its notes, saved note versions, and workspace settings? Chats are kept. Deleting this workspace can make an earlier vault move impossible to undo. This deletion cannot be undone.", { exact: true })).toBeVisible();
  const confirmDelete = confirmationForm.getByRole("button", { name: "Confirm permanent deletion" });
  const confirmationInput = confirmationForm.getByRole("textbox", { name: "Type DELETE to confirm", exact: true });
  const exportNotes = confirmationForm.getByRole("button", { name: "Export notes first", exact: true });
  await expect(exportNotes).toBeEnabled();
  await expect(confirmDelete).toBeDisabled();
  await confirmationInput.fill("delete");
  await expect(confirmDelete).toBeDisabled();
  await confirmationForm.getByRole("button", { name: "Cancel", exact: true }).click();
  expect(actions).not.toContain("delete");
  await archived.getByRole("button", { name: "Delete permanently", exact: true }).click();
  const downloaded = page.waitForEvent("download");
  await exportNotes.click();
  const download = await downloaded;
  expect(download.suggestedFilename()).toBe("fusion-workspace-notes.json");
  expect(JSON.parse(await readFile(await download.path(), "utf8"))).toEqual(exportedNotes);
  await expect(dialog.getByRole("status")).toHaveText("Notes export downloaded. Check the file before deleting this workspace.");
  expect(actions).not.toContain("delete");
  await confirmationInput.fill("DELETE");
  await expect(confirmDelete).toBeEnabled();
  await archived.screenshot({ path: testInfo.outputPath("archived-workspace-delete-confirmation.png"), animations: "disabled" });
  await confirmDelete.click();
  await expect(archived).toHaveCount(0);
  expect(actions.slice(-2)).toEqual(["export", "delete"]);
});
