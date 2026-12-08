"use client";

import { useMemo } from "react";
import { DEFAULT_WORKSPACE_FILES } from "@/components/workspace/ide-workspace-defaults";
import { useAgentPolicyController } from "@/hooks/use-agent-policy-controller";
import { useChatServers } from "@/hooks/use-chat-servers";
import { useDirectTerminalController } from "@/hooks/use-direct-terminal-controller";
import { useProfileActivityController } from "@/hooks/use-profile-activity-controller";
import { useStableEvent } from "@/hooks/use-stable-event";
import { useWorkspaceChatRuntime } from "@/hooks/use-workspace-chat-runtime";
import { useWorkspaceFoundationController } from "@/hooks/use-workspace-foundation-controller";
import { useWorkspaceHydrationController } from "@/hooks/use-workspace-hydration-controller";
import { useWorkspaceRecoveryController } from "@/hooks/use-workspace-recovery-controller";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import type { EditorFile } from "@/lib/editor-types";
import { useWorkspaceSynchronizationController } from "@/hooks/use-workspace-synchronization-controller";
import { useWorkspaceTreeController } from "@/hooks/use-workspace-tree-controller";
import {
  updateClientChatContext,
  synchronizeClientActivePath,
  synchronizeClientFiles,
  synchronizeClientThreadId,
} from "@/lib/client-chat-context";

const emptyWorkspaceFiles: EditorFile[] = [];

export type WorkspaceAuthIdentity = {
  firstName?: string | null;
  lastName?: string | null;
  email?: string | null;
  profilePictureUrl?: string | null;
  organizationId?: string | null;
  role?: string | null;
  roles?: string[] | null;
} | null;

