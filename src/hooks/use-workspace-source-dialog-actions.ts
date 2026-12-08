"use client";

import type { RefObject } from "react";
import type { WorkspaceSourceControlDialogHostHandle } from "@/components/workspace/workspace-source-control-dialog-host";
import { createThreadId } from "@/components/workspace/ide-workspace-utils";
import type { GitWorkspaceStatus } from "@/lib/git-status";
import type { GitMutation } from "@/hooks/use-source-control-controller";
import { useStableEvent } from "@/hooks/use-stable-event";

export interface WorkspaceSourceDialogActionsOptions {
  readonly enabled: boolean;
  readonly status: GitWorkspaceStatus | null;
  readonly fallbackBranch: string;
  readonly dialogRef: RefObject<WorkspaceSourceControlDialogHostHandle | null>;
  readonly setError: (error: string | null) => void;
  readonly runMutation: (mutation: GitMutation, mutationKey: string) => Promise<boolean>;
}

export function useWorkspaceSourceDialogActions(options: WorkspaceSourceDialogActionsOptions) {
  const openBranchPicker = useStableEvent(() => {
    options.setError(null);
    options.dialogRef.current?.openBranch(options.status?.branch ?? options.fallbackBranch);
  });

  const saveBranch = useStableEvent(async (draft: string) => {
    const next = draft.trim();
    if (!next || !options.enabled) return false;
    const exists = options.status?.branches?.some((branch) => branch.name === next) ?? false;
    return options.runMutation(
      { action: exists ? "switch-branch" : "create-branch", name: next },
      `branch:${next}`,
    );
  });

  const openWorktreeDialog = useStableEvent(() => {
    const suggestedBranch = `worktree/${new Date().toISOString().slice(0, 10)}`;
    options.setError(null);
    options.dialogRef.current?.openCreateWorktree(
      `task-${createThreadId().slice(-5)}`,
      suggestedBranch,
    );
  });

  return {
    openBranchPicker,
    saveBranch,
    openWorktreeDialog,
  };
}
