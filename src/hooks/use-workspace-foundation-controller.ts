"use client";

import type { OnMount } from "@monaco-editor/react";
import { useCallback, useMemo, useRef, useState } from "react";
import type { ArtifactCitationSegment } from "@/lib/chat-content";
import type { EditorProblem } from "@/lib/editor-problems";
import type { EditorSide, InterfaceDensity } from "@/components/settings-hub";
import type { WorkspaceActiveView, WorkspaceSidebarSection } from "@/components/workspace/workspace-app-sidebar";
import { DEFAULT_WORKSPACE_FILES } from "@/components/workspace/ide-workspace-defaults";
import { createThreadId } from "@/components/workspace/ide-workspace-utils";
import type { WorkspaceCodeReviewDialogHostHandle } from "@/components/workspace/workspace-code-review-dialog-host";
import type { WorkspaceConversationDialogHostHandle } from "@/components/workspace/workspace-conversation-dialog-host";
import type { WorkspaceDeckHostHandle } from "@/components/workspace/workspace-deck-host";
import type { WorkspaceFileDialogHostHandle } from "@/components/workspace/workspace-file-dialog-host";
import type { WorkspaceGitPushDialogHostHandle } from "@/components/workspace/workspace-git-push-dialog-host";
import type { WorkspaceSettingsDeckHostHandle } from "@/components/workspace/workspace-settings-deck-host";
import type { WorkspaceSourceControlDialogHostHandle } from "@/components/workspace/workspace-source-control-dialog-host";
import type { WorkspaceUploadDialogHostHandle } from "@/components/workspace/workspace-upload-dialog-host";
import type { WorkspaceUtilityDeckHostHandle } from "@/components/workspace/workspace-utility-deck-host";
import { useDeploymentStatusController } from "@/hooks/use-deployment-status-controller";
import type { FusionAgentMode } from "@/hooks/use-fusion-chat";
import { useManagedPreviewController } from "@/hooks/use-managed-preview-controller";
import { useProviderPreferenceController } from "@/hooks/use-provider-preference-controller";
import { useThreadIndexController } from "@/hooks/use-thread-index-controller";
import { useTransientNoticeController } from "@/hooks/use-transient-notice-controller";
import { useWorkspaceConnectionController } from "@/hooks/use-workspace-connection-controller";
import { useWorkspaceDocumentController } from "@/hooks/use-workspace-document-controller";
import { useWorkspaceLayoutController } from "@/hooks/use-workspace-layout-controller";
import { useWorkspaceMonacoController } from "@/hooks/use-workspace-monaco-controller";
import { accountStorageKey } from "@/lib/account-client-state";
import type { WorkspaceLayout } from "@/lib/workspace-layout";

