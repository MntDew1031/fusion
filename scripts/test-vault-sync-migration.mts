import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import path from "node:path";
import {
  applyVaultSyncMigration,
  previewVaultSyncMigration,
  undoVaultSyncMigration,
  VaultMigrationRequestError,
  vaultSyncMigrationRequestSchema,
} from "../src/lib/memory-vault-sync-migration";
import {
  listMemoryDirectories,
  listMemoryDocuments,
  listMemoryDocumentHistory,
  MemoryVaultConflictError,
  readMemoryDocument,
  readMemoryVaultConfig,
  writeMemoryDocument,
  writeMemoryVaultConfig,
} from "../src/lib/memory-vault";
import { applyMemoryVaultArchiveImport, previewMemoryVaultArchiveImport } from "../src/lib/memory-vault-archive-import";
import { exportMemoryVault } from "../src/lib/memory-vault-portability";
import { DEFAULT_MEMORY_VAULT_CONFIG } from "../src/lib/memory-vault-types";

const require = createRequire(import.meta.url);
const sdkRequire = createRequire(require.resolve("@modelcontextprotocol/sdk/validation/ajv"));
const Ajv = sdkRequire("ajv/dist/2020");
const schema = JSON.parse(await readFile(new URL("../docs/vault-sync-v1.schema.json", import.meta.url), "utf8"));
const fixtures = JSON.parse(await readFile(new URL("../tests/fixtures/vault-sync-v1.json", import.meta.url), "utf8"));
const ajv = new Ajv({ strict: false });
sdkRequire("ajv-formats")(ajv);
const validate = ajv.compile(schema);
function assertContract(value: unknown) {
  assert.ok(validate(value), JSON.stringify(validate.errors));
}
for (const fixture of Object.values(fixtures)) assertContract(fixture);
assert.equal(validate({ action: "batch", changes: [{ kind: "delete", path: "shared/review.md" }] }), false);
assert.equal(validate({ ...fixtures.feedResponse, changes: [{ ...fixtures.feedResponse.changes[2], fromPath: undefined }] }), false);
assert.equal(validate({ action: "undoMigration", checkpointId: "../foreign" }), false);
assert.equal(validate({ ...fixtures.archiveFinalPage, cursor: null }), false);
assert.equal(validate({ ...fixtures.archiveQuery, limit: 101 }), false);

const base = path.resolve(tmpdir());
const root = await mkdtemp(path.join(base, "fusion-vault-migration-"));
assert.equal(path.dirname(path.resolve(root)), base, "cleanup is limited to the dedicated fixture directory");
const previousRoot = process.env.FUSION_MEMORY_DATA_ROOT;
const previousFlag = process.env.FUSION_VAULT_SYNC_ENABLED;
process.env.FUSION_MEMORY_DATA_ROOT = root;
process.env.FUSION_VAULT_SYNC_ENABLED = "true";

const owner = "fusion-migration-owner";
const other = "fusion-migration-foreign";
const review = vaultSyncMigrationRequestSchema.parse(fixtures.migrationPreviewRequest);
if (review.action !== "previewMigration") throw new Error("Invalid review fixture.");
const target = fixtures.migrationApplyRequest.selectedPaths[1];
const note = fixtures.noteQuery.path;
const conflicting = fixtures.migrationPreviewResponse.items.find(({ status }: {status: string}) => status === "conflict").targetPath;
const unchanged = fixtures.migrationPreviewResponse.items.find(({ status }: {status: string}) => status === "unchanged").targetPath;
const priorSettings = { version: 1 as const, includeShared: true, selectedPaths: [], defaultWriteFolder: "handoffs/keep" };
const apply = (planId: string, selectedPaths = fixtures.migrationApplyRequest.selectedPaths) => ({
  ...review, action: "applyMigration" as const, planId, selectedPaths,
});
async function seed(identity: string) {
  for (const [path, content] of [[note, "Hosted draft"], [conflicting, "Hosted draft"], [unchanged, "Original archive"]]) {
    await writeMemoryDocument(identity, { path, content, mode: "create" });
  }
  await writeMemoryVaultConfig(identity, "hosted-project", priorSettings);
}

