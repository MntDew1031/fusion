import assert from "node:assert/strict";
import { createCipheriv, createHash, createHmac, randomBytes } from "node:crypto";
import { spawnSync } from "node:child_process";
import { mkdtemp, mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { decryptWithKeyring, encryptWithKeyring, encryptionKeyringStatus } from "../src/lib/encryption-keyring";
import { createArtifactCitationEvidence, getCitationStorageStatus, readArtifactCitation } from "../src/lib/artifact-citations";
import { createConversationShare, listConversationShares, readSharedConversation } from "../src/lib/conversation-shares";
import { listBrowserAuditEvents, recordBrowserAuditEvent } from "../src/lib/browser-audit";
import { issueTerminalTicket, verifyTerminalTicket } from "../src/lib/terminal-ticket";
import { managedPreviewRuntimeStatus } from "../src/lib/preview-runtime";

const oldSecret = "retirement-fixture-old-secret-at-least-32-characters";
const newSecret = "retirement-fixture-new-secret-at-least-32-characters";
function configure(rotated = false) {
  delete process.env.WORKOS_COOKIE_PASSWORD;
  process.env.FUSION_CONNECTION_SECRET = rotated ? newSecret : oldSecret;
  process.env.FUSION_ENCRYPTION_KEY_ID = rotated ? "new" : "old";
  process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS = rotated ? `old:${oldSecret}` : "";
}
function legacy(purpose: string, value: unknown, keyring = false) {
  const key = createHash("sha256").update(`fusion/${keyring ? "keyring/" : ""}${purpose}/v1\0`).update(oldSecret).digest();
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  const ciphertext = Buffer.concat([cipher.update(JSON.stringify(value)), cipher.final()]);
  return { version: 1, iv: iv.toString("base64"), tag: cipher.getAuthTag().toString("base64"), ciphertext: ciphertext.toString("base64") };
}
const hash = (value: string) => createHash("sha256").update(value).digest("hex");
const now = new Date().toISOString();
const owner = "fixture-owner";
const conversation = { schema: "fusion.conversation" as const, version: 1 as const, threadId: "thread", title: "Fixture", sourceUpdatedAt: now, exportedAt: now, messages: [] };
const citeId = "cite_abcdefghijklmnopqrstuv";
const sourceId = "web_abcdefghijklmnop";
const shareToken = "a".repeat(43);
const share = { version: 1, id: "11111111-1111-4111-8111-111111111111", ownerId: owner, token: shareToken, tokenHash: hash(shareToken), threadId: "thread", title: "Fixture", createdAt: now, updatedAt: now, expiresAt: new Date(Date.now() + 86_400_000).toISOString(), conversation };
const citation = { version: 1, id: citeId, ownerId: owner, threadId: "thread", workspaceKey: "workspace", createdAt: now, updatedAt: now, sources: [{ id: sourceId, kind: "web", label: "Fixture", createdAt: now, url: "https://example.invalid/fixture" }] };
const eventInput = { threadId: "thread", workspaceKey: "workspace", actor: "user" as const, action: "navigate", label: "Fixture", status: "success" as const, location: "https://example.invalid/fixture", durationMs: 1 };
const stores = [
  { purpose: "artifact-citations", env: "FUSION_CITATION_DATA_ROOT", fixtures: { [`records/${hash(citeId)}.json`]: citation, [`owners/${hash(owner)}.json`]: { version: 1, ownerId: owner, retentionDays: 30, migrationComplete: true, entries: [{ id: citeId, threadId: "thread", workspaceKey: "workspace", createdAt: now, updatedAt: now, sourceCount: 1, contentBytes: 500 }] } },
    read: async () => { assert.equal((await getCitationStorageStatus(owner)).recordCount, 1); assert.ok(await readArtifactCitation({ ownerId: owner, reference: `${citeId}/${sourceId}`, kind: "web", target: "https://example.invalid/fixture" })); },
    write: async () => { await createArtifactCitationEvidence({ ownerId: owner, threadId: "new-thread", workspaceKey: "workspace", urls: ["https://example.invalid/new"] }); } },
  { purpose: "conversation-shares", env: "FUSION_CHAT_SHARE_DATA_ROOT", fixtures: { [`tokens/${hash(shareToken)}.json`]: share, [`owners/${hash(owner)}.json`]: { version: 1, shares: [share] } },
    read: async () => { assert.equal((await listConversationShares(owner)).length, 1); assert.equal((await readSharedConversation(shareToken)).title, "Fixture"); },
    write: async () => { await createConversationShare(owner, { ...conversation, threadId: "new-thread" }, "day"); } },
  { purpose: "browser-audit", env: "FUSION_BROWSER_AUDIT_DATA_ROOT", fixtures: { [`owners/${hash(owner)}.json`]: { version: 1, ownerId: owner, events: [{ ...eventInput, id: "browser_11111111-1111-4111-8111-111111111111", createdAt: now }] } },
    read: async () => { assert.equal((await listBrowserAuditEvents(owner, "thread", "workspace")).length, 1); },
    write: async () => { await recordBrowserAuditEvent(owner, eventInput); } },
];
async function files(root: string): Promise<string[]> {
  return (await Promise.all((await readdir(root, { withFileTypes: true })).map(async entry => entry.isDirectory() ? files(path.join(root, entry.name)) : [path.join(root, entry.name)]))).flat();
}
for (const store of stores) {
  await test(`${store.purpose}: old format reads through previous key, missing key fails, writes current envelopes`, async () => {
    const root = await mkdtemp(path.join(os.tmpdir(), "fusion-retirement-"));
    process.env[store.env] = root;
    try {
      configure(true);
      for (const [name, value] of Object.entries(store.fixtures)) {
        await mkdir(path.dirname(path.join(root, name)), { recursive: true });
        await writeFile(path.join(root, name), JSON.stringify(legacy(store.purpose, value)));
      }
      await store.read();
      process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS = "";
      await assert.rejects(store.read, /decrypt|keyring|unavailable/i);
      configure(true);
      // Old fixture records are rewritten through the shared API, then read through each module.
      for (const file of await files(root)) {
        const stored = JSON.parse(await readFile(file, "utf8"));
        const decoded = decryptWithKeyring(store.purpose, stored);
        assert.equal(decoded.keyId, stored.version === 1 ? "old" : "new");
        assert.equal(decoded.needsRotation, stored.version === 1);
        await writeFile(file, JSON.stringify(encryptWithKeyring(store.purpose, JSON.parse(decoded.plaintext))));
      }
      await store.read();
      await store.write();
      for (const file of await files(root)) {
        const payload = JSON.parse(await readFile(file, "utf8"));
        assert.equal(payload.version, 2);
        assert.equal(payload.keyId, "new");
        assert.throws(() => decryptWithKeyring("wrong-purpose", payload));
        assert.throws(() => decryptWithKeyring(store.purpose, { ...payload, tag: Buffer.alloc(16).toString("base64") }));
      }
      process.env.FUSION_ENCRYPTION_KEY_ID = "next";
      process.env.FUSION_CONNECTION_SECRET = "next-fixture-secret-at-least-32-characters";
      process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS = "";
      await assert.rejects(store.read, /unavailable key/);
    } finally { delete process.env[store.env]; await rm(root, { recursive: true, force: true }); }
  });
  await test(`${store.purpose}: new writes use current key id`, async () => {
    const root = await mkdtemp(path.join(os.tmpdir(), "fusion-retirement-write-"));
    process.env[store.env] = root;
    try {
      configure(true);
      await store.write();
      for (const file of await files(root)) assert.equal(JSON.parse(await readFile(file, "utf8")).keyId, "new");
    } finally { delete process.env[store.env]; await rm(root, { recursive: true, force: true }); }
  });
}
await test("keyring rejects duplicate/malformed IDs and never promotes a previous secret", () => {
  for (const previous of [`old:${oldSecret}`, `other:${oldSecret},other:${newSecret}`, `bad/id:${oldSecret}`, "malformed", `:${oldSecret}`, `other:short`, `other:${oldSecret},`, ` other:${oldSecret}`]) {
    configure(); process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS = previous;
    assert.throws(() => encryptionKeyringStatus(), /key|secret/i);
  }
  for (const id of ["bad/id", "", " old"]) {
    configure(); process.env.FUSION_ENCRYPTION_KEY_ID = id;
    assert.throws(() => encryptionKeyringStatus(), /key/i);
  }
  configure(true); delete process.env.FUSION_CONNECTION_SECRET;
  assert.throws(() => encryptWithKeyring("fixture", {}), /current|secret/i);
});
await test("prior keyring v1 stays readable but old module derivation is purpose allowlisted", () => {
  configure(true);
  assert.equal(decryptWithKeyring("model-budget", legacy("model-budget", { hello: "world" }, true)).keyId, "old");
  assert.throws(() => decryptWithKeyring("model-budget", legacy("model-budget", {})), /decrypt/);
});
await test("terminal tickets use only current keyring secret, even with dedicated override set", () => {
  configure(); process.env.FUSION_TERMINAL_SECRET = "fixture-override-secret-at-least-32-characters";
  const payload = { version: 1 as const, ownerId: owner, connectionId: "ssh-11111111-1111-4111-8111-111111111111", workspaceRoot: ".", expiresAt: Date.now() + 45_000, nonce: "a".repeat(32) };
  const old = issueTerminalTicket(payload);
  assert.deepEqual(verifyTerminalTicket(old), payload);
  const encoded = old.split(".")[0];
  const key = createHash("sha256").update("fusion/keyring/terminal-ticket/v1\0").update(oldSecret).digest();
  assert.equal(old.split(".")[1], createHmac("sha256", key).update("fusion/terminal-ticket/v1\0").update(encoded).digest("base64url"));
  configure(true);
  assert.throws(() => verifyTerminalTicket(old), /invalid/);
  assert.deepEqual(verifyTerminalTicket(issueTerminalTicket(payload)), payload);
  delete process.env.FUSION_TERMINAL_SECRET;
});
await test("preview web and worker reject connection-secret fallback", () => {
  configure(); delete process.env.FUSION_PREVIEW_RUNTIME_TOKEN;
  process.env.FUSION_PREVIEW_RUNTIME_URL = "http://127.0.0.1:4310";
  assert.equal(managedPreviewRuntimeStatus().enabled, false);
});
await test("preview worker refuses startup without dedicated token", () => {
  const result = spawnSync(process.execPath, ["scripts/preview-worker.mjs"], { env: { NODE_ENV: "test", PATH: process.env.PATH, PORT: "0", FUSION_CONNECTION_SECRET: oldSecret }, encoding: "utf8", timeout: 1500 });
  assert.equal(result.status, 1, "worker must exit before listening");
  assert.match(result.stderr, /FUSION_PREVIEW_RUNTIME_TOKEN is required/);
});
