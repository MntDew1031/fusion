"use client";

import type { ChangeEvent, Dispatch, SetStateAction } from "react";
import type { WorkspaceTreeSelection } from "@/components/workspace/ide-workspace-utils";
import type { HostedCheckpointSummary } from "@/hooks/use-workspace-connection-controller";
import {
  createPortableWorkspaceBundle,
  checkpointBelongsToWorkspace,
  parsePortableWorkspaceBundle,
  projectServerCheckpointRestore,
  projectWorkspaceRestore,
  type WorkspaceCheckpoint,
  type WorkspaceRestoreProjection,
} from "@/hooks/use-workspace-recovery-controller";
import { useStableEvent } from "@/hooks/use-stable-event";
import type { EditorFile, EditorSnapshot, FileChange } from "@/lib/editor-types";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import type { WorkspacePreference } from "@/lib/workspace-config";
import {
  setWorkspacePaneOpen,
  type WorkspaceLayout,
  type WorkspacePaneKind,
} from "@/lib/workspace-layout";

type CaptureCheckpoint = (
  label: string,
  source: WorkspaceCheckpoint["source"],
  files: readonly EditorFile[],
  activePath: string,
  folders?: readonly string[],
) => WorkspaceCheckpoint | undefined;

export interface WorkspaceRecoveryActionsOptions {
  readonly branchName: string;
  readonly activePath: string;
  readonly files: readonly EditorFile[];
  readonly availableWorkspaceFolders: readonly string[];
  readonly workspacePreference: WorkspacePreference;
  readonly legacyCheckpointsAvailable: boolean;
  readonly hostedCheckpoints?: HostedCheckpointSummary[];
  readonly ownedStorageKey: (key: string) => string;
  readonly captureCheckpoint: CaptureCheckpoint;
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
  readonly persistWorkspacePreference: (preference: WorkspacePreference) => void;
  readonly synchronizeClientWorkspace: (
    files: EditorFile[],
    activePath: string,
    selection: EditorSnapshot["selection"],
  ) => void;
  readonly writeServerFileBundle: (changes: readonly FileChange[]) => Promise<string | null>;
  readonly restoreHostedCheckpoint: (checkpointId: string) => Promise<void>;
  readonly getServerFileBaseline: (path: string) => string | undefined;
  readonly loadServerWorkspaceSnapshot: () => Promise<unknown>;
  readonly closeWorkspaceVault: () => void;
  readonly showNotice: (message: string) => void;
}