try {
  await seed(owner);
  await seed(other);
  const preview = await previewVaultSyncMigration(owner, review);
  assertContract(preview);
  assert.deepEqual({ ...preview, planId: fixtures.migrationPreviewResponse.planId }, fixtures.migrationPreviewResponse);
  assert.notEqual(preview.planId, (await previewVaultSyncMigration(other, review)).planId, "a plan is owner-specific");
  await assert.rejects(readMemoryDocument(owner, target), { code: "ENOENT" });
  assert.deepEqual(await readMemoryVaultConfig(owner, "hosted-project"), priorSettings);
  await assert.rejects(applyVaultSyncMigration(other, apply(preview.planId)), MemoryVaultConflictError);
  await assert.rejects(applyVaultSyncMigration(owner, apply(preview.planId, [conflicting])), MemoryVaultConflictError);

  await writeMemoryDocument(owner, { path: "shared/during-review.md", content: "An intervening edit", mode: "create" });
  await assert.rejects(applyVaultSyncMigration(owner, apply(preview.planId)), MemoryVaultConflictError);
  assert.equal((await readMemoryDocument(owner, note)).content, "Hosted draft");
  const fresh = await previewVaultSyncMigration(owner, review);
  const result = await applyVaultSyncMigration(owner, apply(fresh.planId));
  assertContract(result);
  assert.equal(result.updated, 1);
  assert.equal(result.created, 1);
  const checkpointId = result.checkpointId;
  assert.ok(checkpointId);
  assert.equal((await readMemoryDocument(owner, note)).content, "Mac update");
  assert.equal((await readMemoryDocument(owner, target)).content, "Mac draft");
  assert.equal((await readMemoryDocument(owner, conflicting)).content, "Hosted draft");
  assert.equal((await readMemoryDocument(other, note)).content, "Hosted draft");
  await assert.rejects(readMemoryDocument(other, target), { code: "ENOENT" });
  assert.ok((await listMemoryDirectories(owner)).includes("workspaces/hosted-project/import"));
  assert.ok((await listMemoryDocumentHistory(owner, target)).some(({ hash }) => hash === fixtures.migrationPreviewRequest.archive.history[0].revisions[0].hash));
  assert.deepEqual((await readMemoryVaultConfig(owner, "hosted-project")).selectedPaths, [target]);
  assert.ok((await exportMemoryVault(owner, { includeHistory: true })).documents.some(({ path }) => path === target));
  await assert.rejects(undoVaultSyncMigration(other, { action: "undoMigration", checkpointId }));

  assertContract(await undoVaultSyncMigration(owner, { action: "undoMigration", checkpointId }));
  assert.equal((await readMemoryDocument(owner, note)).content, "Hosted draft");
  assert.equal((await readMemoryDocument(owner, "shared/during-review.md")).content, "An intervening edit");
  await assert.rejects(readMemoryDocument(owner, target), { code: "ENOENT" });
  assert.equal((await listMemoryDocumentHistory(owner, target)).length, 0);
  assert.ok(!(await listMemoryDirectories(owner)).includes("workspaces/hosted-project/import"));
  assert.deepEqual(await readMemoryVaultConfig(owner, "hosted-project"), priorSettings);

  const retry = await previewVaultSyncMigration(owner, review);
  const retryResult = await applyVaultSyncMigration(owner, apply(retry.planId));
  assert.ok(retryResult.checkpointId);
  await writeMemoryDocument(owner, { path: "shared/after-import.md", content: "Keep this edit", mode: "create" });
  await assert.rejects(undoVaultSyncMigration(owner, { action: "undoMigration", checkpointId: retryResult.checkpointId }), MemoryVaultConflictError);
  assert.equal((await readMemoryDocument(owner, "shared/after-import.md")).content, "Keep this edit");
  assert.equal((await readMemoryDocument(owner, note)).content, "Mac update");

  const emptyOwner = "fusion-migration-empty";
  const firstPreview = await previewVaultSyncMigration(emptyOwner, review);
  const firstImport = await applyVaultSyncMigration(emptyOwner, apply(firstPreview.planId, [target]));
  assert.ok(firstImport.checkpointId);
  await undoVaultSyncMigration(emptyOwner, { action: "undoMigration", checkpointId: firstImport.checkpointId });
  assert.deepEqual(await listMemoryDocuments(emptyOwner), []);
  assert.deepEqual(await listMemoryDirectories(emptyOwner), []);
  assert.deepEqual(await readMemoryVaultConfig(emptyOwner, "hosted-project"), DEFAULT_MEMORY_VAULT_CONFIG);

  const legacyPayload = { archive: review.archive, workspaceMappings: review.workspaceMappings };
  const legacy = await previewMemoryVaultArchiveImport(other, { action: "previewArchive", ...legacyPayload });
  await writeMemoryVaultConfig(other, "hosted-project", { ...priorSettings, includeShared: false });
  await assert.rejects(applyMemoryVaultArchiveImport(other, {
    action: "applyArchive", ...legacyPayload, planId: legacy.planId, selectedPaths: [target],
    importWorkspaceConfigs: true, importHistory: false,
  }), MemoryVaultConflictError, "a legacy archive plan cannot overwrite newer workspace settings");
  await assert.rejects(readMemoryDocument(other, target), { code: "ENOENT" });

  const colliding = structuredClone(fixtures.migrationPreviewRequest);
  colliding.archive.documents[0].path = "shared/migration/Café.md";
  colliding.archive.documents[3].path = "shared/migration/Cafe\u0301.md";
  colliding.expectedRevisions = [];
  await assert.rejects(previewVaultSyncMigration(owner, colliding), VaultMigrationRequestError);
  const aliasedFolder = structuredClone(fixtures.migrationPreviewRequest);
  aliasedFolder.archive.directories[0] = "shared/Migration";
  await assert.rejects(previewVaultSyncMigration(owner, aliasedFolder), VaultMigrationRequestError);
  console.log("Vault sync schema fixtures, Mac archive review, owner binding, exact rollback, and stale rollback passed.");
} finally {
  if (previousRoot === undefined) delete process.env.FUSION_MEMORY_DATA_ROOT;
  else process.env.FUSION_MEMORY_DATA_ROOT = previousRoot;
  if (previousFlag === undefined) delete process.env.FUSION_VAULT_SYNC_ENABLED;
  else process.env.FUSION_VAULT_SYNC_ENABLED = previousFlag;
  await rm(root, { recursive: true, force: true });
}
