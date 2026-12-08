import assert from "node:assert/strict";
import { applyReviewedGitPush, prepareGitPushReview } from "../src/lib/git-push";
import { mutateGitWorkspace, readGitWorkspaceDiff, readGitWorkspaceStatus } from "../src/lib/git-workspace";

const storedRemote = {
  id: "11111111-1111-4111-8111-111111111111",
  name: "origin-review",
  provider: "gitea" as const,
  baseUrl: "https://example.invalid",
  repository: "fusion/project",
  username: "fusion-user",
  token: "fixture-only",
  enabledWorkspaceKeys: ["server-mounted"],
  createdAt: "2026-08-16T12:00:00.000Z",
  updatedAt: "2026-08-16T12:00:00.000Z",
};
const options = {
  ownerId: "fixture-owner",
  workspaceKey: "server-mounted",
  connection: null,
  workspaceRoot: ".",
  remote: storedRemote,
  branch: "main",
};

await assert.rejects(prepareGitPushReview(options), /Mounted Git requires an isolated execution runtime/);
await assert.rejects(applyReviewedGitPush({ ...options, localHead: "a".repeat(40), remoteHead: null, reviewToken: "a".repeat(43) }), /Mounted Git requires an isolated execution runtime/);
await assert.rejects(readGitWorkspaceStatus(null), /Mounted Git requires an isolated execution runtime/);
await assert.rejects(readGitWorkspaceDiff(null, "README.md", "working"), /Mounted Git requires an isolated execution runtime/);
await assert.rejects(mutateGitWorkspace(null, { action: "commit", message: "Fixture" }), /Mounted Git requires an isolated execution runtime/);

console.log("Mounted Git review, push, status, diff, and mutation are unavailable without isolation.");
