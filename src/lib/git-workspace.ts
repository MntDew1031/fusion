import "server-only";

import type { Client } from "ssh2";
import type { StoredServerConnection } from "@/lib/server-connections";
import { getSftp, sftpRealpath, withSshClient } from "@/lib/ssh-client";
import { MOUNTED_GIT_UNAVAILABLE, assertManagedWorktreeBranchAvailable, assertManagedWorktreeLimit, gitMutationArguments, managedGitWorktreePath, parseGitBranches, parseGitHistory, parseGitStatus, parseGitWorktrees, safeGitPath, type GitWorkspaceMutation } from "@/lib/git-status";
import { safeWorkspaceRoot } from "@/lib/workspace-root";

export type { GitChange, GitWorkspaceStatus } from "@/lib/git-status";

const MAX_GIT_OUTPUT = 400_000;

export type GitDiffScope = "working" | "staged";

function shellQuote(value: string) {
  return `'${value.replaceAll("'", `'"'"'`)}'`;
}

function remoteExec(client: Client, root: string, args: readonly string[]) {
  const command = ["git", ...args].map(shellQuote).join(" ");
  return new Promise<string>((resolve, reject) => {
    client.exec(`cd ${shellQuote(root)} && ${command}`, (error, stream) => {
      if (error) { reject(error); return; }
      let stdout = "";
      let stderr = "";
      let exitCode = 1;
      stream.on("data", (chunk: Buffer) => {
        if (stdout.length < MAX_GIT_OUTPUT) stdout += chunk.toString("utf8");
      });
      stream.stderr.on("data", (chunk: Buffer) => {
        if (stderr.length < 16_000) stderr += chunk.toString("utf8");
      });
      stream.on("exit", (code: number | null) => { exitCode = code ?? 1; });
      stream.on("close", () => {
        if (exitCode === 0) resolve(stdout);
        else reject(new Error(stderr.trim() || "Git command failed."));
      });
    });
  });
}

async function remoteGit(connection: StoredServerConnection, args: readonly string[], workspaceRoot = ".") {
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const baseRoot = await sftpRealpath(sftp, connection.rootPath);
    const selectedRoot = safeWorkspaceRoot(workspaceRoot);
    const root = selectedRoot === "." ? baseRoot : await sftpRealpath(sftp, `${baseRoot}/${selectedRoot}`);
    if (root !== baseRoot && !root.startsWith(`${baseRoot}/`)) throw new Error("The selected Git workspace escaped the configured workspace.");
    return remoteExec(client, root, args);
  });
}

async function runGit(connection: StoredServerConnection | null, args: readonly string[], workspaceRoot = ".") {
  if (!connection) throw new Error(MOUNTED_GIT_UNAVAILABLE);
  return remoteGit(connection, args, workspaceRoot);
}

export async function readGitWorkspaceStatus(connection: StoredServerConnection | null, workspaceRoot = ".") {
  const [statusOutput, branchesOutput, historyOutput, worktreesOutput] = await Promise.all([
    runGit(connection, ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"], workspaceRoot),
    runGit(connection, ["branch", "--format=%(HEAD)%09%(refname:short)"], workspaceRoot),
    runGit(connection, ["log", "-n", "30", "--date=iso-strict", "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%aI%x1e"], workspaceRoot).catch(() => ""),
    runGit(connection, ["worktree", "list", "--porcelain", "-z"], workspaceRoot).catch(() => ""),
  ]);
  const status = parseGitStatus(statusOutput);
  const currentWorktreeName = safeWorkspaceRoot(workspaceRoot).split("/").at(-1) ?? null;
  const worktrees = await Promise.all(parseGitWorktrees(worktreesOutput).map(async (worktree) => {
    const worktreeStatus = await runGit(connection, ["-C", managedGitWorktreePath(worktree.name), "status", "--porcelain=v2", "-z", "--untracked-files=normal"], ".").catch(() => "");
    return { ...worktree, current: worktree.name === currentWorktreeName, dirty: Boolean(worktreeStatus) };
  }));
  return { ...status, branches: parseGitBranches(branchesOutput), history: parseGitHistory(historyOutput), worktrees };
}

export async function readGitWorkspaceDiff(
  connection: StoredServerConnection | null,
  inputPath: string,
  scope: GitDiffScope,
  workspaceRoot = ".",
) {
  const filePath = safeGitPath(inputPath);
  const args = ["diff", "--no-ext-diff", "--no-color", "--unified=3"];
  if (scope === "staged") args.push("--cached");
  args.push("--", filePath);
  const diff = await runGit(connection, args, workspaceRoot);
  return { path: filePath, scope, diff: diff.slice(0, MAX_GIT_OUTPUT), truncated: diff.length > MAX_GIT_OUTPUT };
}

export async function mutateGitWorkspace(
  connection: StoredServerConnection | null,
  mutation: GitWorkspaceMutation,
  workspaceRoot = ".",
) {
  if (mutation.action === "create-worktree") {
    const [listed, branches] = await Promise.all([
      runGit(connection, ["worktree", "list", "--porcelain", "-z"], ".").catch(() => ""),
      runGit(connection, ["branch", "--format=%(HEAD)%09%(refname:short)"], ".").catch(() => ""),
    ]);
    assertManagedWorktreeLimit(parseGitWorktrees(listed).length);
    assertManagedWorktreeBranchAvailable(parseGitBranches(branches), mutation.branch);
  }
  const commandRoot = mutation.action === "create-worktree" || mutation.action === "remove-worktree" ? "." : workspaceRoot;
  const output = await runGit(connection, gitMutationArguments(mutation), commandRoot);
  const status = await readGitWorkspaceStatus(connection, mutation.action === "remove-worktree" && safeWorkspaceRoot(workspaceRoot) === managedGitWorktreePath(mutation.name) ? "." : workspaceRoot);
  return {
    action: mutation.action,
    output: output.trim().slice(0, 16_000),
    status,
  };
}