export function useWorkspaceRecoveryActions({
  branchName,
  activePath,
  files,
  availableWorkspaceFolders,
  workspacePreference,
  legacyCheckpointsAvailable,
  hostedCheckpoints,
  ownedStorageKey,
  captureCheckpoint,
  setFiles,
  setWorkspaceFolders,
  setExpandedFolders,
  setSelectedFolder,
  setSelectedTreeEntry,
  setActivePath,
  setOpenPaths,
  setBranchName,
  setActiveView,
  setIdeOpen,
  setWorkspaceLayout,
  setActiveMobilePane,
  persistWorkspacePreference,
  synchronizeClientWorkspace,
  writeServerFileBundle,
  restoreHostedCheckpoint,
  getServerFileBaseline,
  loadServerWorkspaceSnapshot,
  closeWorkspaceVault,
  showNotice,
}: WorkspaceRecoveryActionsOptions) {
  const applyBrowserProjection = (projection: WorkspaceRestoreProjection) => {
    setFiles(projection.files);
    setWorkspaceFolders(projection.folders);
    setExpandedFolders(projection.expandedFolders);
    setSelectedFolder(projection.selectedFolder);
    setSelectedTreeEntry({ kind: "file", path: projection.activePath });
    setActivePath(projection.activePath);
    setOpenPaths(projection.openPaths);
    window.localStorage.setItem(ownedStorageKey("fusion-files"), JSON.stringify(projection.files));
    window.localStorage.setItem(ownedStorageKey("fusion-folders"), JSON.stringify(projection.folders));
    synchronizeClientWorkspace(projection.files, projection.activePath, null);
  };

  const activateImportedWorkspace = () => {
    closeWorkspaceVault();
    setActiveView("chat");
    setIdeOpen(true);
    setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    setActiveMobilePane("ide");
  };

  const createManualCheckpoint = useStableEvent(() => {
    if (captureCheckpoint(`Manual checkpoint · ${files.length} files`, "manual", files, activePath)) {
      showNotice("Workspace checkpoint captured.");
    }
  });

  const restoreCheckpoint = useStableEvent(async (checkpoint: WorkspaceCheckpoint) => {
    if (!legacyCheckpointsAvailable) return;
    const currentWorkspaceKey = memoryWorkspaceKey(
      workspacePreference.mode,
      workspacePreference.connectionId,
      workspacePreference.workspaceRoot,
    );
    if (!checkpointBelongsToWorkspace(checkpoint, currentWorkspaceKey, workspacePreference.mode)) {
      showNotice("That checkpoint belongs to a different workspace.");
      return;
    }
    captureCheckpoint("Before checkpoint restore", "manual", files, activePath);
    const restored = projectWorkspaceRestore(checkpoint);
    if (!restored) return;
    if (workspacePreference.mode === "server") {
      try {
        await writeServerFileBundle(projectServerCheckpointRestore(checkpoint, files));
        await loadServerWorkspaceSnapshot();
        closeWorkspaceVault();
        setIdeOpen(true);
        showNotice(`Restored ${restored.files.length} captured files from “${checkpoint.label}”. Files created later were preserved.`);
      } catch (error) {
        showNotice(error instanceof Error ? error.message : "The server checkpoint could not be restored.");
      }
      return;
    }
    applyBrowserProjection(restored);
    closeWorkspaceVault();
    setIdeOpen(true);
    showNotice(`Restored “${checkpoint.label}”.`);
  });

  const restoreHosted = useStableEvent(async (checkpoint: HostedCheckpointSummary): Promise<string | null> => {
    if (!hostedCheckpoints?.some(({ id }) => id === checkpoint.id)) return "This checkpoint is unavailable in the active workspace.";
    if (files.some(({ path, content }) => getServerFileBaseline(path) !== content)) {
      return "Save or discard your unsaved editor changes before restoring a checkpoint.";
    }
    try {
      await restoreHostedCheckpoint(checkpoint.id);
    } catch (error) {
      return error instanceof Error ? error.message : "The hosted checkpoint could not be restored.";
    }
    try {
      await loadServerWorkspaceSnapshot();
      showNotice(checkpoint.undo ? "Restore undone." : "Checkpoint restored. Use Undo to reverse this restore.");
      return null;
    } catch {
      return "The checkpoint change completed. Refresh the workspace to see the updated files and checkpoints.";
    }
  });

  const exportWorkspaceBundle = useStableEvent(() => {
    const bundle = createPortableWorkspaceBundle({
      branch: branchName,
      activePath,
      folders: availableWorkspaceFolders,
      files,
    });
    const url = URL.createObjectURL(new Blob([JSON.stringify(bundle, null, 2)], { type: "application/json" }));
    const anchor = window.document.createElement("a");
    anchor.href = url;
    anchor.download = `fusion-workspace-${new Date().toISOString().slice(0, 10)}.fusion.json`;
    anchor.click();
    window.setTimeout(() => URL.revokeObjectURL(url), 0);
    showNotice("Portable workspace bundle exported.");
  });

  const importWorkspaceBundle = useStableEvent(async (event: ChangeEvent<HTMLInputElement>) => {
    const bundleFile = event.target.files?.[0];
    event.target.value = "";
    if (!bundleFile) return;
    try {
      const raw = JSON.parse(await bundleFile.text()) as unknown;
      const imported = parsePortableWorkspaceBundle(raw);
      captureCheckpoint("Before workspace import", "manual", files, activePath);
      applyBrowserProjection(imported);
      if (imported.branch) {
        setBranchName(imported.branch);
        window.localStorage.setItem(ownedStorageKey("fusion-branch"), imported.branch);
      }
      persistWorkspacePreference({ mode: "browser" });
      captureCheckpoint(`Imported ${bundleFile.name}`, "import", imported.files, imported.activePath, imported.folders);
      activateImportedWorkspace();
      showNotice(`${imported.files.length} files imported into the browser workspace.`);
    } catch (error) {
      showNotice(error instanceof Error ? error.message : "Workspace bundle could not be imported.");
    }
  });

  return {
    createManualCheckpoint,
    restoreCheckpoint,
    restoreHosted,
    exportWorkspaceBundle,
    importWorkspaceBundle,
  };
}
