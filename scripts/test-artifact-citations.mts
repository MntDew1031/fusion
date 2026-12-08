import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-artifact-citation-test-"));
process.env.FUSION_CITATION_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-artifact-citation-test-secret-long-enough-2026";
process.env.FUSION_CITATION_MAX_RECORDS_PER_OWNER = "25";

const {
  ArtifactCitationError,
  createArtifactCitationEvidence,
  cleanupCitationStorage,
  extractUserSuppliedUrls,
  getCitationStorageStatus,
  readArtifactCitation,
  recordEditorCitationSources,
  recordTerminalCitationSource,
  setCitationRetention,
} = await import("../src/lib/artifact-citations");

async function filesUnder(directory: string): Promise<string[]> {
  const entries = await readdir(directory, { withFileTypes: true });
  return (await Promise.all(entries.map(async (entry) => {
    const target = path.join(directory, entry.name);
    return entry.isDirectory() ? filesUnder(target) : [target];
  }))).flat();
}

try {
  const owner = "workos-citation-owner-alpha";
  const evidence = await createArtifactCitationEvidence({
    ownerId: owner,
    threadId: "thread-alpha",
    workspaceKey: "browser-browser",
    attachments: [{
      name: "design-notes.md",
      mediaType: "text/markdown",
      kind: "text",
      bytes: new TextEncoder().encode("private attachment body"),
    }],
    urls: extractUserSuppliedUrls("Read https://example.com/docs?topic=fusion and ignore ftp://invalid.example."),
  });
  assert.equal(evidence.initialSources.length, 2, "attachment and user URL metadata should receive source references");

  const [file] = await recordEditorCitationSources({
    ownerId: owner,
    evidenceId: evidence.id,
    files: [{
      path: "src/fusion.ts",
      language: "typescript",
      content: "export const fusion = 'CITATION_PRIVATE_SOURCE_A';\nexport function start() { return fusion; }\n",
    }],
  });
  assert.ok(file, "editor reads should create citeable sources");
  assert.equal(file.kind, "file");

  const fileCitation = await readArtifactCitation({
    ownerId: owner,
    reference: file.reference,
    kind: "file",
    target: "src/fusion.ts#L1-L2",
  });
  if (!("path" in fileCitation && "lineStart" in fileCitation && "lineEnd" in fileCitation && "content" in fileCitation)) {
    throw new Error("File citation did not resolve to an exact file snapshot.");
  }
  assert.equal(fileCitation.path, "src/fusion.ts");
  assert.equal(fileCitation.lineStart, 1);
  assert.equal(fileCitation.lineEnd, 2);
  assert.match(fileCitation.content ?? "", /CITATION_PRIVATE_SOURCE_A/);

  const symbolCitation = await readArtifactCitation({
    ownerId: owner,
    reference: file.reference,
    kind: "symbol",
    target: "src/fusion.ts#start",
  });
  if (!("lineStart" in symbolCitation)) {
    throw new Error("Symbol citation did not resolve to a file snapshot.");
  }
  assert.equal(symbolCitation.lineStart, 2, "symbol citations should focus their declaration when it is present in the snapshot");

  await assert.rejects(
    () => readArtifactCitation({ ownerId: owner, reference: file.reference, kind: "file", target: "src/../../secrets.ts#L1" }),
    (error) => error instanceof ArtifactCitationError && error.status === 404,
  );
  await assert.rejects(
    () => readArtifactCitation({ ownerId: "workos-citation-owner-beta", reference: file.reference, kind: "file", target: "src/fusion.ts#L1" }),
    (error) => error instanceof ArtifactCitationError && error.status === 404,
  );

  const terminal = await recordTerminalCitationSource({
    ownerId: owner,
    evidenceId: evidence.id,
    command: "npm test",
    cwd: "src",
    exitCode: 0,
    stdout: "CITATION_PRIVATE_TERMINAL_A\nall tests passed\n",
    stderr: "",
  });
  assert.ok(terminal, "agent-run terminal output should be citeable");
  const terminalCitation = await readArtifactCitation({
    ownerId: owner,
    reference: terminal!.reference,
    kind: "terminal",
    target: "npm test",
  });
  if (!("exitCode" in terminalCitation && "stdout" in terminalCitation)) {
    throw new Error("Terminal citation did not resolve to a terminal transcript.");
  }
  assert.equal(terminalCitation.exitCode, 0);
  assert.match(terminalCitation.stdout ?? "", /CITATION_PRIVATE_TERMINAL_A/);

  const attachment = evidence.initialSources.find((source) => source.kind === "artifact");
  assert.ok(attachment);
  const attachmentCitation = await readArtifactCitation({
    ownerId: owner,
    reference: attachment!.reference,
    kind: "artifact",
    target: "design-notes.md",
  });
  if (!("mediaType" in attachmentCitation)) {
    throw new Error("Attachment citation did not resolve to artifact metadata.");
  }
  assert.equal(attachmentCitation.mediaType, "text/markdown");
  assert.equal("content" in attachmentCitation, false, "attachment bodies never enter citation evidence");

  const initialStorage = await getCitationStorageStatus(owner);
  assert.equal(initialStorage.recordCount, 1);
  assert.equal(initialStorage.sourceCount, 4);
  assert.equal(initialStorage.retentionDays, 30);
  assert.equal(initialStorage.maxRecords, 25);
  assert.ok(initialStorage.usedBytes > 0);
  assert.equal((await getCitationStorageStatus("workos-citation-owner-beta")).recordCount, 0, "owner catalogs must remain isolated");

  const retention = await setCitationRetention(owner, 7);
  assert.equal(retention.storage.retentionDays, 7);

  for (let index = 0; index < 26; index += 1) {
    await createArtifactCitationEvidence({
      ownerId: owner,
      threadId: `thread-quota-${index}`,
      workspaceKey: "browser-browser",
      urls: [`https://example.com/quota/${index}`],
    });
  }
  const boundedStorage = await getCitationStorageStatus(owner);
  assert.equal(boundedStorage.recordCount, 25, "the owner record ceiling should prune oldest evidence automatically");
  await assert.rejects(
    () => readArtifactCitation({ ownerId: owner, reference: file.reference, kind: "file", target: "src/fusion.ts#L1" }),
    (error) => error instanceof ArtifactCitationError && error.status === 404,
    "quota pruning should make removed evidence unavailable",
  );

  const cleared = await cleanupCitationStorage(owner, "all");
  assert.equal(cleared.removedRecords, 25);
  assert.equal(cleared.storage.recordCount, 0);
  assert.equal((await getCitationStorageStatus(owner)).recordCount, 0);

  const encryptedFiles = await filesUnder(root);
  const encryptedPayload = (await Promise.all(encryptedFiles.map((filePath) => readFile(filePath, "utf8")))).join("\n");
  assert.equal(encryptedPayload.includes("CITATION_PRIVATE_SOURCE_A"), false, "file evidence must be encrypted at rest");
  assert.equal(encryptedPayload.includes("CITATION_PRIVATE_TERMINAL_A"), false, "terminal evidence must be encrypted at rest");
  assert.equal(encryptedPayload.includes("private attachment body"), false, "attachment contents must never be persisted as evidence");
  assert.equal(encryptedPayload.includes(owner), false, "owner catalogs must be encrypted at rest");

  console.log("Fusion artifact citation regression passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
