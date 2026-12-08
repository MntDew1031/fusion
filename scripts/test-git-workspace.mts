import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { assertManagedWorktreeBranchAvailable, assertManagedWorktreeLimit, gitMutationArguments, managedGitWorktreePath, parseGitBranches, parseGitHistory, parseGitStatus, parseGitWorktrees, safeGitBranchName, safeGitCommitMessage, safeGitPath, safeGitWorktreeName } from "../src/lib/git-status";

const status = parseGitStatus([
  "# branch.oid abcdef",
  "# branch.head feature/source-control",
  "# branch.upstream origin/feature/source-control",
  "# branch.ab +2 -1",
  "1 .M N... 100644 100644 100644 abc def src/changed file.ts",
  "1 A. N... 000000 100644 100644 000 def src/staged.ts",
  "2 R. N... 100644 100644 100644 abc def R100 src/new-name.ts",
  "src/old-name.ts",
  "? src/untracked.ts",
  "u UU N... 100644 100644 100644 100644 aaa bbb ccc src/conflicted file.ts",
  "",
].join("\0"));

assert.equal(status.branch, "feature/source-control");
assert.equal(status.upstream, "origin/feature/source-control");
assert.equal(status.ahead, 2);
assert.equal(status.behind, 1);
assert.equal(status.clean, false);
assert.deepEqual(status.changes, [
  { path: "src/changed file.ts", staged: null, unstaged: "M", untracked: false },
  { path: "src/staged.ts", staged: "A", unstaged: null, untracked: false },
  { path: "src/new-name.ts", originalPath: "src/old-name.ts", staged: "R", unstaged: null, untracked: false },
  { path: "src/untracked.ts", staged: null, unstaged: null, untracked: true },
  { path: "src/conflicted file.ts", staged: "U", unstaged: "U", untracked: false, conflicted: true },
]);

const detached = parseGitStatus("# branch.oid abc\0# branch.head (detached)\0");
assert.equal(detached.detached, true);
assert.equal(detached.branch, null);
assert.equal(detached.clean, true);

assert.equal(safeGitPath("src/app.tsx"), "src/app.tsx");
assert.throws(() => safeGitPath("../secret"), /inside the active workspace/);
assert.throws(() => safeGitPath("/etc/passwd"), /inside the active workspace/);

assert.deepEqual(gitMutationArguments({ action: "stage", paths: ["src/app.tsx"] }), ["add", "--", "src/app.tsx"]);
assert.deepEqual(gitMutationArguments({ action: "unstage", paths: ["src/app.tsx"] }), ["reset", "--quiet", "--", "src/app.tsx"]);
assert.deepEqual(gitMutationArguments({ action: "commit", message: "  Ship source control  " }), ["commit", "-m", "Ship source control"]);
assert.equal(safeGitCommitMessage("Ship source control"), "Ship source control");
assert.throws(() => safeGitCommitMessage("line one\nline two"), /single line/);
assert.throws(() => gitMutationArguments({ action: "stage", paths: ["../secret"] }), /inside the active workspace/);
assert.equal(safeGitBranchName("feature/runtime-depth"), "feature/runtime-depth");
assert.throws(() => safeGitBranchName("../escape"), /valid contained Git ref/);
assert.throws(() => safeGitBranchName("bad branch"), /valid contained Git ref/);
assert.equal(safeGitWorktreeName("task-123"), "task-123");
assert.throws(() => safeGitWorktreeName("../escape"), /Worktree names/);
assert.deepEqual(gitMutationArguments({ action: "create-worktree", name: "task-123", branch: "worktree/task-123", startPoint: "main" }), ["worktree", "add", "-b", "worktree/task-123", ".git/fusion-worktrees/task-123", "main"]);
assert.deepEqual(gitMutationArguments({ action: "remove-worktree", name: "task-123" }), ["worktree", "remove", ".git/fusion-worktrees/task-123"]);
assert.doesNotThrow(() => assertManagedWorktreeLimit(7));
assert.throws(() => assertManagedWorktreeLimit(8), /at most 8/);
assert.throws(() => assertManagedWorktreeBranchAvailable([{ name: "main", current: true }], "main"), /new branch/);
assert.deepEqual(parseGitBranches("*\tmain\n\tfeature/runtime-depth\n"), [
  { name: "main", current: true },
  { name: "feature/runtime-depth", current: false },
]);
assert.deepEqual(parseGitHistory("abcdef\x1fabcdef\x1fShip it\x1fFusion Test\x1f2026-08-15T12:00:00Z\x1e"), [{
  hash: "abcdef",
  shortHash: "abcdef",
  subject: "Ship it",
  author: "Fusion Test",
  authoredAt: "2026-08-15T12:00:00Z",
}]);
assert.deepEqual(parseGitWorktrees("worktree /workspace/.git/fusion-worktrees/task-123\0HEAD abcdef\0branch refs/heads/worktree/task-123\0\0"), [{ name: "task-123", branch: "worktree/task-123", head: "abcdef", current: false, dirty: false }]);

const workspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const actionRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-action-runtime.ts", import.meta.url), "utf8");
const sourceDialogActionsSource = readFileSync(new URL("../src/hooks/use-workspace-source-dialog-actions.ts", import.meta.url), "utf8");
assert.match(workspaceSource, /useWorkspaceActionRuntime\(coreRuntime\)/);
assert.match(actionRuntimeSource, /useWorkspaceSourceDialogActions\(\{/);
assert.doesNotMatch(workspaceSource, /const saveBranch = async/);
assert.doesNotMatch(workspaceSource, /const suggestedBranch = `worktree\//);
assert.match(sourceDialogActionsSource, /options\.status\?\.branches\?\.some/);
assert.match(sourceDialogActionsSource, /action: exists \? "switch-branch" : "create-branch"/);
assert.match(sourceDialogActionsSource, /task-\$\{createThreadId\(\)\.slice\(-5\)\}/);

const fixture = mkdtempSync(join(tmpdir(), "fusion-git-"));
const git = (...args: readonly string[]) => execFileSync("git", args, { cwd: fixture, encoding: "utf8" });
try {
  git("init", "--quiet");
  git("config", "user.email", "fusion@example.invalid");
  git("config", "user.name", "Fusion Test");
  writeFileSync(join(fixture, "tracked.txt"), "baseline\n");
  git("add", "--", "tracked.txt");
  git("commit", "--quiet", "-m", "baseline");
  const initialBranch = git("branch", "--show-current").trim();

  writeFileSync(join(fixture, "tracked.txt"), "changed\n");
  writeFileSync(join(fixture, "new.txt"), "new\n");
  git(...gitMutationArguments({ action: "stage", paths: ["tracked.txt"] }));
  let fixtureStatus = parseGitStatus(git("status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"));
  assert.equal(fixtureStatus.changes.find((change) => change.path === "tracked.txt")?.staged, "M");

  git(...gitMutationArguments({ action: "unstage", paths: ["tracked.txt"] }));
  fixtureStatus = parseGitStatus(git("status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"));
  assert.equal(fixtureStatus.changes.find((change) => change.path === "tracked.txt")?.unstaged, "M");

  git(...gitMutationArguments({ action: "stage", paths: ["tracked.txt", "new.txt"] }));
  git(...gitMutationArguments({ action: "commit", message: "Ship source control" }));
  fixtureStatus = parseGitStatus(git("status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"));
  assert.equal(fixtureStatus.clean, true);
  assert.equal(git("log", "-1", "--pretty=%s").trim(), "Ship source control");

  git(...gitMutationArguments({ action: "create-branch", name: "feature/runtime-depth" }));
  assert.equal(git("branch", "--show-current").trim(), "feature/runtime-depth");
  git(...gitMutationArguments({ action: "switch-branch", name: initialBranch }));
  assert.equal(git("branch", "--show-current").trim(), initialBranch);
  const branches = parseGitBranches(git("branch", "--format=%(HEAD)%09%(refname:short)"));
  assert.equal(branches.find((branch) => branch.name === initialBranch)?.current, true);
  assert.equal(branches.some((branch) => branch.name === "feature/runtime-depth"), true);
  const history = parseGitHistory(git("log", "--max-count=30", "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%aI%x1e"));
  assert.equal(history[0]?.subject, "Ship source control");

  git(...gitMutationArguments({ action: "create-worktree", name: "isolated-task", branch: "worktree/isolated-task", startPoint: initialBranch }));
  const worktrees = parseGitWorktrees(git("worktree", "list", "--porcelain", "-z"));
  assert.deepEqual(worktrees.map((worktree) => worktree.name), ["isolated-task"]);
  writeFileSync(join(fixture, managedGitWorktreePath("isolated-task"), "worktree.txt"), "isolated\n");
  assert.equal(git("status", "--porcelain=v2", "--untracked-files=normal").trim(), "");
  assert.throws(() => git(...gitMutationArguments({ action: "remove-worktree", name: "isolated-task" })));
  rmSync(join(fixture, managedGitWorktreePath("isolated-task"), "worktree.txt"));
  git(...gitMutationArguments({ action: "remove-worktree", name: "isolated-task" }));
  assert.equal(parseGitWorktrees(git("worktree", "list", "--porcelain", "-z")).length, 0);

  git("branch", "conflict-side");
  writeFileSync(join(fixture, "tracked.txt"), "main side\n");
  git("add", "--", "tracked.txt");
  git("commit", "--quiet", "-m", "main side");
  git("switch", "--quiet", "conflict-side");
  writeFileSync(join(fixture, "tracked.txt"), "branch side\n");
  git("add", "--", "tracked.txt");
  git("commit", "--quiet", "-m", "branch side");
  assert.throws(() => git("merge", initialBranch));
  fixtureStatus = parseGitStatus(git("status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"));
  assert.equal(fixtureStatus.changes.find((change) => change.path === "tracked.txt")?.conflicted, true);
  writeFileSync(join(fixture, "tracked.txt"), "resolved\n");
  git(...gitMutationArguments({ action: "stage", paths: ["tracked.txt"] }));
  fixtureStatus = parseGitStatus(git("status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"));
  assert.equal(fixtureStatus.changes.some((change) => change.conflicted), false);
  git("merge", "--abort");
} finally {
  rmSync(fixture, { recursive: true, force: true });
}

console.log("Git workspace parser, containment, and mutation checks passed.");
