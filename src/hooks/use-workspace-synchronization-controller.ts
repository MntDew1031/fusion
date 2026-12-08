"use client";

import type { ChatStatus } from "ai";
import {
  useEffect,
  useRef,
  type Dispatch,
  type SetStateAction,
} from "react";
import type { EditorSide } from "@/components/settings-hub";
import {
  cloneFiles,
  createThreadId,
  type BrowserWorkspaceSnapshot,
  type WorkspaceTreeSelection,
} from "@/components/workspace/ide-workspace-utils";
import type { FusionAgentMode } from "@/hooks/use-fusion-chat";
import type { EditorFile } from "@/lib/editor-types";
import {
  setWorkspacePaneOpen,
  type WorkspaceLayout,
} from "@/lib/workspace-layout";

export interface WorkspaceSynchronizationOptions {
  readonly codeWorkspaceEnabled: boolean;
  readonly hydrated: boolean;
  readonly ownedStorageKey: (key: string) => string;
  readonly files: EditorFile[];
  readonly workspaceFolders: string[];
  readonly expandedFolders: string[];
  readonly selectedFolder: string;
  readonly selectedTreeEntry: WorkspaceTreeSelection;
  readonly activePath: string;
  readonly openPaths: string[];
  readonly workspaceMode: "browser" | "server";
  readonly captureBrowserWorkspace: (snapshot: BrowserWorkspaceSnapshot) => void;
  readonly ideOpen: boolean;
  readonly browserOpen: boolean;
  readonly workspaceLayout: WorkspaceLayout;
  readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly secondaryThreadId: string;
  readonly threadId: string;
  readonly threadIds: readonly string[];
  readonly setSecondaryThreadId: Dispatch<SetStateAction<string>>;
  readonly agentMode: FusionAgentMode;
  readonly focusMode: boolean;
  readonly ideWidth: number;
  readonly editorSide: EditorSide;
  readonly status: ChatStatus;
  readonly requestThreadSync: () => void;
  readonly synchronizeFiles: (files: EditorFile[]) => void;
  readonly synchronizeActivePath: (path: string) => void;
  readonly synchronizeThreadId: (threadId: string) => void;
}

export function useWorkspaceSynchronizationController({
  codeWorkspaceEnabled,
  hydrated,
  ownedStorageKey,
  files,
  workspaceFolders,
  expandedFolders,
  selectedFolder,
  selectedTreeEntry,
  activePath,
  openPaths,
  workspaceMode,
  captureBrowserWorkspace,
  ideOpen,
  browserOpen,
  workspaceLayout,
  setWorkspaceLayout,
  secondaryThreadId,
  threadId,
  threadIds,
  setSecondaryThreadId,
  agentMode,
  focusMode,
  ideWidth,
  editorSide,
  status,
  requestThreadSync,
  synchronizeFiles,
  synchronizeActivePath,
  synchronizeThreadId,
}: WorkspaceSynchronizationOptions) {
  const previousChatStatusRef = useRef(status);

  useEffect(() => {
    synchronizeFiles(files);
    if (codeWorkspaceEnabled && hydrated && workspaceMode === "browser") {
      window.localStorage.setItem(ownedStorageKey("fusion-files"), JSON.stringify(files));
    }
  }, [codeWorkspaceEnabled, files, hydrated, ownedStorageKey, synchronizeFiles, workspaceMode]);

  useEffect(() => {
    if (codeWorkspaceEnabled && hydrated && workspaceMode === "browser") {
      window.localStorage.setItem(ownedStorageKey("fusion-folders"), JSON.stringify(workspaceFolders));
    }
  }, [codeWorkspaceEnabled, hydrated, ownedStorageKey, workspaceFolders, workspaceMode]);

  useEffect(() => {
    if (!codeWorkspaceEnabled || !hydrated || workspaceMode !== "browser") return;
    captureBrowserWorkspace({
      files: cloneFiles(files),
      folders: [...workspaceFolders],
      expandedFolders: [...expandedFolders],
      selectedFolder,
      selectedTreeEntry: { ...selectedTreeEntry },
      activePath,
      openPaths: [...openPaths],
    });
  }, [
    activePath,
    captureBrowserWorkspace,
    codeWorkspaceEnabled,
    expandedFolders,
    files,
    hydrated,
    openPaths,
    selectedFolder,
    selectedTreeEntry,
    workspaceFolders,
    workspaceMode,
  ]);

  useEffect(() => synchronizeActivePath(activePath), [activePath, synchronizeActivePath]);
  useEffect(() => synchronizeThreadId(threadId), [synchronizeThreadId, threadId]);

  useEffect(() => {
    if (codeWorkspaceEnabled && hydrated) window.localStorage.setItem("fusion-ide-open", String(ideOpen));
  }, [codeWorkspaceEnabled, hydrated, ideOpen]);

  useEffect(() => {
    if (!hydrated) return;
    setWorkspaceLayout((current) => setWorkspacePaneOpen(
      setWorkspacePaneOpen(current, "ide", ideOpen),
      "browser",
      browserOpen,
    ));
  }, [browserOpen, hydrated, ideOpen, setWorkspaceLayout]);

  useEffect(() => {
    if (!hydrated) return;
    const layoutKey = codeWorkspaceEnabled ? "fusion-workspace-layout" : "fusion-companion-layout";
    window.localStorage.setItem(ownedStorageKey(layoutKey), JSON.stringify(workspaceLayout));
  }, [codeWorkspaceEnabled, hydrated, ownedStorageKey, workspaceLayout]);

  useEffect(() => {
    if (!hydrated) return;
    window.localStorage.setItem(ownedStorageKey("fusion-secondary-thread-id"), secondaryThreadId);
  }, [hydrated, ownedStorageKey, secondaryThreadId]);

  useEffect(() => {
    if (secondaryThreadId !== threadId) return;
    const alternate = threadIds.find((id) => id !== threadId) ?? createThreadId();
    const timeout = window.setTimeout(() => setSecondaryThreadId(alternate), 0);
    return () => window.clearTimeout(timeout);
  }, [secondaryThreadId, setSecondaryThreadId, threadId, threadIds]);

  useEffect(() => {
    if (!hydrated) return;
    window.localStorage.setItem("fusion-agent-mode", agentMode);
    window.localStorage.setItem("fusion-agent-mode-version", "2");
    if (codeWorkspaceEnabled) window.localStorage.setItem("fusion-focus-mode", String(focusMode));
    window.localStorage.setItem("fusion-ide-width", String(ideWidth));
    window.localStorage.setItem("fusion-editor-side", editorSide);
  }, [agentMode, codeWorkspaceEnabled, editorSide, focusMode, hydrated, ideWidth]);

  useEffect(() => {
    const previous = previousChatStatusRef.current;
    previousChatStatusRef.current = status;
    if (status !== "ready" || (previous !== "submitted" && previous !== "streaming")) return;
    const timeout = window.setTimeout(requestThreadSync, 200);
    return () => window.clearTimeout(timeout);
  }, [requestThreadSync, status]);
}
