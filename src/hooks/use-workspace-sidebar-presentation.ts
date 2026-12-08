"use client";

import { useMemo, type Dispatch, type SetStateAction } from "react";
import type {
  WorkspaceActiveView,
  WorkspaceAppSidebarProps,
  WorkspaceSidebarSection,
} from "@/components/workspace/workspace-app-sidebar";
import { useStableEvent } from "@/hooks/use-stable-event";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import { setWorkspacePaneOpen, type WorkspaceLayout } from "@/lib/workspace-layout";

type SidebarState = Pick<WorkspaceAppSidebarProps,
  "codeWorkspaceEnabled" | "activeView" | "sidebarSection" | "browserOpen" | "showArchivedChats" |
  "archivedThreadCount" | "sessionQuery" | "visibleThreads" | "currentThreadId" |
  "threadLoadingId" | "runningThreadIds" | "threadPresentationBusyId" | "workspacePreference" |
  "serverWorkspaceLabel" | "uploadMenuOpen" | "selectedTreeEntry" | "explorerRows" |
  "expandedFolders" | "files" | "activePath" | "profileDisplayName"
>;

export interface WorkspaceSidebarPresentationOptions {
  readonly state: SidebarState;
  readonly setActiveView: Dispatch<SetStateAction<WorkspaceActiveView>>;
  readonly setSidebarSection: Dispatch<SetStateAction<WorkspaceSidebarSection>>;
  readonly setAppSidebarOpen: Dispatch<SetStateAction<boolean>>;
  readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
  readonly setBrowserOpen: Dispatch<SetStateAction<boolean>>;
  readonly setExplorerOpen: Dispatch<SetStateAction<boolean>>;
  readonly setUploadMenuOpen: Dispatch<SetStateAction<boolean>>;
  readonly setSessionQuery: Dispatch<SetStateAction<string>>;
  readonly setShowArchivedChats: Dispatch<SetStateAction<boolean>>;
  readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly setActiveMobilePane: (pane: "ide" | "browser") => void;
  readonly openCommands: () => void;
  readonly openSettings: (opener?: HTMLElement | null) => void;
  readonly openConnectedServers: (startAdding?: boolean) => void;
  readonly newTask: () => void;
  readonly openConversationImport: () => void;
  readonly openThread: WorkspaceAppSidebarProps["onOpenThread"];
  readonly toggleThreadPin: WorkspaceAppSidebarProps["onToggleThreadPin"];
  readonly openSessionManager: WorkspaceAppSidebarProps["onManageThread"];
  readonly openWorkspaceSettings: () => void;
  readonly refreshServerWorkspace: () => void | Promise<unknown>;
  readonly openUploadFiles: () => void;
  readonly openUploadFolder: () => void;
  readonly beginRename: () => void;
  readonly beginDelete: () => void;
  readonly createFolder: () => void;
  readonly createFile: () => void;
  readonly openDirectTerminal: () => void;
  readonly toggleFolder: WorkspaceAppSidebarProps["onToggleFolder"];
  readonly openFile: WorkspaceAppSidebarProps["onOpenFile"];
  readonly openMemory: WorkspaceAppSidebarProps["onOpenMemory"];
}

function closeSidebarOnCompactScreen() {
  return window.matchMedia("(max-width: 1040px)").matches;
}

