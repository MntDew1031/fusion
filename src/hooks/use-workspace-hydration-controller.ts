"use client";

import { useEffect, useRef, type Dispatch, type SetStateAction } from "react";
import type { EditorSide, InterfaceDensity } from "@/components/settings-hub";
import {
  cloneFiles,
  createThreadId,
  normalizedWorkspacePath,
  parentDirectory,
  type BrowserWorkspaceSnapshot,
  type WorkspaceTreeSelection,
} from "@/components/workspace/ide-workspace-utils";
import type { FusionAgentMode } from "@/hooks/use-fusion-chat";
import type { ServerWorkspaceLoadResult } from "@/hooks/use-workspace-connection-controller";
import { parseStoredWorkspacePreference } from "@/hooks/use-workspace-connection-controller";
import { reconcileAccountStorage } from "@/lib/account-client-state";
import type { EditorFile, EditorSnapshot } from "@/lib/editor-types";
import type { WorkspacePreference } from "@/lib/workspace-config";
import { parseWorkspaceLayout, type WorkspaceLayout } from "@/lib/workspace-layout";

interface WorkspaceHydrationControllerOptions {
  readonly codeWorkspaceEnabled: boolean;
  readonly resourceId: string;
  readonly ownedStorageKey: (key: string) => string;
  readonly hydrateProviderPreference: () => void;
  readonly hydrateCheckpoints: (serialized: string | null) => boolean;
  readonly loadServerWorkspace: (options?: {
    readonly connectionLabel?: string;
    readonly connectionId?: string;
    readonly workspaceRoot?: string;
  }) => Promise<ServerWorkspaceLoadResult>;
  readonly mergeBrowserWorkspace: (snapshot: Partial<BrowserWorkspaceSnapshot>) => void;
  readonly restoreWorkspaceLayout: (layout: WorkspaceLayout) => void;
  readonly updateClientContext: (next: Partial<{
    files: EditorFile[];
    activePath: string;
    threadId: string;
    selection: EditorSnapshot["selection"];
  }>) => void;
  readonly setHydrated: Dispatch<SetStateAction<boolean>>;
  readonly setThreadId: Dispatch<SetStateAction<string>>;
  readonly setSecondaryThreadId: Dispatch<SetStateAction<string>>;
  readonly setBranchName: Dispatch<SetStateAction<string>>;
  readonly setFiles: Dispatch<SetStateAction<EditorFile[]>>;
  readonly setActivePath: Dispatch<SetStateAction<string>>;
  readonly setOpenPaths: Dispatch<SetStateAction<string[]>>;
  readonly setWorkspaceFolders: Dispatch<SetStateAction<string[]>>;
  readonly setExpandedFolders: Dispatch<SetStateAction<string[]>>;
  readonly setSelectedFolder: Dispatch<SetStateAction<string>>;
  readonly setSelectedTreeEntry: Dispatch<SetStateAction<WorkspaceTreeSelection>>;
  readonly setWorkspacePreference: Dispatch<SetStateAction<WorkspacePreference>>;
  readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
  readonly setAgentMode: Dispatch<SetStateAction<FusionAgentMode>>;
  readonly setIdeWidth: Dispatch<SetStateAction<number>>;
  readonly setEditorSide: Dispatch<SetStateAction<EditorSide>>;
  readonly setInterfaceDensity: Dispatch<SetStateAction<InterfaceDensity>>;
  readonly setFocusMode: Dispatch<SetStateAction<boolean>>;
  readonly setAppSidebarOpen: Dispatch<SetStateAction<boolean>>;
  readonly setExplorerOpen: Dispatch<SetStateAction<boolean>>;
}

/**
 * Restores account-owned browser state once, then projects it through the same
 * typed workspace controllers used by interactive connection switching.
 */
