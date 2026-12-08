"use client";

import type { Dispatch, SetStateAction } from "react";
import type { EditorSide, InterfaceDensity } from "@/components/settings-hub";
import type { WorkspaceTreeSelection } from "@/components/workspace/ide-workspace-utils";
import type {
  ServerWorkspaceDescriptor,
  ServerWorkspaceLoadResult,
  ServerWorkspacePayload,
} from "@/hooks/use-workspace-connection-controller";
import { useStableEvent } from "@/hooks/use-stable-event";
import type { EditorFile, EditorSnapshot } from "@/lib/editor-types";
import type { FusionProfile } from "@/lib/profile";
import type { WorkspacePreference } from "@/lib/workspace-config";
import type { WorkspaceLayout, WorkspacePaneKind } from "@/lib/workspace-layout";

export interface WorkspaceShellActionsOptions {
  readonly editorSide: EditorSide;
  readonly workspacePreference: WorkspacePreference;
  readonly serverWorkspace: ServerWorkspaceDescriptor;
  readonly loadServerWorkspace: (request?: {
    readonly connectionLabel?: string;
    readonly connectionId?: string;
    readonly workspaceRoot?: string;
  }) => Promise<ServerWorkspaceLoadResult>;
  readonly toggleWorkspacePane: (kind: WorkspacePaneKind) => void;
  readonly closeWorkspacePane: (kind: WorkspacePaneKind) => void;
  readonly persistProfile: (profile: FusionProfile) => void;
  readonly setInterfaceDensity: Dispatch<SetStateAction<InterfaceDensity>>;
  readonly setEditorSide: Dispatch<SetStateAction<EditorSide>>;
  readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly setWorkspaceFolders: Dispatch<SetStateAction<string[]>>;
  readonly setExpandedFolders: Dispatch<SetStateAction<string[]>>;
  readonly setSelectedFolder: Dispatch<SetStateAction<string>>;
  readonly setFiles: Dispatch<SetStateAction<EditorFile[]>>;
  readonly setActivePath: Dispatch<SetStateAction<string>>;
  readonly setOpenPaths: Dispatch<SetStateAction<string[]>>;
  readonly setSelectedTreeEntry: Dispatch<SetStateAction<WorkspaceTreeSelection>>;
  readonly setBranchName: Dispatch<SetStateAction<string>>;
  readonly synchronizeClientWorkspace: (
    files: EditorFile[],
    activePath: string,
    selection: EditorSnapshot["selection"],
  ) => void;
  readonly showNotice: (message: string) => void;
}

export function useWorkspaceShellActions(options: WorkspaceShellActionsOptions) {
  const changeInterfaceDensity = useStableEvent((density: InterfaceDensity) => {
    options.setInterfaceDensity(density);
    window.localStorage.setItem("fusion-interface-density", density);
    options.showNotice(density === "comfortable"
      ? "Comfortable interface scale enabled."
      : "Compact interface scale enabled.");
  });

  const changeEditorSide = useStableEvent((side: EditorSide) => {
    options.setEditorSide(side);
    options.setWorkspaceLayout((current) => {
      const order: WorkspacePaneKind[] = current.order.filter((kind) => kind !== "ide");
      if (side === "left") order.unshift("ide");
      else order.push("ide");
      return { ...current, order };
    });
    window.localStorage.setItem("fusion-editor-side", side);
    options.showNotice(`IDE moved to the ${side}.`);
  });

  const toggleEditorSide = useStableEvent(() => {
    changeEditorSide(options.editorSide === "left" ? "right" : "left");
  });

  const closeBrowserPane = useStableEvent(() => options.closeWorkspacePane("browser"));
  const toggleChatFromBrowser = useStableEvent(() => options.toggleWorkspacePane("chat"));
  const closeSecondaryEditorPane = useStableEvent(() => options.closeWorkspacePane("ide-secondary"));
  const closeSecondaryChatPane = useStableEvent(() => options.closeWorkspacePane("chat-secondary"));

  const saveProfile = useStableEvent((profile: FusionProfile) => {
    options.persistProfile(profile);
    options.showNotice("Profile updated.");
  });

  const loadServerWorkspaceSnapshot = useStableEvent(async (
    connectionLabel?: string,
    connectionId: string | undefined = typeof options.workspacePreference.connectionId === "string"
      ? options.workspacePreference.connectionId
      : options.serverWorkspace.connectionId,
    workspaceRoot: string | undefined = typeof options.workspacePreference.workspaceRoot === "string"
      ? options.workspacePreference.workspaceRoot
      : options.serverWorkspace.workspaceRoot,
  ): Promise<ServerWorkspacePayload> => {
    const result = await options.loadServerWorkspace({ connectionLabel, connectionId, workspaceRoot });
    options.setWorkspaceFolders(result.folders);
    options.setExpandedFolders(result.expandedFolders);
    options.setSelectedFolder(result.folders[0] ?? "");
    options.setFiles(result.files);
    if (result.activePath) {
      options.setActivePath(result.activePath);
      options.setOpenPaths([result.activePath]);
      options.setSelectedTreeEntry({ kind: "file", path: result.activePath });
    } else {
      options.setActivePath("");
      options.setOpenPaths([]);
      options.setSelectedTreeEntry(result.folders[0]
        ? { kind: "directory", path: result.folders[0] }
        : { kind: "directory", path: "" });
    }
    options.synchronizeClientWorkspace(result.files, result.activePath, null);
    if (result.workspace.gitBranch) options.setBranchName(result.workspace.gitBranch);
    if ((result.payload.recoveryAttempts ?? 0) > 0) {
      options.showNotice(`SSH workspace reconnected after ${result.payload.recoveryAttempts} ${result.payload.recoveryAttempts === 1 ? "retry" : "retries"}.`);
    }
    return result.payload;
  });

  return {
    changeInterfaceDensity,
    changeEditorSide,
    toggleEditorSide,
    closeBrowserPane,
    toggleChatFromBrowser,
    closeSecondaryEditorPane,
    closeSecondaryChatPane,
    saveProfile,
    loadServerWorkspaceSnapshot,
  };
}