export function useWorkspaceSidebarPresentation(
  options: WorkspaceSidebarPresentationOptions,
): WorkspaceAppSidebarProps {
  const onOpenCommands = useStableEvent(() => options.openCommands());
  const onOpenSettings = useStableEvent((opener?: HTMLElement | null) => options.openSettings(opener));
  const onOpenConversationImport = useStableEvent(() => options.openConversationImport());
  const onOpenThread = useStableEvent((thread: Parameters<WorkspaceAppSidebarProps["onOpenThread"]>[0]) => {
    options.openThread(thread);
    if (closeSidebarOnCompactScreen()) options.setAppSidebarOpen(false);
  });
  const onToggleThreadPin = useStableEvent(
    (thread: Parameters<WorkspaceAppSidebarProps["onToggleThreadPin"]>[0]) => options.toggleThreadPin(thread),
  );
  const onManageThread = useStableEvent(
    (thread: Parameters<WorkspaceAppSidebarProps["onManageThread"]>[0]) => options.openSessionManager(thread),
  );
  const onManageServers = useStableEvent(() => options.openConnectedServers());
  const onConnectServer = useStableEvent(() => {
    options.setAppSidebarOpen(false);
    options.openConnectedServers(true);
  });
  const onOpenWorkspaceSettings = useStableEvent(() => options.openWorkspaceSettings());
  const onSidebarSectionChange = useStableEvent(
    (section: Parameters<WorkspaceAppSidebarProps["onSidebarSectionChange"]>[0]) => options.setSidebarSection(section),
  );
  const onSessionQueryChange = useStableEvent(
    (query: Parameters<WorkspaceAppSidebarProps["onSessionQueryChange"]>[0]) => options.setSessionQuery(query),
  );
  const onUploadMenuOpenChange = useStableEvent(
    (open: Parameters<WorkspaceAppSidebarProps["onUploadMenuOpenChange"]>[0]) => options.setUploadMenuOpen(open),
  );
  const onRenameSelected = useStableEvent(() => options.beginRename());
  const onDeleteSelected = useStableEvent(() => options.beginDelete());
  const onCreateFolder = useStableEvent(() => options.createFolder());
  const onCreateFile = useStableEvent(() => options.createFile());
  const onToggleFolder = useStableEvent(
    (path: Parameters<WorkspaceAppSidebarProps["onToggleFolder"]>[0]) => options.toggleFolder(path),
  );
  const onOpenMemory = useStableEvent(
    (target: string, path?: string) => options.openMemory(target, path),
  );
  const onClose = useStableEvent(() => options.setAppSidebarOpen(false));
  const onNewChat = useStableEvent(() => {
    options.setActiveView("chat");
    options.newTask();
    if (closeSidebarOnCompactScreen()) options.setAppSidebarOpen(false);
  });
  const onOpenCodeWorkspace = useStableEvent(() => {
    if (!options.state.codeWorkspaceEnabled) return;
    options.setActiveView("chat");
    options.setIdeOpen(true);
    options.setWorkspaceLayout((current) => setWorkspacePaneOpen(
      setWorkspacePaneOpen(current, "chat", true),
      "ide",
      true,
    ));
    options.setActiveMobilePane("ide");
    options.setSidebarSection("files");
    if (closeSidebarOnCompactScreen()) options.setAppSidebarOpen(false);
    if (window.matchMedia("(max-width: 790px)").matches) options.setExplorerOpen(false);
  });
  const onOpenAgentBrowser = useStableEvent(() => {
    options.setActiveView("chat");
    if (!options.state.codeWorkspaceEnabled) options.setSidebarSection("sessions");
    options.setBrowserOpen(true);
    options.setWorkspaceLayout((current) => setWorkspacePaneOpen(
      setWorkspacePaneOpen(current, "chat", true),
      "browser",
      true,
    ));
    options.setActiveMobilePane("browser");
    if (closeSidebarOnCompactScreen()) options.setAppSidebarOpen(false);
  });
  const onOpenMemoryGalaxy = useStableEvent(() => {
    options.setActiveView("galaxy");
    if (!options.state.codeWorkspaceEnabled) options.setSidebarSection("sessions");
    if (closeSidebarOnCompactScreen()) options.setAppSidebarOpen(false);
  });
  const onToggleArchivedChats = useStableEvent(() => {
    options.setShowArchivedChats((current) => !current);
    options.setSessionQuery("");
  });
  const onRefreshServerWorkspace = useStableEvent(() => {
    void options.refreshServerWorkspace();
  });
  const onUploadFiles = useStableEvent(() => {
    options.setUploadMenuOpen(false);
    options.openUploadFiles();
  });
  const onUploadFolder = useStableEvent(() => {
    options.setUploadMenuOpen(false);
    options.openUploadFolder();
  });
  const onOpenTerminal = useStableEvent(() => {
    options.openDirectTerminal();
    if (closeSidebarOnCompactScreen()) options.setAppSidebarOpen(false);
  });
  const onOpenFile = useStableEvent((path: string) => {
    options.openFile(path);
    options.setActiveView("chat");
    options.setIdeOpen(true);
    options.setExplorerOpen(false);
    if (closeSidebarOnCompactScreen()) options.setAppSidebarOpen(false);
  });
  const onOpenProfile = useStableEvent(() => {
    options.setActiveView("profile");
    options.setAppSidebarOpen(false);
  });

  return useMemo(() => ({
    ...options.state,
    activeWorkspaceKey: memoryWorkspaceKey(
      options.state.workspacePreference.mode,
      options.state.workspacePreference.connectionId,
      options.state.workspacePreference.workspaceRoot,
    ),
    onOpenCommands,
    onOpenSettings,
    onClose,
    onNewChat,
    onOpenCodeWorkspace,
    onOpenAgentBrowser,
    onOpenMemoryGalaxy,
    onSidebarSectionChange,
    onOpenConversationImport,
    onSessionQueryChange,
    onToggleArchivedChats,
    onOpenThread,
    onToggleThreadPin,
    onManageThread,
    onManageServers,
    onConnectServer,
    onOpenWorkspaceSettings,
    onRefreshServerWorkspace,
    onUploadMenuOpenChange,
    onUploadFiles,
    onUploadFolder,
    onRenameSelected,
    onDeleteSelected,
    onCreateFolder,
    onCreateFile,
    onOpenTerminal,
    onToggleFolder,
    onOpenFile,
    onOpenMemory,
    onOpenProfile,
  }), [
    onClose, onConnectServer, onCreateFile, onCreateFolder, onManageServers, onManageThread, onNewChat,
    onOpenAgentBrowser, onOpenCodeWorkspace, onOpenCommands,
    onOpenConversationImport, onOpenFile, onOpenMemory, onOpenMemoryGalaxy,
    onOpenProfile, onOpenSettings, onOpenTerminal, onOpenThread,
    onOpenWorkspaceSettings, onRefreshServerWorkspace, onRenameSelected, onDeleteSelected,
    onSessionQueryChange, onSidebarSectionChange, onToggleArchivedChats,
    onToggleFolder, onToggleThreadPin, onUploadFiles, onUploadFolder,
    onUploadMenuOpenChange, options.state,
  ]);
}