export function useWorkspaceHydrationController({
  codeWorkspaceEnabled,
  resourceId,
  ownedStorageKey,
  hydrateProviderPreference,
  hydrateCheckpoints,
  loadServerWorkspace,
  mergeBrowserWorkspace,
  restoreWorkspaceLayout,
  updateClientContext,
  setHydrated,
  setThreadId,
  setSecondaryThreadId,
  setBranchName,
  setFiles,
  setActivePath,
  setOpenPaths,
  setWorkspaceFolders,
  setExpandedFolders,
  setSelectedFolder,
  setSelectedTreeEntry,
  setWorkspacePreference,
  setIdeOpen,
  setAgentMode,
  setIdeWidth,
  setEditorSide,
  setInterfaceDensity,
  setFocusMode,
  setAppSidebarOpen,
  setExplorerOpen,
}: WorkspaceHydrationControllerOptions) {
  const hydratedResourceRef = useRef<string | null>(null);

  useEffect(() => {
    if (hydratedResourceRef.current === resourceId) return;
    const timeout = window.setTimeout(() => {
      if (hydratedResourceRef.current === resourceId) return;
      hydratedResourceRef.current = resourceId;
      reconcileAccountStorage(resourceId, window.localStorage, window.sessionStorage);
      const savedThread = window.localStorage.getItem(ownedStorageKey("fusion-thread-id"));
      const initialThreadId = savedThread ?? createThreadId();
      if (!savedThread) window.localStorage.setItem(ownedStorageKey("fusion-thread-id"), initialThreadId);
      updateClientContext({ threadId: initialThreadId });
      setThreadId(initialThreadId);
      const savedSecondaryThread = window.localStorage.getItem(ownedStorageKey("fusion-secondary-thread-id"));
      setSecondaryThreadId(savedSecondaryThread && savedSecondaryThread !== initialThreadId ? savedSecondaryThread : createThreadId());
      window.localStorage.removeItem(ownedStorageKey("fusion-thread-history"));

      const savedBranch = window.localStorage.getItem(ownedStorageKey("fusion-branch"));
      if (codeWorkspaceEnabled && savedBranch) setBranchName(savedBranch);

      const savedFiles = window.localStorage.getItem(ownedStorageKey("fusion-files"));
      if (codeWorkspaceEnabled && savedFiles) {
        try {
          const parsed = JSON.parse(savedFiles) as EditorFile[];
          if (Array.isArray(parsed) && parsed.length > 0) {
            updateClientContext({ files: parsed, activePath: parsed[0].path });
            setFiles(parsed);
            setActivePath(parsed[0].path);
            setOpenPaths([parsed[0].path]);
            mergeBrowserWorkspace({
              files: cloneFiles(parsed),
              activePath: parsed[0].path,
              openPaths: [parsed[0].path],
              selectedTreeEntry: { kind: "file", path: parsed[0].path },
              selectedFolder: parentDirectory(parsed[0].path),
            });
          }
        } catch {
          window.localStorage.removeItem(ownedStorageKey("fusion-files"));
        }
      }

      const savedFolders = window.localStorage.getItem(ownedStorageKey("fusion-folders"));
      if (codeWorkspaceEnabled && savedFolders) {
        try {
          const parsed = JSON.parse(savedFolders) as unknown;
          if (Array.isArray(parsed)) {
            const valid = parsed
              .filter((entry): entry is string => typeof entry === "string")
              .map(normalizedWorkspacePath)
              .filter(Boolean);
            const expanded = valid.filter((directory) => directory.split("/").length <= 2);
            setWorkspaceFolders(valid);
            setExpandedFolders(expanded);
            mergeBrowserWorkspace({ folders: valid, expandedFolders: expanded });
          }
        } catch {
          window.localStorage.removeItem(ownedStorageKey("fusion-folders"));
        }
      }

      const savedCheckpoints = window.localStorage.getItem(ownedStorageKey("fusion-workspace-checkpoints"));
      if (codeWorkspaceEnabled && !hydrateCheckpoints(savedCheckpoints)) {
        window.localStorage.removeItem(ownedStorageKey("fusion-workspace-checkpoints"));
      }

      const layoutKey = codeWorkspaceEnabled ? "fusion-workspace-layout" : "fusion-companion-layout";
      const savedLayout = window.localStorage.getItem(ownedStorageKey(layoutKey))
        ?? window.localStorage.getItem(ownedStorageKey("fusion-workspace-layout"));
      if (savedLayout) {
        try {
          restoreWorkspaceLayout(parseWorkspaceLayout(JSON.parse(savedLayout)));
        } catch {
          window.localStorage.removeItem(ownedStorageKey(layoutKey));
        }
      } else {
        const savedIdeState = window.localStorage.getItem("fusion-ide-open");
        if (codeWorkspaceEnabled && savedIdeState) setIdeOpen(savedIdeState === "true");
      }

      const savedAgentMode = window.localStorage.getItem("fusion-agent-mode");
      if (
        window.localStorage.getItem("fusion-agent-mode-version") === "2"
        && (savedAgentMode === "auto" || savedAgentMode === "plan" || savedAgentMode === "build" || savedAgentMode === "review")
      ) setAgentMode(savedAgentMode);

      const savedIdeWidth = Number(window.localStorage.getItem("fusion-ide-width"));
      if (Number.isFinite(savedIdeWidth) && savedIdeWidth >= 35 && savedIdeWidth <= 72) setIdeWidth(savedIdeWidth);
      const savedEditorSide = window.localStorage.getItem("fusion-editor-side");
      if (savedEditorSide === "left" || savedEditorSide === "right") setEditorSide(savedEditorSide);
      setInterfaceDensity(window.localStorage.getItem("fusion-interface-density") === "compact" ? "compact" : "comfortable");
      if (codeWorkspaceEnabled) setFocusMode(window.localStorage.getItem("fusion-focus-mode") === "true");
      hydrateProviderPreference();

      const savedWorkspace = window.localStorage.getItem(ownedStorageKey("fusion-workspace-preference"));
      const savedWorkspacePreference = parseStoredWorkspacePreference(savedWorkspace);
      if (savedWorkspace && !savedWorkspacePreference) window.localStorage.removeItem(ownedStorageKey("fusion-workspace-preference"));
      if (savedWorkspacePreference) setWorkspacePreference(savedWorkspacePreference);
      const restoreServerWorkspace = savedWorkspacePreference?.mode === "server";
      if (codeWorkspaceEnabled) void loadServerWorkspace({
        connectionLabel: restoreServerWorkspace ? savedWorkspacePreference.label : undefined,
        connectionId: restoreServerWorkspace ? savedWorkspacePreference.connectionId : undefined,
        workspaceRoot: savedWorkspacePreference?.workspaceRoot ?? ".",
      }).then((result) => {
        if (!restoreServerWorkspace) return;
        setFiles(result.files);
        setWorkspaceFolders(result.folders);
        setExpandedFolders(result.expandedFolders);
        setSelectedFolder(result.folders[0] ?? "");
        setActivePath(result.activePath);
        setOpenPaths(result.activePath ? [result.activePath] : []);
        setSelectedTreeEntry(result.activePath
          ? { kind: "file", path: result.activePath }
          : { kind: "directory", path: result.folders[0] ?? "" });
        updateClientContext({ files: result.files, activePath: result.activePath, selection: null });
        if (result.workspace.gitBranch) setBranchName(result.workspace.gitBranch);
      }).catch(() => undefined);

      if (window.matchMedia("(max-width: 1040px)").matches) {
        setAppSidebarOpen(false);
        setExplorerOpen(false);
      }
      setHydrated(true);
    }, 0);

    return () => window.clearTimeout(timeout);
  }, [
    codeWorkspaceEnabled,
    hydrateCheckpoints,
    hydrateProviderPreference,
    loadServerWorkspace,
    mergeBrowserWorkspace,
    ownedStorageKey,
    resourceId,
    restoreWorkspaceLayout,
    setActivePath,
    setAgentMode,
    setAppSidebarOpen,
    setBranchName,
    setEditorSide,
    setExpandedFolders,
    setExplorerOpen,
    setFiles,
    setFocusMode,
    setHydrated,
    setIdeOpen,
    setIdeWidth,
    setInterfaceDensity,
    setOpenPaths,
    setSecondaryThreadId,
    setSelectedFolder,
    setSelectedTreeEntry,
    setThreadId,
    setWorkspaceFolders,
    setWorkspacePreference,
    updateClientContext,
  ]);
}
