import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-git-remotes-"));
process.env.FUSION_GIT_REMOTE_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-git-remote-test-secret-at-least-32-characters";
process.env.FUSION_GIT_REMOTE_HOST_ALLOWLIST = "gitea.example.test,github.com";

const {
  assertGitRemoteBaseUrlAllowed,
  createGitRemote,
  deleteGitRemote,
  enabledGitRemotes,
  gitRemoteUrl,
  listGitRemotes,
  listStoredGitRemotes,
  updateGitRemote,
} = await import("../src/lib/git-remotes");

try {
  assert.equal(assertGitRemoteBaseUrlAllowed("https://gitea.example.test").hostname, "gitea.example.test");
  assert.throws(() => assertGitRemoteBaseUrlAllowed("http://gitea.example.test"), /must use HTTPS/);
  assert.throws(() => assertGitRemoteBaseUrlAllowed("https://metadata.example.invalid"), /FUSION_GIT_REMOTE_HOST_ALLOWLIST/);

  const created = await createGitRemote("owner-a", {
    name: "project-origin",
    provider: "gitea",
    baseUrl: "https://gitea.example.test",
    repository: "fusion/project",
    username: "fusion-user",
    token: "top-secret-token",
    workspaceKey: "server-mounted",
    enabled: true,
  });
  assert.equal(created.hasToken, true);
  assert.equal(created.remoteUrl, "https://gitea.example.test/fusion/project.git");
  assert.equal("token" in created, false);
  assert.equal(gitRemoteUrl({ baseUrl: created.baseUrl, repository: created.repository }), created.remoteUrl);
  assert.equal((await enabledGitRemotes("owner-a", "server-mounted")).length, 1);
  assert.equal((await enabledGitRemotes("owner-a", "server-other")).length, 0);
  assert.equal((await listGitRemotes("owner-b")).length, 0);

  const storedFiles = await Promise.all((await readdir(root)).map((entry) => readFile(path.join(root, entry), "utf8")));
  assert.equal(storedFiles.some((value) => value.includes("top-secret-token") || value.includes("owner-a")), false);

  const updated = await updateGitRemote("owner-a", {
    id: created.id,
    username: "updated-user",
    workspaceKey: "server-mounted",
    enabled: false,
  });
  assert.equal(updated.username, "updated-user");
  assert.equal(updated.hasToken, true);
  assert.equal((await enabledGitRemotes("owner-a", "server-mounted")).length, 0);
  assert.equal((await listStoredGitRemotes("owner-a"))[0]?.token, "top-secret-token");

  assert.deepEqual(await deleteGitRemote("owner-a", created.id), { deleted: true });
  assert.equal((await listGitRemotes("owner-a")).length, 0);
} finally {
  await rm(root, { recursive: true, force: true });
  delete process.env.FUSION_GIT_REMOTE_DATA_ROOT;
  delete process.env.FUSION_CONNECTION_SECRET;
  delete process.env.FUSION_GIT_REMOTE_HOST_ALLOWLIST;
}

console.log("Fusion identity-scoped encrypted Git remote regression passed.");
