import assert from "node:assert/strict";
import { mkdtemp, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-connections-"));
const previous = {
  root: process.env.FUSION_CONNECTION_DATA_ROOT,
  secret: process.env.FUSION_CONNECTION_SECRET,
  cookie: process.env.WORKOS_COOKIE_PASSWORD,
  keyId: process.env.FUSION_ENCRYPTION_KEY_ID,
  oldKeys: process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS,
};

try {
  process.env.FUSION_CONNECTION_DATA_ROOT = root;
  process.env.FUSION_CONNECTION_SECRET = "old-connection-secret-000000000000000000000000";
  process.env.FUSION_ENCRYPTION_KEY_ID = "old";
  delete process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS;
  delete process.env.WORKOS_COOKIE_PASSWORD;

  const connections = await import("../src/lib/server-connections");
  const ownerId = "workos-user:test-recovery";
  await connections.saveServerConnection(ownerId, {
    label: "example-compute-5",
    host: "10.168.1.146",
    port: 22,
    username: "example",
    rootPath: "/home/example/dev_env",
    authType: "privateKey",
    privateKey: "test-private-key",
    fingerprint: "SHA256:test-host-fingerprint",
  });
  assert.equal((await connections.listServerConnections(ownerId))[0]?.label, "example-compute-5");

  process.env.FUSION_CONNECTION_SECRET = "new-connection-secret-000000000000000000000000";
  process.env.FUSION_ENCRYPTION_KEY_ID = "new";
  await assert.rejects(
    connections.listServerConnections(ownerId),
    (error: unknown) => error instanceof connections.UnreadableServerConnectionStoreError,
  );

  const recovery = await connections.archiveUnreadableServerConnectionStore(ownerId);
  assert.equal(recovery.archived, true);
  assert.match(recovery.backup, /\.json\.unreadable-\d+\.bak$/);
  assert.deepEqual(await connections.listServerConnections(ownerId), []);
  assert.equal((await readdir(root)).some((file) => file.endsWith(".bak")), true);
  console.log("server connection recovery contract: ok");
} finally {
  if (previous.root === undefined) delete process.env.FUSION_CONNECTION_DATA_ROOT; else process.env.FUSION_CONNECTION_DATA_ROOT = previous.root;
  if (previous.secret === undefined) delete process.env.FUSION_CONNECTION_SECRET; else process.env.FUSION_CONNECTION_SECRET = previous.secret;
  if (previous.cookie === undefined) delete process.env.WORKOS_COOKIE_PASSWORD; else process.env.WORKOS_COOKIE_PASSWORD = previous.cookie;
  if (previous.keyId === undefined) delete process.env.FUSION_ENCRYPTION_KEY_ID; else process.env.FUSION_ENCRYPTION_KEY_ID = previous.keyId;
  if (previous.oldKeys === undefined) delete process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS; else process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS = previous.oldKeys;
  await rm(root, { recursive: true, force: true });
}
