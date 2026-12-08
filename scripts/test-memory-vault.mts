import assert from "node:assert/strict";
import { mkdtemp, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { memoryVaultPathLabel, resolveMemoryVaultWritePath } from "../src/lib/memory-vault-types";
import { buildMemoryVaultTree } from "../src/lib/memory-vault-tree";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-memory-vault-test-"));
process.env.FUSION_MEMORY_DATA_ROOT = root;

const {
  createMemoryDirectory,
  deleteEmptyMemoryDirectory,
  deleteMemoryDocument,
  listMemoryDocumentHistory,
  loadMemoryVaultContext,
  MemoryVaultConflictError,
  readMemoryDocument,
  readMemoryDocumentRevision,
  searchMemoryDocuments,
  readMemoryVaultConfig,
  restoreMemoryDocumentRevision,
  writeMemoryDocument,
  writeMemoryVaultConfig,
} = await import("../src/lib/memory-vault");
const { applyMemoryImport, previewMemoryImport } = await import("../src/lib/memory-vault-import");
const { exportMemoryVault, portableMemoryVaultSchema } = await import("../src/lib/memory-vault-portability");
const { applyMemoryVaultArchiveImport, previewMemoryVaultArchiveImport } = await import("../src/lib/memory-vault-archive-import");

try {
  const owner = "test-owner";
  const workspaceKey = "server-ssh-test";
  const displayWorkspaces = [
    { key: workspaceKey, label: "example-compute-5", kind: "ssh", connected: true, memoryCount: 0 },
    { key: "server-ssh-older", label: "example-compute-5 (2)", kind: "archived", connected: false, memoryCount: 0 },
  ] as const;
  assert.equal(memoryVaultPathLabel(`workspaces/${workspaceKey}`, displayWorkspaces), "example-compute-5");
  assert.equal(memoryVaultPathLabel("workspaces/server-ssh-older/project", displayWorkspaces), "example-compute-5 (2) / project");
  assert.equal(memoryVaultPathLabel("workspaces/server-ssh-unknown", displayWorkspaces), "Disconnected server");
  assert.equal(memoryVaultPathLabel("shared/preferences", displayWorkspaces), "Shared / preferences");
  assert.deepEqual(buildMemoryVaultTree([], [], [...displayWorkspaces])[1]?.children.map((node) => node.label), ["example-compute-5", "example-compute-5 (2)"]);
  assert.equal(resolveMemoryVaultWritePath("workspace", "preferences/food.md", workspaceKey), `workspaces/${workspaceKey}/preferences/food.md`);
  assert.equal(resolveMemoryVaultWritePath("shared", "preferences/editor.md", workspaceKey), "shared/preferences/editor.md");
  assert.equal(resolveMemoryVaultWritePath("default", "food.md", workspaceKey, `workspaces/${workspaceKey}/preferences`), `workspaces/${workspaceKey}/preferences/food.md`);
  await assert.rejects(async () => resolveMemoryVaultWritePath("workspace", `workspaces/${workspaceKey}/wrong.md`, workspaceKey));
  await assert.rejects(async () => resolveMemoryVaultWritePath("workspace", "notes.txt", workspaceKey));
  const shared = await writeMemoryDocument(owner, { path: "shared/preferences.md", content: "# Preferences\nUse strict TypeScript.", mode: "create" });
  const workspace = await writeMemoryDocument(owner, { path: `workspaces/${workspaceKey}/decisions.md`, content: "# Decisions\nUse Envoy Gateway.", mode: "create" });
  await writeMemoryDocument(owner, { path: "workspaces/other/project.md", content: "# Other\nUnrelated project.", mode: "create" });

  assert.equal((await searchMemoryDocuments(owner, "Envoy"))[0]?.path, workspace.path);
  await createMemoryDirectory(owner, `workspaces/${workspaceKey}/project-memory`);
  await writeMemoryVaultConfig(owner, workspaceKey, { version: 1, includeShared: true, selectedPaths: [shared.path, workspace.path, "workspaces/other/project.md"], defaultWriteFolder: `workspaces/${workspaceKey}/project-memory` });
  const context = await loadMemoryVaultContext(owner, workspaceKey);
  assert.equal(context.defaultWriteFolder, `workspaces/${workspaceKey}/project-memory`);
  assert.deepEqual(context.loaded.map((item) => item.path), [shared.path, workspace.path]);
  assert.equal(context.inventory.filter((item) => item.path.startsWith(`workspaces/${workspaceKey}/`)).length, 1);

  await assert.rejects(
    () => writeMemoryDocument(owner, { path: workspace.path, content: "stale", mode: "overwrite", expectedHash: "0".repeat(64) }),
    MemoryVaultConflictError,
  );
  const updated = await writeMemoryDocument(owner, { path: workspace.path, content: "# Decisions\nUse Envoy and Cilium.", mode: "overwrite", expectedHash: workspace.hash });
  assert.match((await readMemoryDocument(owner, workspace.path)).content, /Cilium/);
  assert.equal((await writeMemoryDocument(owner, { path: workspace.path, content: updated.content, mode: "overwrite", expectedHash: updated.hash })).hash, updated.hash);
  const afterOverwrite = await listMemoryDocumentHistory(owner, workspace.path);
  assert.equal(afterOverwrite.length, 1);
  assert.equal(afterOverwrite[0]?.reason, "overwrite");
  assert.equal((await readMemoryDocumentRevision(owner, workspace.path, afterOverwrite[0]!.id)).content, workspace.content);
  await assert.rejects(
    () => restoreMemoryDocumentRevision(owner, { path: workspace.path, revisionId: afterOverwrite[0]!.id, expectedHash: workspace.hash }),
    MemoryVaultConflictError,
  );
  const realDateNow = Date.now;
  try {
    Date.now = () => 1_800_000_000_000;
    const restored = await restoreMemoryDocumentRevision(owner, { path: workspace.path, revisionId: afterOverwrite[0]!.id, expectedHash: updated.hash });
    assert.equal(restored.content, workspace.content);
    assert.equal((await listMemoryDocumentHistory(owner, workspace.path))[0]?.reason, "restore");
    await deleteMemoryDocument(owner, workspace.path, restored.hash);
  } finally {
    Date.now = realDateNow;
  }
  await assert.rejects(() => readMemoryDocument(owner, workspace.path), { code: "ENOENT" });
  const afterDelete = await listMemoryDocumentHistory(owner, workspace.path);
  assert.equal(afterDelete[0]?.reason, "delete");
  const recovered = await restoreMemoryDocumentRevision(owner, { path: workspace.path, revisionId: afterDelete[0]!.id });
  assert.equal(recovered.content, workspace.content);
  let rolling = recovered;
  for (let index = 0; index < 22; index += 1) {
    rolling = await writeMemoryDocument(owner, { path: workspace.path, content: `# Revision ${index}`, mode: "overwrite", expectedHash: rolling.hash });
  }
  assert.equal((await listMemoryDocumentHistory(owner, workspace.path)).length, 20);
  const storedHistoryFiles = (await readdir(root, { recursive: true })).filter((entry) => entry.includes(`${path.sep}.fusion${path.sep}history${path.sep}`) && entry.endsWith(".json"));
  assert.equal(storedHistoryFiles.length, 20);
  const concurrent = await writeMemoryDocument(owner, { path: `workspaces/${workspaceKey}/concurrent.md`, content: "# Base", mode: "create" });
  const competingWrites = await Promise.allSettled([
    writeMemoryDocument(owner, { path: concurrent.path, content: "# First", mode: "overwrite", expectedHash: concurrent.hash }),
    writeMemoryDocument(owner, { path: concurrent.path, content: "# Second", mode: "overwrite", expectedHash: concurrent.hash }),
  ]);
  assert.equal(competingWrites.filter((result) => result.status === "fulfilled").length, 1);
  assert.equal(competingWrites.filter((result) => result.status === "rejected" && result.reason instanceof MemoryVaultConflictError).length, 1);
  assert.equal((await listMemoryDocumentHistory(owner, concurrent.path)).length, 1);
  await createMemoryDirectory(owner, `workspaces/${workspaceKey}/project-memory/nested`);
  await deleteEmptyMemoryDirectory(owner, `workspaces/${workspaceKey}/project-memory`);
  assert.equal((await readMemoryVaultConfig(owner, workspaceKey)).defaultWriteFolder, `workspaces/${workspaceKey}`);
  await createMemoryDirectory(owner, `workspaces/${workspaceKey}/not-empty`);
  await writeMemoryDocument(owner, { path: `workspaces/${workspaceKey}/not-empty/keep.md`, content: "Keep me.", mode: "create" });
  await assert.rejects(() => deleteEmptyMemoryDirectory(owner, `workspaces/${workspaceKey}/not-empty`), MemoryVaultConflictError);
  await assert.rejects(() => writeMemoryDocument(owner, { path: "../escape.md", content: "no", mode: "create" }));
  const importDestination = `workspaces/${workspaceKey}/external-memory`;
  const importPreview = await previewMemoryImport(owner, {
    action: "previewImport",
    sourceLabel: "claude_mem",
    destination: importDestination,
    entries: [
      { relativePath: "00-PROJECT-MEMORY.md", content: "# Project\n\nFirst import.", sourceSize: 24 },
      { relativePath: "notes.txt", content: "", sourceSize: 12 },
    ],
  });
  assert.equal(importPreview.counts.create, 1);
  assert.equal(importPreview.counts.rejected, 1);
  assert.match(importPreview.items[1]?.reason ?? "", /Only Markdown/);
  const createItem = importPreview.items[0]!;
  const importApplied = await applyMemoryImport(owner, {
    action: "applyImport",
    sourceLabel: importPreview.sourceLabel,
    destination: importDestination,
    entries: [{ targetPath: createItem.targetPath, content: "# Project\n\nFirst import.", action: "create" }],
  });
  assert.equal(importApplied.results[0]?.status, "created");
  assert.equal((await readMemoryVaultConfig(owner, workspaceKey)).selectedPaths.includes(createItem.targetPath!), false, "imports must not silently pin notes");
  const unchangedPreview = await previewMemoryImport(owner, {
    action: "previewImport",
    sourceLabel: "claude_mem",
    destination: importDestination,
    entries: [{ relativePath: "00-PROJECT-MEMORY.md", content: "# Project\n\nFirst import.", sourceSize: 24 }],
  });
  assert.equal(unchangedPreview.items[0]?.status, "unchanged");
  const updatePreview = await previewMemoryImport(owner, {
    action: "previewImport",
    sourceLabel: "claude_mem",
    destination: importDestination,
    entries: [{ relativePath: "00-PROJECT-MEMORY.md", content: "# Project\n\nReviewed update.", sourceSize: 28 }],
  });
  assert.equal(updatePreview.items[0]?.status, "update");
  assert.match(updatePreview.items[0]?.currentExcerpt ?? "", /First import/);
  await writeMemoryDocument(owner, {
    path: updatePreview.items[0]!.targetPath!,
    content: "# Project\n\nConcurrent edit.",
    mode: "overwrite",
    expectedHash: updatePreview.items[0]!.currentHash,
  });
  const conflictedImport = await applyMemoryImport(owner, {
    action: "applyImport",
    sourceLabel: "claude_mem",
    destination: importDestination,
    entries: [{ targetPath: updatePreview.items[0]!.targetPath, content: "# Project\n\nReviewed update.", action: "update", expectedHash: updatePreview.items[0]!.currentHash }],
  });
  assert.equal(conflictedImport.results[0]?.status, "conflict", "reviewed updates must fail closed when the destination changes");
  const escapedImportPreview = await previewMemoryImport(owner, {
    action: "previewImport",
    sourceLabel: "escape",
    destination: importDestination,
    entries: [{ relativePath: "../escape.md", content: "no", sourceSize: 2 }],
  });
  assert.equal(escapedImportPreview.items[0]?.status, "rejected");
  const portable = await exportMemoryVault(owner, { includeHistory: true });
  assert.equal(portableMemoryVaultSchema.parse(portable).kind, "fusion.memory-vault");
  assert.ok(portable.documents.some((document) => document.path === shared.path));
  assert.ok(portable.workspaceConfigs.some((entry) => entry.workspaceKey === workspaceKey));
  assert.ok((portable.history?.flatMap((entry) => entry.revisions).length ?? 0) > 0);
  assert.equal(JSON.stringify(portable).includes(owner), false, "portable exports must not reveal the server-side owner id");
  const isolated = await exportMemoryVault("other-owner", { includeHistory: true });
  assert.equal(isolated.documents.length, 0, "exports must remain isolated by identity");

  const restoreOwner = "restore-owner";
  const existingShared = await writeMemoryDocument(restoreOwner, { path: shared.path, content: "# Local preference\nKeep this until reviewed.", mode: "create" });
  const sourceWorkspaceKeys = [...new Set([
    ...portable.workspaceConfigs.map((entry) => entry.workspaceKey),
    ...portable.documents.flatMap((document) => /^workspaces\/([^/]+)\//.exec(document.path)?.[1] ?? []),
  ])].sort();
  const workspaceMappings = sourceWorkspaceKeys.map((sourceWorkspaceKey) => ({
    sourceWorkspaceKey,
    targetWorkspaceKey: sourceWorkspaceKey === workspaceKey ? "browser-browser" : `restored-${sourceWorkspaceKey}`,
  }));
  const archivePreview = await previewMemoryVaultArchiveImport(restoreOwner, { action: "previewArchive", archive: portable, workspaceMappings });
  assert.equal(archivePreview.items.find((item) => item.targetPath === shared.path)?.status, "update", "archive collisions must be reviewed");
  assert.ok(archivePreview.items.some((item) => item.targetPath === "workspaces/browser-browser/decisions.md"), "workspace paths must follow the reviewed mapping");
  assert.equal(archivePreview.historyAvailable, true);
  const archiveResult = await applyMemoryVaultArchiveImport(restoreOwner, {
    action: "applyArchive",
    archive: portable,
    workspaceMappings,
    planId: archivePreview.planId,
    selectedPaths: archivePreview.items.filter((item) => item.status !== "unchanged").map((item) => item.targetPath),
    importWorkspaceConfigs: true,
    importHistory: true,
  });
  assert.ok(archiveResult.imported > 0);
  assert.equal((await readMemoryDocument(restoreOwner, shared.path)).content, shared.content);
  assert.equal((await readMemoryDocument(restoreOwner, "workspaces/browser-browser/decisions.md")).path, "workspaces/browser-browser/decisions.md");
  assert.ok((await listMemoryDocumentHistory(restoreOwner, shared.path)).some((revision) => revision.hash === existingShared.hash), "replaced destination content must remain recoverable");
  assert.ok((await listMemoryDocumentHistory(restoreOwner, "workspaces/browser-browser/decisions.md")).length > 0, "reviewed archive history must follow mapped notes");
  assert.equal((await readMemoryVaultConfig(restoreOwner, "browser-browser")).defaultWriteFolder, "workspaces/browser-browser", "workspace config paths must be remapped");

  const stalePreview = await previewMemoryVaultArchiveImport("stale-restore-owner", { action: "previewArchive", archive: portable, workspaceMappings });
  await writeMemoryDocument("stale-restore-owner", { path: shared.path, content: "Concurrent destination change", mode: "create" });
  await assert.rejects(() => applyMemoryVaultArchiveImport("stale-restore-owner", {
    action: "applyArchive",
    archive: portable,
    workspaceMappings,
    planId: stalePreview.planId,
    selectedPaths: stalePreview.items.filter((item) => item.status !== "unchanged").map((item) => item.targetPath),
    importWorkspaceConfigs: true,
    importHistory: false,
  }), /changed after review/);
  await assert.rejects(() => readMemoryDocument("stale-restore-owner", "workspaces/browser-browser/decisions.md"), { code: "ENOENT" }, "a stale plan must not partially restore other notes");

  const corruptArchive = structuredClone(portable);
  corruptArchive.documents[0]!.content += "tampered";
  await assert.rejects(() => previewMemoryVaultArchiveImport("corrupt-owner", { action: "previewArchive", archive: corruptArchive, workspaceMappings }), /integrity check failed/);
  console.log("Memory Vault tests passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