export function useWorkspaceCoreRuntime({
  codeWorkspaceEnabled,
  identity,
  resourceId,
}: {
  codeWorkspaceEnabled: boolean;
  identity: WorkspaceAuthIdentity;
  resourceId: string;
}) {
  const foundation = useWorkspaceFoundationController(resourceId, codeWorkspaceEnabled);
  const chatServers = useChatServers({
    enabled: foundation.hydrated,
    threadId: foundation.threadId,
    threads: foundation.threadHistory,
    setThreads: foundation.setThreadHistory,
    legacyKey: codeWorkspaceEnabled ? memoryWorkspaceKey(foundation.workspacePreference.mode, foundation.workspacePreference.connectionId, foundation.workspacePreference.workspaceRoot) : undefined,
    legacyLabel: codeWorkspaceEnabled ? foundation.workspacePreference.mode === "server" ? foundation.serverWorkspace.label : "Browser workspace" : undefined,
  });
  const files = codeWorkspaceEnabled ? foundation.files : emptyWorkspaceFiles;
  const activePath = codeWorkspaceEnabled ? foundation.activePath : "";
  const maximumAgentAccess = foundation.deploymentPayload?.agentPolicy?.maximumAccess ?? "full-access";
  const policy = useAgentPolicyController({
    hydrated: foundation.hydrated,
    maximumAccess: maximumAgentAccess,
    accessModeStorageKey: foundation.ownedStorageKey("fusion-agent-access-mode"),
  });
  const profileActivity = useProfileActivityController({
    identity,
    hydrated: foundation.hydrated,
    profileStorageKey: foundation.ownedStorageKey("fusion-profile"),
    activityStorageKey: foundation.ownedStorageKey("fusion-activity"),
  });
  const recordTerminalActivity = useStableEvent(() => profileActivity.recordActivity());
  const terminal = useDirectTerminalController({
    open: foundation.terminalOpen,
    hydrated: foundation.hydrated,
    connectionId: foundation.serverWorkspace.connectionId,
    workspaceRoot: foundation.serverWorkspace.workspaceRoot,
    workspaceMode: foundation.workspacePreference.mode,
    storageKey: foundation.ownedStorageKey,
    onCommandComplete: recordTerminalActivity,
  });
  const tree = useWorkspaceTreeController({
    files,
    initialFilePath: codeWorkspaceEnabled ? DEFAULT_WORKSPACE_FILES[0].path : "",
  });
  const { workspacePreference, serverWorkspace } = foundation;
  const connectionId = workspacePreference.connectionId ?? "mounted";
  const matchesServerWorkspace = serverWorkspace.available && serverWorkspace.connectionId === connectionId
    && serverWorkspace.workspaceRoot === (workspacePreference.workspaceRoot ?? ".");
  const hostedCheckpoints = workspacePreference.mode === "server" && connectionId === "mounted" && matchesServerWorkspace
    ? serverWorkspace.hostedCheckpoints
    : undefined;
  const allowStoredMounted = resourceId === "fusion-local-owner" && serverWorkspace.hostedCheckpoints === undefined;
  const legacyCheckpointsAvailable = workspacePreference.mode === "browser"
    || (matchesServerWorkspace && (connectionId.startsWith("ssh-") || allowStoredMounted));
  const recovery = useWorkspaceRecoveryController({
    hydrated: foundation.hydrated,
    storageKey: foundation.ownedStorageKey("fusion-workspace-checkpoints"),
    workspaceFolders: tree.workspaceFolders,
    currentWorkspaceKey: memoryWorkspaceKey(
      workspacePreference.mode,
      workspacePreference.connectionId,
      workspacePreference.workspaceRoot,
    ),
    captureLegacy: legacyCheckpointsAvailable,
    allowStoredMounted,
  });
  const chatRuntime = useWorkspaceChatRuntime({
    primaryThreadId: foundation.threadId,
    secondaryThreadId: foundation.secondaryThreadId,
    reloadKey: foundation.threadReloadToken,
    enabled: foundation.hydrated,
    appliedToolCalls: foundation.appliedToolCalls,
    transport: {
      resourceId,
      providerPreference: foundation.providerPreference,
      providerConfig: foundation.activeProviderConfig,
      subscriptionRuntime: foundation.subscriptionRuntime,
      workspacePreference: foundation.workspacePreference,
      getServerRequest: chatServers.requestTarget,
      serverPickerEnabled: !codeWorkspaceEnabled,
      agentMode: foundation.agentMode,
      agentAccessMode: policy.accessMode,
    },
  });
  const threadIds = useMemo(
    () => foundation.threadHistory.map((thread) => thread.id),
    [foundation.threadHistory],
  );

  useWorkspaceHydrationController({
    codeWorkspaceEnabled,
    resourceId,
    ownedStorageKey: foundation.ownedStorageKey,
    hydrateProviderPreference: foundation.hydrateProviderPreference,
    hydrateCheckpoints: recovery.hydrateCheckpoints,
    loadServerWorkspace: foundation.loadServerWorkspace,
    mergeBrowserWorkspace: foundation.mergeBrowserWorkspace,
    restoreWorkspaceLayout: foundation.restoreLayout,
    updateClientContext: updateClientChatContext,
    setHydrated: foundation.setHydrated,
    setThreadId: foundation.setThreadId,
    setSecondaryThreadId: foundation.setSecondaryThreadId,
    setBranchName: foundation.setBranchName,
    setFiles: foundation.setFiles,
    setActivePath: foundation.setActivePath,
    setOpenPaths: foundation.setOpenPaths,
    setWorkspaceFolders: tree.setWorkspaceFolders,
    setExpandedFolders: tree.setExpandedFolders,
    setSelectedFolder: tree.setSelectedFolder,
    setSelectedTreeEntry: tree.setSelectedTreeEntry,
    setWorkspacePreference: foundation.setWorkspacePreference,
    setIdeOpen: foundation.setIdeOpen,
    setAgentMode: foundation.setAgentMode,
    setIdeWidth: foundation.setIdeWidth,
    setEditorSide: foundation.setEditorSide,
    setInterfaceDensity: foundation.setInterfaceDensity,
    setFocusMode: foundation.setFocusMode,
    setAppSidebarOpen: foundation.setAppSidebarOpen,
    setExplorerOpen: foundation.setExplorerOpen,
  });
  useWorkspaceSynchronizationController({
    codeWorkspaceEnabled,
    hydrated: foundation.hydrated,
    ownedStorageKey: foundation.ownedStorageKey,
    files,
    workspaceFolders: tree.workspaceFolders,
    expandedFolders: tree.expandedFolders,
    selectedFolder: tree.selectedFolder,
    selectedTreeEntry: tree.selectedTreeEntry,
    activePath,
    openPaths: foundation.openPaths,
    workspaceMode: foundation.workspacePreference.mode,
    captureBrowserWorkspace: foundation.captureBrowserWorkspace,
    ideOpen: foundation.ideOpen,
    browserOpen: foundation.browserOpen,
    workspaceLayout: foundation.layout,
    setWorkspaceLayout: foundation.setLayout,
    secondaryThreadId: foundation.secondaryThreadId,
    threadId: foundation.threadId,
    threadIds,
    setSecondaryThreadId: foundation.setSecondaryThreadId,
    agentMode: foundation.agentMode,
    focusMode: foundation.focusMode,
    ideWidth: foundation.ideWidth,
    editorSide: foundation.editorSide,
    status: chatRuntime.chat.status,
    requestThreadSync: foundation.requestThreadSync,
    synchronizeFiles: synchronizeClientFiles,
    synchronizeActivePath: synchronizeClientActivePath,
    synchronizeThreadId: synchronizeClientThreadId,
  });

  return {
    ...foundation,
    chatServers,
    files,
    activePath,
    hasActiveFile: codeWorkspaceEnabled && foundation.hasActiveFile,
    maximumAgentAccess,
    agentAccessMode: policy.accessMode,
    setAgentAccessMode: policy.setAccessMode,
    userToolPolicy: policy.policy,
    userToolPolicyMaximum: policy.maximumPolicy,
    approveForMeSummary: policy.approveForMeSummary,
    persistUserToolPolicy: policy.savePolicy,
    profile: profileActivity.profile,
    activity: profileActivity.activity,
    persistProfile: profileActivity.saveProfile,
    recordProfileActivity: profileActivity.recordActivity,
    terminalHeight: terminal.height,
    terminalExpanded: terminal.expanded,
    terminalTabs: terminal.tabs,
    activeTerminalTabId: terminal.activeTabId,
    terminalRunning: terminal.running,
    terminalConnectionState: terminal.connectionState,
    terminalConnectionError: terminal.connectionError,
    terminalHistoryOpen: terminal.historyOpen,
    terminalCommandHistory: terminal.history,
    terminalEntries: terminal.entries,
    terminalCommand: terminal.command,
    terminalCwd: terminal.cwd,
    terminalOutputRef: terminal.outputRef,
    startTerminalResize: terminal.startResize,
    resizeTerminalByKeyboard: terminal.resizeWithKeyboard,
    toggleTerminalExpansion: terminal.toggleExpansion,
    selectTerminalTab: terminal.selectTab,
    closeTerminalTab: terminal.closeTab,
    addTerminalTab: terminal.addTab,
    toggleTerminalHistory: terminal.toggleHistory,
    clearTerminalOutput: terminal.clearOutput,
    reconnectTerminal: terminal.reconnect,
    clearTerminalHistory: terminal.clearHistory,
    chooseTerminalHistory: terminal.chooseHistory,
    changeTerminalCommand: terminal.changeCommand,
    navigateTerminalHistory: terminal.navigateHistory,
    interruptTerminalCommand: terminal.interrupt,
    submitTerminalCommand: terminal.submit,
    executeTerminalCommand: terminal.execute,
    resetTerminalTransport: terminal.resetTransport,
    resetTerminalWorkspace: terminal.resetWorkspace,
    ...tree,
    checkpoints: recovery.checkpoints,
    hostedCheckpoints,
    legacyCheckpointsAvailable,
    captureCheckpoint: recovery.captureCheckpoint,
    contextInspectorOpen: chatRuntime.context.contextInspectorOpen,
    setContextInspectorOpen: chatRuntime.context.setContextInspectorOpen,
    excludedContextPaths: chatRuntime.context.excludedContextPaths,
    excludeContextPath: chatRuntime.context.excludeContextPath,
    restoreContextPath: chatRuntime.context.restoreContextPath,
    secondaryTransport: chatRuntime.secondaryTransport,
    messages: chatRuntime.chat.messages,
    setMessages: chatRuntime.chat.setMessages,
    status: chatRuntime.chat.status,
    error: chatRuntime.chat.error,
    clearError: chatRuntime.chat.clearError,
    resumeStream: chatRuntime.chat.resumeStream,
    stop: chatRuntime.chat.stop,
    addToolApprovalResponse: chatRuntime.chat.addToolApprovalResponse,
    submitMessage: chatRuntime.chat.submitMessage,
    executionRuntime: chatRuntime.chat.executionRuntime,
    runningThreadIds: chatRuntime.chat.runningThreadIds,
    threadLoadState: chatRuntime.chat.loadState,
    threadLoadingId: chatRuntime.chat.loadingThreadId,
    messageListRef: chatRuntime.scroll.containerRef,
    isChatNearBottom: chatRuntime.scroll.isNearBottom,
    handleChatScroll: chatRuntime.scroll.onScroll,
    pinChatToLatest: chatRuntime.scroll.pinToLatest,
    visibleMessages: chatRuntime.transcript.visibleMessages,
    hiddenMessageCount: chatRuntime.transcript.hiddenMessageCount,
    historyRevealStep: chatRuntime.transcript.revealStep,
    approvalSafetyExpansionCount: chatRuntime.transcript.approvalSafetyExpansionCount,
    revealEarlierHistory: chatRuntime.transcript.revealEarlier,
    revealAllHistory: chatRuntime.transcript.revealAll,
  };
}
