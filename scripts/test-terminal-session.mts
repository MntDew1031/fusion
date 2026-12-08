import assert from "node:assert/strict";
import { createHmac, randomBytes } from "node:crypto";
import path from "node:path";
import { currentKeyringSigningKey } from "../src/lib/encryption-keyring";
import { issueTerminalTicket, verifyTerminalTicket } from "../src/lib/terminal-ticket";
import { resolveTerminalCwd, tokenizeCommandLine, validatedTerminalCommand } from "../src/lib/terminal-policy";
import { managedWorktreeRoot, safeWorkspaceRoot } from "../src/lib/workspace-root";

process.env.FUSION_CONNECTION_SECRET = "fusion-terminal-test-secret-at-least-32-characters";
const payload = {
  version: 1 as const,
  ownerId: "fusion-owner",
  connectionId: "ssh-11111111-1111-4111-8111-111111111111",
  workspaceRoot: ".",
  expiresAt: Date.now() + 45_000,
  nonce: randomBytes(16).toString("hex"),
};
assert.throws(() => issueTerminalTicket({ ...payload, connectionId: "mounted" }), /isolated execution runtime/);
const legacyMountedPayload = Buffer.from(JSON.stringify({ ...payload, connectionId: "mounted" })).toString("base64url");
const legacySignature = createHmac("sha256", currentKeyringSigningKey("terminal-ticket"))
  .update("fusion/terminal-ticket/v1\0").update(legacyMountedPayload).digest("base64url");
assert.throws(() => verifyTerminalTicket(`${legacyMountedPayload}.${legacySignature}`), /isolated execution runtime/);
const ticket = issueTerminalTicket(payload);
assert.deepEqual(verifyTerminalTicket(ticket), payload);
assert.throws(() => verifyTerminalTicket(`${ticket.slice(0, -1)}x`), /invalid/);
assert.throws(() => verifyTerminalTicket(issueTerminalTicket({ ...payload, expiresAt: Date.now() - 1 })), /expired/);

assert.deepEqual(tokenizeCommandLine("npm test -- --runInBand"), ["npm", "test", "--", "--runInBand"]);
assert.deepEqual(validatedTerminalCommand("git status --short"), { executable: "git", args: ["status", "--short"], command: "git status --short" });
assert.throws(() => validatedTerminalCommand("rm -rf ."), /blocked/);
assert.throws(() => validatedTerminalCommand("npm test && whoami"), /operators/);
assert.equal(resolveTerminalCwd("/workspace", "src/test"), path.resolve("/workspace", "src", "test"));
assert.throws(() => resolveTerminalCwd("/workspace", "../data"), /inside the workspace/);
assert.equal(managedWorktreeRoot("task-123"), ".git/fusion-worktrees/task-123");
assert.equal(safeWorkspaceRoot(".git/fusion-worktrees/task-123"), ".git/fusion-worktrees/task-123");
assert.throws(() => safeWorkspaceRoot("../outside"), /managed Git worktree/);

const worktreeTicket = verifyTerminalTicket(issueTerminalTicket({ ...payload, workspaceRoot: managedWorktreeRoot("task-123"), nonce: randomBytes(16).toString("hex") }));
assert.equal(worktreeTicket.workspaceRoot, ".git/fusion-worktrees/task-123");

console.log("Terminal ticket, command policy, and workspace containment checks passed.");
