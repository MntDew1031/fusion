import "server-only";

import { currentKeyringSigningKey } from "@/lib/encryption-keyring";
import { createHmac, timingSafeEqual } from "node:crypto";
import type { Client } from "ssh2";
import type { StoredServerConnection } from "@/lib/server-connections";
import type { StoredGitRemote } from "@/lib/git-remotes";
import { gitRemoteUrl } from "@/lib/git-remotes";
import { MOUNTED_GIT_UNAVAILABLE, parseGitHistory, safeGitBranchName, type GitCommitSummary } from "@/lib/git-status";
import { getSftp, remotePath, sftpRealpath, withSshClient } from "@/lib/ssh-client";
import { safeWorkspaceRoot } from "@/lib/workspace-root";

const MAX_OUTPUT = 256_000;

export type GitPushReview = {
  remoteId: string;
  remoteName: string;
  remoteUrl: string;
  branch: string;
  localHead: string;
  remoteHead: string | null;
  commits: GitCommitSummary[];
  truncated: boolean;
  reviewToken: string;
};

function shellQuote(value: string) {
  return `'${value.replaceAll("'", `'"'"'`)}'`;
}

async function remoteRoot(client: Client, connection: StoredServerConnection, workspaceRoot: string) {
  const sftp = await getSftp(client);
  const base = await sftpRealpath(sftp, connection.rootPath);
  const selectedRoot = safeWorkspaceRoot(workspaceRoot);
  const selected = selectedRoot === "." ? base : await sftpRealpath(sftp, remotePath(base, selectedRoot));
  if (selected !== base && !selected.startsWith(`${base}/`)) throw new Error("The selected Git workspace escaped the configured workspace.");
  return selected;
}

function remoteGit(client: Client, root: string, args: readonly string[]) {
  const command = ["git", ...args].map(shellQuote).join(" ");
  return new Promise<{ exitCode: number; stdout: string; stderr: string }>((resolve, reject) => {
    client.exec(`cd ${shellQuote(root)} && ${command}`, (error, stream) => {
      if (error) { reject(error); return; }
      let stdout = "";
      let stderr = "";
      let exitCode = 1;
      stream.on("data", (chunk: Buffer) => { if (stdout.length < MAX_OUTPUT) stdout += chunk.toString("utf8"); });
      stream.stderr.on("data", (chunk: Buffer) => { if (stderr.length < MAX_OUTPUT) stderr += chunk.toString("utf8"); });
      stream.on("exit", (code: number | null) => { exitCode = code ?? 1; });
      stream.on("close", () => resolve({ exitCode, stdout, stderr }));
    });
  });
}

function remoteAuthenticatedGit(client: Client, root: string, remote: StoredGitRemote, args: readonly string[]) {
  const command = ["git", ...args].map(shellQuote).join(" ");
  const script = `set -eu\ncd ${shellQuote(root)}\naskpass=$(mktemp \"\${TMPDIR:-/tmp}/fusion-git-askpass.XXXXXX\")\ntrap 'rm -f \"$askpass\"' EXIT\ncat >\"$askpass\" <<'FUSION_ASKPASS'\n#!/bin/sh\ncase \"$1\" in *Username*) printf '%s\\n' \"$FUSION_GIT_USERNAME\" ;; *) printf '%s\\n' \"$FUSION_GIT_TOKEN\" ;; esac\nFUSION_ASKPASS\nchmod 700 \"$askpass\"\nFUSION_GIT_USERNAME=${shellQuote(remote.username)} FUSION_GIT_TOKEN=${shellQuote(remote.token)} GIT_ASKPASS=\"$askpass\" GIT_TERMINAL_PROMPT=0 ${command}\n`;
  return new Promise<{ exitCode: number; stdout: string; stderr: string }>((resolve, reject) => {
    client.exec("sh -s", (error, stream) => {
      if (error) { reject(error); return; }
      let stdout = "";
      let stderr = "";
      let exitCode = 1;
      stream.on("data", (chunk: Buffer) => { if (stdout.length < MAX_OUTPUT) stdout += chunk.toString("utf8"); });
      stream.stderr.on("data", (chunk: Buffer) => { if (stderr.length < MAX_OUTPUT) stderr += chunk.toString("utf8"); });
      stream.on("exit", (code: number | null) => { exitCode = code ?? 1; });
      stream.on("close", () => resolve({ exitCode, stdout, stderr }));
      stream.end(script);
    });
  });
}

function reviewPayload(ownerId: string, workspaceKey: string, review: Omit<GitPushReview, "commits" | "truncated" | "reviewToken">) {
  return JSON.stringify({ ownerId, workspaceKey, ...review });
}

function signReview(ownerId: string, workspaceKey: string, review: Omit<GitPushReview, "commits" | "truncated" | "reviewToken">) {
  return createHmac("sha256", currentKeyringSigningKey("git-push-review")).update("fusion/git-push-review/v1\0").update(reviewPayload(ownerId, workspaceKey, review)).digest("base64url");
}