export function useWorkspaceFoundationController(resourceId: string, codeWorkspaceEnabled: boolean) {
  const documents = useWorkspaceDocumentController(DEFAULT_WORKSPACE_FILES);
  const {
    files, setFiles, activePath, setActivePath, openPaths, setOpenPaths,
    activeFile, hasActiveFile, openFiles, changedFiles,
    openDocument, closeDocument, updateDocument,
  } = documents;
  const [threadId, setThreadId] = useState("fusion-local-thread");
  const [branchName, setBranchName] = useState("main");
  const [sidebarSection, setSidebarSection] = useState<WorkspaceSidebarSection>("sessions");
  const [threadReloadToken, setThreadReloadToken] = useState(0);
  const [agentMode, setAgentMode] = useState<FusionAgentMode>("auto");
  const [agentModeMenuOpen, setAgentModeMenuOpen] = useState(false);
  const [focusMode, setFocusMode] = useState(false);
  const [ideWidth, setIdeWidth] = useState(58);
  const [editorSide, setEditorSide] = useState<EditorSide>("left");
  const [contextExplorerOpen, setContextExplorerOpen] = useState(false);
  const [changesOpen, setChangesOpen] = useState(false);
  const [appSidebarOpen, setAppSidebarOpen] = useState(true);
  const [explorerOpen, setExplorerOpen] = useState(false);
  const [ideOpen, setIdeOpen] = useState(false);
  const [browserOpen, setBrowserOpen] = useState(false);
  const [secondaryThreadId, setSecondaryThreadId] = useState("fusion-secondary-thread");
  const [problemsOpen, setProblemsOpen] = useState(false);
  const { problems, configureWorkspaceMonaco } = useWorkspaceMonacoController();
  const [terminalOpen, setTerminalOpen] = useState(false);
  const [sourceControlOpen, setSourceControlOpen] = useState(false);
  const [uploadMenuOpen, setUploadMenuOpen] = useState(false);
  const [activeView, setActiveView] = useState<WorkspaceActiveView>("chat");
  const connection = useWorkspaceConnectionController({
    resourceId,
    initialBrowserWorkspace: {
      files: DEFAULT_WORKSPACE_FILES,
      folders: ["src"],
      expandedFolders: ["src"],
      selectedFolder: "src",
      selectedTreeEntry: { kind: "file", path: DEFAULT_WORKSPACE_FILES[0].path },
      activePath: DEFAULT_WORKSPACE_FILES[0].path,
      openPaths: [DEFAULT_WORKSPACE_FILES[0].path],
    },
  });
  const { workspacePreference, serverWorkspace } = connection;
  const previewController = useManagedPreviewController({ workspacePreference, serverWorkspace });
  const [gitRemoteSettingsOpen, setGitRemoteSettingsOpen] = useState(false);
  const [activeArtifactCitation, setActiveArtifactCitation] = useState<ArtifactCitationSegment | null>(null);
  const [interfaceDensity, setInterfaceDensity] = useState<InterfaceDensity>("comfortable");
  const closeSidebarForMobileNotice = useCallback(() => {
    if (window.matchMedia("(max-width: 1040px)").matches) setAppSidebarOpen(false);
  }, []);
  const noticeController = useTransientNoticeController(closeSidebarForMobileNotice);
  const providerStorageKeys = useMemo(() => ({
    preference: accountStorageKey(resourceId, "fusion-provider"),
    apiKey: accountStorageKey(resourceId, "fusion-provider-api-key"),
  }), [resourceId]);
  const [hydrated, setHydrated] = useState(false);
  const provider = useProviderPreferenceController({
    codeWorkspaceEnabled,
    hydrated,
    storageKeys: providerStorageKeys,
    onNotice: noticeController.showNotice,
  });
  const threads = useThreadIndexController({ hydrated });
  const deployment = useDeploymentStatusController(provider.providerPreference, hydrated);
  const [cursor, setCursor] = useState({ line: 1, column: 1 });
  const synchronizeCommittedLayout = useCallback((next: WorkspaceLayout) => {
    setIdeOpen(next.open.ide);
    setBrowserOpen(next.open.browser);
  }, []);
  const activateWorkspacePane = useCallback(() => setActiveView("chat"), []);
  const ensureSecondaryChatThread = useCallback(() => {
    if (secondaryThreadId !== threadId) return;
    setSecondaryThreadId(threads.threadHistory.find((thread) => thread.id !== threadId)?.id ?? createThreadId());
  }, [secondaryThreadId, threadId, threads.threadHistory]);
  const layout = useWorkspaceLayoutController({
    codeWorkspaceEnabled,
    onLayoutCommitted: synchronizeCommittedLayout,
    onActivatePane: activateWorkspacePane,
    onOpenSecondaryChat: ensureSecondaryChatThread,
  });
  const appliedToolCalls = useRef(new Set<string>());
  const approvedToolSelections = useRef(new Map<string, Map<string, string>>());
  const editorRef = useRef<Parameters<OnMount>[0] | null>(null);
  const pendingProblemRef = useRef<EditorProblem | null>(null);
  const importInputRef = useRef<HTMLInputElement | null>(null);
  const uploadFilesInputRef = useRef<HTMLInputElement | null>(null);
  const uploadFolderInputRef = useRef<HTMLInputElement | null>(null);
  const chatFilesInputRef = useRef<HTMLInputElement | null>(null);
  const chatFolderInputRef = useRef<HTMLInputElement | null>(null);
  const workspaceDeckRef = useRef<WorkspaceDeckHostHandle | null>(null);
  const workspaceUtilityDeckRef = useRef<WorkspaceUtilityDeckHostHandle | null>(null);
  const workspaceSettingsDeckRef = useRef<WorkspaceSettingsDeckHostHandle | null>(null);
  const workspaceFileDialogRef = useRef<WorkspaceFileDialogHostHandle | null>(null);
  const workspaceSourceControlDialogRef = useRef<WorkspaceSourceControlDialogHostHandle | null>(null);
  const workspaceConversationDialogRef = useRef<WorkspaceConversationDialogHostHandle | null>(null);
  const workspaceUploadDialogRef = useRef<WorkspaceUploadDialogHostHandle | null>(null);
  const workspaceGitPushDialogRef = useRef<WorkspaceGitPushDialogHostHandle | null>(null);
  const workspaceCodeReviewDialogRef = useRef<WorkspaceCodeReviewDialogHostHandle | null>(null);
  const ownedStorageKey = useCallback((key: string) => accountStorageKey(resourceId, key), [resourceId]);

  return {
    codeWorkspaceEnabled,
    files, setFiles, activePath, setActivePath, openPaths, setOpenPaths,
    activeFile, hasActiveFile, openFiles, changedFiles, openDocument, closeDocument, updateDocument,
    threadId, setThreadId, branchName, setBranchName, sidebarSection, setSidebarSection,
    threadReloadToken, setThreadReloadToken, agentMode, setAgentMode,
    agentModeMenuOpen, setAgentModeMenuOpen, focusMode, setFocusMode, ideWidth, setIdeWidth,
    editorSide, setEditorSide,
    contextExplorerOpen, setContextExplorerOpen, changesOpen, setChangesOpen,
    appSidebarOpen, setAppSidebarOpen, explorerOpen, setExplorerOpen, ideOpen, setIdeOpen,
    browserOpen, setBrowserOpen, secondaryThreadId, setSecondaryThreadId,
    problemsOpen, setProblemsOpen, problems, configureWorkspaceMonaco,
    terminalOpen, setTerminalOpen, sourceControlOpen, setSourceControlOpen,
    uploadMenuOpen, setUploadMenuOpen, activeView, setActiveView,
    ...connection, ...previewController,
    gitRemoteSettingsOpen, setGitRemoteSettingsOpen, activeArtifactCitation, setActiveArtifactCitation,
    interfaceDensity, setInterfaceDensity, ...noticeController, ...provider,
    hydrated, setHydrated, ...threads, ...deployment, cursor, setCursor,
    ...layout, appliedToolCalls, approvedToolSelections, editorRef, pendingProblemRef,
    importInputRef, uploadFilesInputRef, uploadFolderInputRef, chatFilesInputRef, chatFolderInputRef,
    workspaceDeckRef, workspaceUtilityDeckRef, workspaceSettingsDeckRef, workspaceFileDialogRef,
    workspaceSourceControlDialogRef, workspaceConversationDialogRef, workspaceUploadDialogRef,
    workspaceGitPushDialogRef, workspaceCodeReviewDialogRef, ownedStorageKey,
  };
}
