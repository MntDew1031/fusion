import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { mkdtemp, readFile, rm, unlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { memoryVaultOwnerRoot, readMemoryDocument } from "../src/lib/memory-vault";
import { vaultJournalRoot } from "../src/lib/memory-vault-journal";
import { handleVaultSync } from "../src/lib/native-auth/vault-sync";

const temporary = await mkdtemp(path.join(tmpdir(), "fusion-vault-operations-"));
process.env.FUSION_MEMORY_DATA_ROOT = temporary;
const a = "fixture-operation-owner";
const b = "fixture-other-owner";
const issuer = "https://vault-fixture.example.test";
const endpoint = issuer + "/api/native/v1/vault-sync";
const hash = (text: string) => createHash("sha256").update(text).digest("hex");
const id = (time = Date.now()) => `${time}:${randomUUID()}`;
const op = (operationId: string, extra = "") => `?operationId=${encodeURIComponent(operationId)}${extra}`;
const ledger = (owner: string) => vaultJournalRoot(memoryVaultOwnerRoot(owner));
const write = (content: string, expectedRevision: string | null = null, path = "shared/a.md") =>
  ({ kind: "write", path, content, expectedRevision });
const post = (operationId: string, changes: object[]) => JSON.stringify({ action: "batch", operationId, changes });
const fixtures = JSON.parse(await readFile(new URL("../tests/fixtures/vault-sync-v1.json", import.meta.url), "utf8"));

async function call(owner: string, suffix = "", input?: object | string) {
  const request = new Request(endpoint + suffix, input === undefined ? {} : {
    method: "POST", headers: { "content-type": "application/json" },
    body: typeof input === "string" ? input : JSON.stringify(input),
  });
  try {
    const result = await handleVaultSync(request, owner, issuer);
    return { status: result.status, body: await result.json() };
  } catch (error) {
    const { nativeErrorResponse } = await import("../src/lib/native-auth/errors");
    const result = nativeErrorResponse(error);
    return { status: result.status, body: await result.json() };
  }
}

function afterRestart(owner: string, operationId: string) {
  const modulePath = new URL("../src/lib/native-auth/vault-sync.ts", import.meta.url).href;
  const program = `import { handleVaultSync } from ${JSON.stringify(modulePath)};
    const response = await handleVaultSync(new Request(${JSON.stringify(endpoint + op(operationId))}), ${JSON.stringify(owner)}, ${JSON.stringify(issuer)});
    console.log(JSON.stringify({status:response.status, body:await response.json()}));`;
  return JSON.parse(execFileSync(process.execPath, [
    "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", "--import=./scripts/register-ts-test-loader.mjs",
    "--input-type=module", "-e", program,
  ], { encoding: "utf8" }));
}

try {
  assert.deepEqual((await call(a, "?settings=1")).body, { sourceOfTruth: "mac", preferredResolution: "review_mac" });
  const operationId = id();
  const raw = post(operationId, [write("first write")]);
  const [first, repeat] = await Promise.all([call(a, "", raw), call(a, "", raw)]);
  assert.equal(first.status, 200);
  assert.deepEqual(repeat, first);
  const found = afterRestart(a, operationId);
  assert.deepEqual(found, { status: 200, body: { operationId, status: "completed", httpStatus: 200, result: first.body } });
  assert.equal((await call(b, op(operationId))).body.error.code, "operation_not_found");
  assert.equal((await call(a, "", raw + "\n")).body.error.code, "operation_id_conflict");
  assert.equal((await call(a, "", post(operationId, [write("same ID other body")]))).body.error.code, "operation_id_conflict");
  assert.equal((await call(a, "?limit=100")).body.changes.length, 1);
  assert.equal((await readMemoryDocument(a, "shared/a.md")).content, "first write");
  assert.equal((await call(a, op(id(Date.now() - 8 * 86_400_000)))).status, 410);
  assert.equal((await call(a, "", post(id(Date.now() + 6 * 60_000), [write("future")]))).status, 410);

  const authority = { action: "setSourceOfTruth", operationId: id(), expectedSourceOfTruth: "mac", sourceOfTruth: "hosted" };
  const opted = await call(a, "", authority);
  assert.deepEqual(opted, { status: 200, body: { sourceOfTruth: "hosted", preferredResolution: "keep_hosted" } });
  assert.deepEqual(await call(a, "", authority), opted);
  assert.deepEqual(afterRestart(a, authority.operationId).body.result, opted.body);
  assert.deepEqual(await call(a, "?settings=1"), opted);
  assert.equal((await call(b, "?settings=1")).body.sourceOfTruth, "mac");
  assert.equal((await call(a, "", { ...authority, operationId: id(), sourceOfTruth: "mac" })).body.error.code, "authority_conflict");
  const conflictId = id();
  const conflictBody = post(conflictId, [write("stale source")]);
  const conflict = await call(a, "", conflictBody);
  assert.equal(conflict.status, 409);
  assert.equal(conflict.body.preferredResolution, "keep_hosted");
  assert.equal(conflict.body.results[0].conflict.currentRevision, hash("first write"));
  assert.equal(conflict.body.results[0].conflict.currentContent, null);
  const legacy = await call(a, "", { action: "batch", changes: [write("legacy stale")] });
  assert.equal(legacy.body.results[0].conflict.currentContent, "first write");
  assert.equal("sourceOfTruth" in legacy.body, false);
  await call(a, "", { action: "batch", changes: [write("newer write", hash("first write"))] });
  assert.deepEqual(await call(a, "", conflictBody), conflict);
  assert.deepEqual(await call(a, "", raw), first);

  const head = JSON.parse(await readFile(path.join(ledger(a), "head.json"), "utf8"));
  const interruptedId = id();
  const interruptedRaw = post(interruptedId, [write("after crash", null, "shared/recovered.md")]);
  const recoveredBody = {
    results: [{ index: 0, status: "applied", revision: hash("after crash") }],
    sourceOfTruth: "hosted", preferredResolution: "keep_hosted",
  };
  await writeFile(path.join(ledger(a), "next.json"), JSON.stringify({
    kind: "files", head, occurredAt: Date.now(),
    files: [{ path: "shared/recovered.md", before: null, after: "after crash" }],
    events: [{ kind: "create", path: "shared/recovered.md", revision: hash("after crash"), previousRevision: null }],
    receipt: { operationId: interruptedId, requestHash: hash(interruptedRaw), httpStatus: 200, body: recoveredBody },
  }));
  await writeFile(path.join(memoryVaultOwnerRoot(a), "shared", "recovered.md"), "after crash");
  assert.deepEqual(afterRestart(a, interruptedId).body.result, recoveredBody);
  assert.deepEqual(await call(a, "", interruptedRaw), { status: 200, body: recoveredBody });
  assert.equal((await call(a, "?limit=100")).body.changes.filter(({ path }: { path: string }) => path === "shared/recovered.md").length, 1);

  const migrationOwner = "fixture-migration-operations";
  const request = structuredClone(fixtures.migrationPreviewRequest);
  const preview = await call(migrationOwner, "", request);
  assert.equal(preview.status, 200);
  const applyId = id();
  const apply = {
    ...request, action: "applyMigration", planId: preview.body.planId, operationId: applyId,
    selectedPaths: preview.body.items.filter(({ status }: { status: string }) => status === "create" || status === "update")
      .map(({ targetPath }: { targetPath: string }) => targetPath),
  };
  assert.equal((await call(migrationOwner, "", apply)).status, 200);
  const checkpoint = await call(migrationOwner, op(applyId, "&checkpoint=1"));
  assert.equal(checkpoint.status, 200);
  const receipt = afterRestart(migrationOwner, applyId);
  assert.equal(receipt.body.result.checkpointId, checkpoint.body.checkpointId);
  assert.deepEqual((await call(migrationOwner, "", apply)).body, receipt.body.result);
  assert.equal((await call(a, op(applyId, "&checkpoint=1"))).body.error.code, "checkpoint_not_found");
  const undo = { action: "undoMigration", checkpointId: checkpoint.body.checkpointId, operationId: id() };
  assert.deepEqual(await call(migrationOwner, "", undo), { status: 200, body: { undone: true } });
  assert.deepEqual(await call(migrationOwner, "", undo), { status: 200, body: { undone: true } });
  assert.equal((await call(migrationOwner, op(applyId, "&checkpoint=1"))).status, 404);

  await unlink(path.join(ledger(a), "event-1.json"));
  assert.equal((await call(a)).status, 503);
  const gap = await call(a, "?recovery=snapshot");
  assert.equal(gap.status, 409);
  assert.equal(gap.body.error.code, "feed_gap");
  assert.equal(gap.body.error.recovery, "full_resync");
  const start = await call(a, "?snapshot=1&limit=1");
  assert.equal(start.status, 200);
  assert.equal(start.body.cursor, null);
  assert.equal((await call(b, `?snapshot=1&pageToken=${encodeURIComponent(start.body.nextPageToken)}`)).status, 409);
  const last = await call(a, `?snapshot=1&limit=1&pageToken=${encodeURIComponent(start.body.nextPageToken)}`);
  assert.equal(last.status, 200);
  assert.equal(last.body.hasMore, false);
  assert.deepEqual((await call(a, `?recovery=snapshot&cursor=${encodeURIComponent(last.body.cursor)}`)).body.changes, []);
  const deletion = { kind: "delete", path: "shared/recovered.md", expectedRevision: hash("after crash") };
  const duplicateDelete = post(id(), [deletion, deletion]);
  const deleteResult = await call(a, "", duplicateDelete);
  assert.deepEqual(deleteResult.body.results.map((result: { status: string }) => result.status), ["applied", "conflict"]);
  assert.deepEqual(await call(a, "", duplicateDelete), deleteResult);
  const afterDelete = await call(a, `?recovery=snapshot&cursor=${encodeURIComponent(last.body.cursor)}`);
  assert.equal(afterDelete.body.changes.filter((event: { kind: string; path: string }) =>
    event.kind === "delete" && event.path === deletion.path).length, 1);
  console.log("Vault operation receipts passed exact payload, restart, partial publication recovery, owner isolation, checkpoint lookup, conflict policy, and feed-gap resync.");
} finally {
  await rm(temporary, { recursive: true, force: true, maxRetries: 3 });
}
