"use client";

import type { Dispatch, SetStateAction } from "react";
import type {
  GitPushRemoteSummary,
  GitPushReview,
} from "@/components/workspace/workspace-git-push-dialog-host";
import {
  cloneFiles,
  type BrowserWorkspaceSnapshot,
  type WorkspaceTreeSelection,
} from "@/components/workspace/ide-workspace-utils";
import type { GitMutation } from "@/hooks/use-source-control-controller";
import type {
  ServerWorkspaceDescriptor,
  ServerWorkspacePayload,
} from "@/hooks/use-workspace-connection-controller";
import { useStableEvent } from "@/hooks/use-stable-event";
import type { EditorFile, EditorSnapshot } from "@/lib/editor-types";
import type { GitWorkspaceStatus } from "@/lib/git-status";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import type { WorkspacePreference } from "@/lib/workspace-config";
import {
  setWorkspacePaneOpen,
  type WorkspaceLayout,
  type WorkspacePaneKind,
} from "@/lib/workspace-layout";
import { managedWorktreeNameFromRoot, managedWorktreeRoot } from "@/lib/workspace-root";


export interface WorkspaceSourceActionsOptions {
  readonly workspacePreference: WorkspacePreference;
  readonly serverWorkspace: ServerWorkspaceDescriptor;
  readonly hasGitRepository: boolean;
  readonly files: readonly EditorFile[];
  readonly workspaceFolders: readonly string[];
  readonly expandedFolders: readonly string[];
  readonly selectedFolder: string;
  readonly selectedTreeEntry: WorkspaceTreeSelection;
  readonly activePath: string;
  readonly openPaths: readonly string[];
  readonly terminalRunning: boolean;
  readonly gitStatus: GitWorkspaceStatus | null;
  readonly ownedStorageKey: (key: string) => string;
  readonly captureBrowserWorkspace: (snapshot: BrowserWorkspaceSnapshot) => void;
  readonly restoreBrowserWorkspace: () => BrowserWorkspaceSnapshot;
  readonly loadServerWorkspaceSnapshot: (
    connectionLabel?: string,
    connectionId?: string,
    workspaceRoot?: string,
  ) => Promise<ServerWorkspacePayload>;
  readonly persistWorkspacePreference: (preference: WorkspacePreference) => void;
  readonly setFiles: Dispatch<SetStateAction<EditorFile[]>>;
  readonly setWorkspaceFolders: Dispatch<SetStateAction<string[]>>;
  readonly setExpandedFolders: Dispatch<SetStateAction<string[]>>;
  readonly setSelectedFolder: Dispatch<SetStateAction<string>>;
  readonly setSelectedTreeEntry: Dispatch<SetStateAction<WorkspaceTreeSelection>>;
  readonly setActivePath: Dispatch<SetStateAction<string>>;
  readonly setOpenPaths: Dispatch<SetStateAction<string[]>>;
  readonly setBranchName: Dispatch<SetStateAction<string>>;
  readonly setActiveView: (view: "chat") => void;
  readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
  readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly setActiveMobilePane: Dispatch<SetStateAction<WorkspacePaneKind>>;
  readonly setSourceControlOpen: Dispatch<SetStateAction<boolean>>;
  readonly setExplorerOpen: Dispatch<SetStateAction<boolean>>;
  readonly setChangesOpen: Dispatch<SetStateAction<boolean>>;
  readonly synchronizeClientWorkspace: (
    files: EditorFile[],
    activePath: string,
    selection: EditorSnapshot["selection"],
  ) => void;
  readonly refreshSourceControl: () => Promise<void>;
  readonly resetSourceControl: () => void;
  readonly runGitMutation: (mutation: GitMutation, mutationKey: string) => Promise<boolean>;
  readonly setGitStatusError: Dispatch<SetStateAction<string | null>>;
  readonly resetTerminalWorkspace: () => void;
  readonly resetTerminalTransport: () => void;
  readonly showNotice: (message: string) => void;
}