function verifyReviewToken(ownerId: string, workspaceKey: string, review: Omit<GitPushReview, "commits" | "truncated" | "reviewToken">, provided: string) {
  const expected = Buffer.from(signReview(ownerId, workspaceKey, review));
  const actual = Buffer.from(provided);
  if (expected.length !== actual.length || !timingSafeEqual(expected, actual)) throw new Error("The push review expired or changed. Review the push again.");
}

async function prepareWithRunners(
  ownerId: string,
  workspaceKey: string,
  remote: StoredGitRemote,
  branchInput: string,
  git: (args: readonly string[]) => Promise<{ exitCode: number; stdout: string; stderr: string }>,
  authenticatedGit: (args: readonly string[]) => Promise<{ exitCode: number; stdout: string; stderr: string }>,
) {
  const branch = safeGitBranchName(branchInput);
  const remoteUrl = gitRemoteUrl(remote);
  const local = await git(["rev-parse", `refs/heads/${branch}`]);
  if (local.exitCode !== 0) throw new Error(local.stderr.trim() || "The local branch no longer exists.");
  const localHead = local.stdout.trim();
  const listed = await authenticatedGit(["ls-remote", "--heads", remoteUrl, `refs/heads/${branch}`]);
  if (listed.exitCode !== 0) throw new Error(listed.stderr.trim() || "Fusion could not inspect the remote branch.");
  const remoteHeadCandidate = listed.stdout.trim().split(/\s+/)[0] || null;
  const remoteHead = remoteHeadCandidate && /^[a-f0-9]{40,64}$/.test(remoteHeadCandidate) ? remoteHeadCandidate : null;
  if (remoteHeadCandidate && !remoteHead) throw new Error("Fusion received an invalid remote branch reference.");
  if (remoteHead) {
    const known = await git(["cat-file", "-e", `${remoteHead}^{commit}`]);
    if (known.exitCode !== 0) throw new Error("The remote branch contains commits not available in this workspace. Fetch or pull them before reviewing a push.");
    const ancestor = await git(["merge-base", "--is-ancestor", remoteHead, localHead]);
    if (ancestor.exitCode !== 0) throw new Error("The remote branch is not an ancestor of this local branch. Pull or reconcile it before pushing; Fusion will not force-push.");
  }
  const range = remoteHead ? `${remoteHead}..${localHead}` : localHead;
  const history = await git(["log", "-n", "31", "--date=iso-strict", "--pretty=format:%H%x1f%h%x1f%s%x1f%an%x1f%aI%x1e", range]);
  const commits = history.exitCode === 0 ? parseGitHistory(history.stdout) : [];
  if (remoteHead === localHead || commits.length === 0) throw new Error("This branch has no reviewed commits to push.");
  const base = { remoteId: remote.id, remoteName: remote.name, remoteUrl, branch, localHead, remoteHead };
  return { ...base, commits: commits.slice(0, 30), truncated: commits.length > 30, reviewToken: signReview(ownerId, workspaceKey, base) };
}

export async function prepareGitPushReview(options: {
  ownerId: string;
  workspaceKey: string;
  connection: StoredServerConnection | null;
  workspaceRoot: string;
  remote: StoredGitRemote;
  branch: string;
}) {
  const { connection } = options;
  if (!connection) throw new Error(MOUNTED_GIT_UNAVAILABLE);
  return withSshClient(connection, false, async (client) => {
    const root = await remoteRoot(client, connection, options.workspaceRoot);
    return prepareWithRunners(options.ownerId, options.workspaceKey, options.remote, options.branch, (args) => remoteGit(client, root, args), (args) => remoteAuthenticatedGit(client, root, options.remote, args));
  });
}

export async function applyReviewedGitPush(options: {
  ownerId: string;
  workspaceKey: string;
  connection: StoredServerConnection | null;
  workspaceRoot: string;
  remote: StoredGitRemote;
  branch: string;
  localHead: string;
  remoteHead: string | null;
  reviewToken: string;
}) {
  const { connection } = options;
  if (!connection) throw new Error(MOUNTED_GIT_UNAVAILABLE);
  const review = await prepareGitPushReview(options);
  const base = { remoteId: review.remoteId, remoteName: review.remoteName, remoteUrl: review.remoteUrl, branch: review.branch, localHead: review.localHead, remoteHead: review.remoteHead };
  verifyReviewToken(options.ownerId, options.workspaceKey, base, options.reviewToken);
  if (review.localHead !== options.localHead || review.remoteHead !== options.remoteHead) throw new Error("The local or remote branch changed after review. Review the push again.");
  const args = ["push", "--porcelain", review.remoteUrl, `refs/heads/${review.branch}:refs/heads/${review.branch}`];
  const result = await withSshClient(connection, false, async (client) => {
    return remoteAuthenticatedGit(client, await remoteRoot(client, connection, options.workspaceRoot), options.remote, args);
  });
  if (result.exitCode !== 0) throw new Error(result.stderr.trim() || result.stdout.trim() || "The reviewed push failed.");
  return { pushed: true, remoteId: review.remoteId, remoteName: review.remoteName, branch: review.branch, localHead: review.localHead, output: `${result.stdout}\n${result.stderr}`.trim().slice(0, 16_000) };
}
