"use client";

import { useCallback, useState } from "react";
import type { GitDiffPayload } from "@/components/workspace/git-diff-viewer";
import type { GitChange, GitWorkspaceStatus } from "@/lib/git-status";

export type GitMutation =
  | { action: "stage" | "unstage"; paths: string[] }
  | { action: "commit"; message: string }
  | { action: "create-branch" | "switch-branch"; name: string }
  | { action: "create-worktree"; name: string; branch: string; startPoint?: string }
  | { action: "remove-worktree"; name: string };

type GitMutationPayload = {
  action: GitMutation["action"];
  output: string;
  status: GitWorkspaceStatus;
};

interface SourceControlWorkspace {
  connectionId: string;
  workspaceRoot: string;
}

interface SourceControlControllerOptions {
  enabled: boolean;
  workspace: SourceControlWorkspace;
  onBranchChanged: (branch: string) => void;
  onNotice: (message: string) => void;
}

const mutationNotice = (mutation: GitMutation) => {
  switch (mutation.action) {
    case "stage": return "File staged.";
    case "unstage": return "File unstaged.";
    case "commit": return "Staged changes committed.";
    case "create-branch": return `Created and switched to ${mutation.name}.`;
    case "switch-branch": return `Switched to ${mutation.name}.`;
    case "create-worktree": return `Created worktree ${mutation.name}.`;
    case "remove-worktree": return `Removed worktree ${mutation.name}.`;
  }
};

export function useSourceControlController({
  enabled,
  workspace,
  onBranchChanged,
  onNotice,
}: SourceControlControllerOptions) {
  const [status, setStatus] = useState<GitWorkspaceStatus | null>(null);
  const [statusState, setStatusState] = useState<"idle" | "loading" | "ready" | "error">("idle");
  const [error, setError] = useState<string | null>(null);
  const [diff, setDiff] = useState<GitDiffPayload | null>(null);
  const [diffLoading, setDiffLoading] = useState<string | null>(null);
  const [mutationKey, setMutationKey] = useState<string | null>(null);
  const [commitMessage, setCommitMessage] = useState("");

  const sourceControlUrl = useCallback((params: Record<string, string> = {}) => {
    const query = new URLSearchParams(params);
    if (workspace.connectionId.startsWith("ssh-")) query.set("connectionId", workspace.connectionId);
    if (workspace.workspaceRoot !== ".") query.set("workspaceRoot", workspace.workspaceRoot);
    return `/api/source-control${query.size ? `?${query.toString()}` : ""}`;
  }, [workspace.connectionId, workspace.workspaceRoot]);

  const refresh = useCallback(async () => {
    if (!enabled) return;
    setStatusState("loading");
    setError(null);
    try {
      const response = await fetch(sourceControlUrl(), { cache: "no-store" });
      const payload = await response.json() as GitWorkspaceStatus & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Source control could not be refreshed.");
      setStatus(payload);
      setStatusState("ready");
      if (payload.branch) onBranchChanged(payload.branch);
    } catch (cause) {
      setStatus(null);
      setStatusState("error");
      setError(cause instanceof Error ? cause.message : "Source control could not be refreshed.");
    }
  }, [enabled, onBranchChanged, sourceControlUrl]);

  const openDiff = useCallback(async (change: GitChange, scope: "working" | "staged") => {
    const key = `${scope}:${change.path}`;
    setDiffLoading(key);
    setError(null);
    try {
      const response = await fetch(sourceControlUrl({ path: change.path, scope }), { cache: "no-store" });
      const payload = await response.json() as GitDiffPayload & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "The Git diff could not be loaded.");
      setDiff(payload);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "The Git diff could not be loaded.");
    } finally {
      setDiffLoading(null);
    }
  }, [sourceControlUrl]);

  const runMutation = useCallback(async (mutation: GitMutation, nextMutationKey: string) => {
    setMutationKey(nextMutationKey);
    setError(null);
    try {
      const response = await fetch("/api/source-control", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...mutation,
          workspaceRoot: workspace.workspaceRoot,
          ...(workspace.connectionId.startsWith("ssh-") ? { connectionId: workspace.connectionId } : {}),
        }),
      });
      const payload = await response.json() as GitMutationPayload & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "The source-control action could not be completed.");
      setStatus(payload.status);
      setStatusState("ready");
      setDiff(null);
      if (payload.status.branch) onBranchChanged(payload.status.branch);
      if (mutation.action === "commit") setCommitMessage("");
      onNotice(mutationNotice(mutation));
      return true;
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "The source-control action could not be completed.");
      return false;
    } finally {
      setMutationKey(null);
    }
  }, [onBranchChanged, onNotice, workspace.connectionId, workspace.workspaceRoot]);

  const reset = useCallback(() => {
    setStatus(null);
    setStatusState("idle");
    setError(null);
    setDiff(null);
    setDiffLoading(null);
    setMutationKey(null);
    setCommitMessage("");
  }, []);

  return {
    status,
    statusState,
    error,
    setError,
    diff,
    closeDiff: () => setDiff(null),
    diffLoading,
    mutationKey,
    commitMessage,
    setCommitMessage,
    refresh,
    openDiff,
    runMutation,
    reset,
  };
}