export function useWorkspaceSourceActions(options: WorkspaceSourceActionsOptions) {
  const saveWorkspace = useStableEvent(async (preference: WorkspacePreference, load: boolean) => {
    if (preference.mode === "server" && load) {
      if (options.workspacePreference.mode === "browser") {
        options.captureBrowserWorkspace({
          files: cloneFiles([...options.files]),
          folders: [...options.workspaceFolders],
          expandedFolders: [...options.expandedFolders],
          selectedFolder: options.selectedFolder,
          selectedTreeEntry: { ...options.selectedTreeEntry },
          activePath: options.activePath,
          openPaths: [...options.openPaths],
        });
      }
      const previousPreference = options.workspacePreference;
      options.persistWorkspacePreference(preference);
      try {
        await options.loadServerWorkspaceSnapshot(
          preference.label,
          preference.connectionId ?? "mounted",
          preference.workspaceRoot ?? ".",
        );
        options.setIdeOpen(true);
      } catch (error) {
        options.persistWorkspacePreference(previousPreference);
        throw error;
      }
    } else if (preference.mode === "browser" && options.workspacePreference.mode === "server") {
      const snapshot = options.restoreBrowserWorkspace();
      options.setFiles(snapshot.files);
      options.setWorkspaceFolders([...snapshot.folders]);
      options.setExpandedFolders([...snapshot.expandedFolders]);
      options.setSelectedFolder(snapshot.selectedFolder);
      options.setSelectedTreeEntry({ ...snapshot.selectedTreeEntry });
      options.setActivePath(snapshot.activePath);
      options.setOpenPaths([...snapshot.openPaths]);
      window.localStorage.setItem(options.ownedStorageKey("fusion-files"), JSON.stringify(snapshot.files));
      window.localStorage.setItem(options.ownedStorageKey("fusion-folders"), JSON.stringify(snapshot.folders));
      options.synchronizeClientWorkspace(snapshot.files, snapshot.activePath, null);
      options.persistWorkspacePreference(preference);
    } else {
      options.persistWorkspacePreference(preference);
    }
    options.showNotice(preference.mode === "server" ? "Server workspace connected." : "Browser workspace selected.");
  });

  const refreshServerWorkspace = useStableEvent(async () => {
    if (options.workspacePreference.mode !== "server") {
      options.showNotice("Server refresh is available after connecting a server workspace.");
      return;
    }
    try {
      const payload = await options.loadServerWorkspaceSnapshot();
      options.showNotice(`Reloaded ${payload.files?.length ?? 0} files and ${payload.directories?.length ?? 0} folders.`);
    } catch (error) {
      options.showNotice(error instanceof Error ? error.message : "Server workspace could not be refreshed.");
    }
  });

  const openSourceControl = useStableEvent(() => {
    if (!options.hasGitRepository) return;
    options.setActiveView("chat");
    options.setIdeOpen(true);
    options.setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    options.setActiveMobilePane("ide");
    options.setSourceControlOpen(true);
    options.setExplorerOpen(false);
    options.setChangesOpen(false);
    void options.refreshSourceControl();
  });

  const openManagedWorktree = useStableEvent(async (name: string, branch: string | null) => {
    if (options.terminalRunning) {
      options.setGitStatusError("Stop the active terminal command before switching worktrees.");
      return;
    }
    options.resetTerminalWorkspace();
    const root = managedWorktreeRoot(name);
    const nextLabel = `${options.workspacePreference.label?.trim() || options.serverWorkspace.label.replace(/ · .+$/, "")} · ${name}`;
    await options.loadServerWorkspaceSnapshot(nextLabel, options.serverWorkspace.connectionId, root);
    options.persistWorkspacePreference({
      mode: "server",
      connectionId: options.serverWorkspace.connectionId,
      workspaceRoot: root,
      label: nextLabel,
    });
    options.resetSourceControl();
    options.setSourceControlOpen(false);
    options.setExplorerOpen(false);
    if (branch) options.setBranchName(branch);
    options.showNotice(`Opened worktree ${name}.`);
  });

  const returnToBaseWorkspace = useStableEvent(async () => {
    if (options.terminalRunning) {
      options.setGitStatusError("Stop the active terminal command before leaving this worktree.");
      return;
    }
    options.resetTerminalTransport();
    const baseLabel = options.workspacePreference.label?.split(" · ")[0]
      || options.serverWorkspace.label.split(" · ")[0];
    await options.loadServerWorkspaceSnapshot(baseLabel, options.serverWorkspace.connectionId, ".");
    options.persistWorkspacePreference({
      mode: "server",
      connectionId: options.serverWorkspace.connectionId,
      workspaceRoot: ".",
      label: baseLabel,
    });
    options.resetSourceControl();
    options.setSourceControlOpen(false);
    options.showNotice("Returned to the base repository workspace.");
  });

  const createManagedWorktree = useStableEvent(async (nameDraft: string, branchDraft: string) => {
    const name = nameDraft.trim();
    const branch = branchDraft.trim();
    if (!name || !branch) return false;
    if ((options.gitStatus?.worktrees?.length ?? 0) >= 8) {
      options.setGitStatusError("Remove another managed worktree before creating more than eight.");
      return false;
    }
    if (options.gitStatus?.worktrees?.some((worktree) => worktree.name === name)
      || options.gitStatus?.branches?.some((candidate) => candidate.name === branch)) {
      options.setGitStatusError("Choose an unused worktree name and new branch name.");
      return false;
    }
    const succeeded = await options.runGitMutation({
      action: "create-worktree",
      name,
      branch,
      startPoint: options.gitStatus?.branch ?? options.serverWorkspace.gitBranch ?? "HEAD",
    }, `worktree:create:${name}`);
    if (!succeeded) return false;
    await openManagedWorktree(name, branch);
    return true;
  });

  const removeManagedWorktree = useStableEvent(async (name: string) => {
    if (managedWorktreeNameFromRoot(options.serverWorkspace.workspaceRoot) === name) {
      await returnToBaseWorkspace();
    }
    return options.runGitMutation({ action: "remove-worktree", name }, `worktree:remove:${name}`);
  });

  const loadGitPushRemotes = useStableEvent(async () => {
    const response = await fetch("/api/git-remotes", { cache: "no-store" });
    const payload = await response.json() as { remotes?: GitPushRemoteSummary[]; error?: string };
    if (!response.ok) throw new Error(payload.error ?? "Git remotes could not be loaded.");
    const workspaceKey = memoryWorkspaceKey(
      options.workspacePreference.mode,
      options.workspacePreference.connectionId,
      options.workspacePreference.workspaceRoot,
    );
    return (payload.remotes ?? []).filter((remote) => remote.enabledWorkspaceKeys.includes(workspaceKey));
  });

  const previewGitPush = useStableEvent(async (remoteId: string) => {
    const branch = options.gitStatus?.branch ?? options.serverWorkspace.gitBranch;
    if (!branch) throw new Error("Open a repository branch before reviewing a push.");
    const response = await fetch("/api/source-control/push", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        action: "preview",
        connectionId: options.serverWorkspace.connectionId,
        workspaceRoot: options.serverWorkspace.workspaceRoot,
        remoteId,
        branch,
      }),
    });
    const payload = await response.json() as GitPushReview & { error?: string };
    if (!response.ok) throw new Error(payload.error ?? "Push preview could not be prepared.");
    return payload;
  });

  const applyGitPush = useStableEvent(async (review: GitPushReview) => {
    const response = await fetch("/api/source-control/push", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        action: "apply",
        connectionId: options.serverWorkspace.connectionId,
        workspaceRoot: options.serverWorkspace.workspaceRoot,
        remoteId: review.remoteId,
        branch: review.branch,
        localHead: review.localHead,
        remoteHead: review.remoteHead,
        reviewToken: review.reviewToken,
      }),
    });
    const payload = await response.json() as { pushed?: boolean; error?: string };
    if (!response.ok || !payload.pushed) throw new Error(payload.error ?? "The reviewed push failed.");
    options.showNotice(`Pushed ${review.branch} to ${review.remoteName}.`);
    void options.refreshSourceControl();
  });

  return {
    saveWorkspace,
    refreshServerWorkspace,
    openSourceControl,
    openManagedWorktree,
    returnToBaseWorkspace,
    createManagedWorktree,
    removeManagedWorktree,
    loadGitPushRemotes,
    previewGitPush,
    applyGitPush,
  };
}
