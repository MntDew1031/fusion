"use client";

import { useCallback } from "react";
import { useCodeApplyController } from "@/hooks/use-code-apply-controller";
import { useComposerController } from "@/hooks/use-composer-controller";
import { useSourceControlController } from "@/hooks/use-source-control-controller";
import { useWorkspaceConversationActions } from "@/hooks/use-workspace-conversation-actions";
import type { useWorkspaceCoreRuntime } from "@/hooks/use-workspace-core-runtime";
import { useWorkspaceEditorCommandActions } from "@/hooks/use-workspace-editor-command-actions";
import { useWorkspaceIdeActionsController } from "@/hooks/use-workspace-ide-actions-controller";
import { useWorkspaceRecoveryActions } from "@/hooks/use-workspace-recovery-actions";
import { useWorkspaceServerMutations } from "@/hooks/use-workspace-server-mutations";
import { useWorkspaceShellActions } from "@/hooks/use-workspace-shell-actions";
import { useWorkspaceSourceActions } from "@/hooks/use-workspace-source-actions";
import { useWorkspaceSourceDialogActions } from "@/hooks/use-workspace-source-dialog-actions";
import {
  synchronizeClientActivePath,
  synchronizeClientFiles,
  synchronizeClientSelection,
  synchronizeClientThreadId,
  synchronizeClientWorkspace,
} from "@/lib/client-chat-context";

type WorkspaceCoreRuntime = ReturnType<typeof useWorkspaceCoreRuntime>;

export function useWorkspaceActionRuntime(core: WorkspaceCoreRuntime) {
  const {
    files, setFiles, activePath, setActivePath, openPaths, setOpenPaths,
    activeFile, hasActiveFile, branchName, setBranchName, setThreadReloadToken, codeWorkspaceEnabled,
    setAgentMode, setChangesOpen, setAppSidebarOpen,
    setExplorerOpen, setIdeOpen, problems, configureWorkspaceMonaco,
    setTerminalOpen, setSourceControlOpen, setActiveView, workspacePreference,
    persistWorkspacePreference, serverWorkspace, setServerWorkspace,
    hasGitRepository, captureBrowserWorkspace, restoreBrowserWorkspace,
    loadServerWorkspace, setNotice, showNotice, threadId, setThreadId,
    threadHistory, setThreadHistory, setShowArchivedChats,
    toggleThreadPin: toggleThreadPinInIndex, renameThread, setThreadArchived,
    deleteThread, setCursor, setLayout: setWorkspaceLayout,
    togglePane: toggleWorkspacePane, closePane: closeWorkspacePane,
    setActiveMobilePane, appliedToolCalls,
    approvedToolSelections, editorRef, pendingProblemRef,
    workspaceUtilityDeckRef, workspaceFileDialogRef, workspaceSourceControlDialogRef,
    workspaceConversationDialogRef, workspaceUploadDialogRef,
    workspaceCodeReviewDialogRef, ownedStorageKey, persistProfile,
    recordProfileActivity, resetTerminalTransport, resetTerminalWorkspace,
    terminalRunning, workspaceFolders, setWorkspaceFolders, expandedFolders,
    setExpandedFolders, selectedFolder, setSelectedFolder, selectedTreeEntry,
    setSelectedTreeEntry, availableWorkspaceFolders, captureCheckpoint,
    messages, setMessages, clearError, submitMessage, pinChatToLatest,
    openDocument, closeDocument, updateDocument, setInterfaceDensity,
    setEditorSide, editorSide, getServerFileBaseline, setServerFileBaseline,
    renameServerFileBaseline, deleteServerFileBaselines, refreshHostedCheckpoints,
  } = core;

  const {
    writeServerFile,
    writeServerFileBundle,
    writeServerFolder,
    renameServerPath,
    deleteServerPath,
    restoreHostedCheckpoint,
  } = useWorkspaceServerMutations({
    serverWorkspace,
    refreshHostedCheckpoints,
    getServerFileBaseline,
    setServerFileBaseline,
    renameServerFileBaseline,
    deleteServerFileBaselines,
  });

  const codeApply = useCodeApplyController({
    enabled: codeWorkspaceEnabled,
    threadId,
    messages,
    files,
    activePath,
    workspacePreference,
    serverWorkspace,
    dialogRef: workspaceCodeReviewDialogRef,
    appliedToolCalls,
    approvedToolSelections,
    setFiles,
    setActivePath,
    setOpenPaths,
    setIdeOpen,
    captureCheckpoint,
    recordActivity: recordProfileActivity,
    setNotice,
    writeServerFileBundle,
    synchronizeClientFiles,
    synchronizeClientActivePath,
  });

  const handleGitBranchChanged = useCallback((branch: string) => {
    setServerWorkspace((current) => ({ ...current, gitBranch: branch }));
    setBranchName(branch);
  }, [setBranchName, setServerWorkspace]);
  const sourceControl = useSourceControlController({
    enabled: hasGitRepository,
    workspace: serverWorkspace,
    onBranchChanged: handleGitBranchChanged,
    onNotice: showNotice,
  });
  const sourceDialogs = useWorkspaceSourceDialogActions({
    enabled: hasGitRepository,
    status: sourceControl.status,
    fallbackBranch: serverWorkspace.gitBranch ?? branchName,
    dialogRef: workspaceSourceControlDialogRef,
    setError: sourceControl.setError,
    runMutation: sourceControl.runMutation,
  });

  const submitAssignedChat = useCallback<typeof submitMessage>((message) => {
    if (core.chatServers.assignmentLabel) {
      showNotice("Confirm the server before sending a message.");
      return false;
    }
    return submitMessage(message);
  }, [core.chatServers.assignmentLabel, showNotice, submitMessage]);
  const composer = useComposerController({
    submitMessage: submitAssignedChat,
    onBeforeSubmit: () => pinChatToLatest("auto"),
    onSubmitted: () => recordProfileActivity(),
    onMetaEnter: codeWorkspaceEnabled ? () => workspaceUtilityDeckRef.current?.openLivePreview() : undefined,
    onNotice: showNotice,
  });

  const shell = useWorkspaceShellActions({
    editorSide,
    workspacePreference,
    serverWorkspace,
    loadServerWorkspace,
    toggleWorkspacePane,
    closeWorkspacePane,
    persistProfile,
    setInterfaceDensity,
    setEditorSide,
    setWorkspaceLayout,
    setWorkspaceFolders,
    setExpandedFolders,
    setSelectedFolder,
    setFiles,
    setActivePath,
    setOpenPaths,
    setSelectedTreeEntry,
    setBranchName,
    synchronizeClientWorkspace,
    showNotice,
  });

  const ide = useWorkspaceIdeActionsController({
    files,
    activePath,
    activeFile,
    hasActiveFile,
    problems,
    availableWorkspaceFolders,
    workspaceFolders,
    selectedFolder,
    selectedTreeEntry,
    workspacePreference,
    serverWorkspace,
    editorRef,
    pendingProblemRef,
    fileDialogRef: workspaceFileDialogRef,
    uploadDialogRef: workspaceUploadDialogRef,
    setFiles,
    setActivePath,
    setOpenPaths,
    setWorkspaceFolders,
    setExpandedFolders,
    setSelectedFolder,
    setSelectedTreeEntry,
    setActiveView,
    setIdeOpen,
    setWorkspaceLayout,
    setActiveMobilePane,
    setProblemsOpen: core.setProblemsOpen,
    setTerminalOpen,
    setCursor,
    openDocument,
    closeDocument,
    updateDocument,
    configureWorkspaceMonaco,
    writeServerFile,
    writeServerFileBundle,
    writeServerFolder,
    renameServerPath,
    deleteServerPath,
    loadServerWorkspaceSnapshot: shell.loadServerWorkspaceSnapshot,
    captureCheckpoint,
    recordActivity: recordProfileActivity,
    showNotice,
    synchronizeFiles: synchronizeClientFiles,
    synchronizeActivePath: synchronizeClientActivePath,
    synchronizeSelection: synchronizeClientSelection,
  });

  const conversation = useWorkspaceConversationActions({
    threadId,
    messages,
    threadHistory,
    ownedStorageKey,
    appliedToolCalls,
    approvedToolSelections,
    conversationDialogRef: workspaceConversationDialogRef,
    clearError,
    setMessages,
    resetDraft: composer.resetDraft,
    startServerDraft: codeWorkspaceEnabled ? undefined : core.chatServers.startDraft,
    setThreadId,
    setThreadReloadToken,
    setThreadHistory,
    setShowArchivedChats,
    setActiveView,
    setWorkspaceLayout,
    setActiveMobilePane,
    setAppSidebarOpen,
    setIdeOpen,
    setExplorerOpen,
    showNotice,
    updateClientThreadId: synchronizeClientThreadId,
    openFile: ide.openFile,
    toggleThreadPinInIndex,
    renameThread,
    setThreadArchived,
    deleteThread,
  });

  const recovery = useWorkspaceRecoveryActions({
    branchName,
    activePath,
    files,
    availableWorkspaceFolders,
    workspacePreference,
    legacyCheckpointsAvailable: core.legacyCheckpointsAvailable,
    hostedCheckpoints: core.hostedCheckpoints,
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
    loadServerWorkspaceSnapshot: shell.loadServerWorkspaceSnapshot,
    closeWorkspaceVault: () => workspaceUtilityDeckRef.current?.closeWorkspaceVault(),
    showNotice,
  });

  const source = useWorkspaceSourceActions({
    workspacePreference,
    serverWorkspace,
    hasGitRepository,
    files,
    workspaceFolders,
    expandedFolders,
    selectedFolder,
    selectedTreeEntry,
    activePath,
    openPaths,
    terminalRunning,
    gitStatus: sourceControl.status,
    ownedStorageKey,
    captureBrowserWorkspace,
    restoreBrowserWorkspace,
    loadServerWorkspaceSnapshot: shell.loadServerWorkspaceSnapshot,
    persistWorkspacePreference,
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
    setSourceControlOpen,
    setExplorerOpen,
    setChangesOpen,
    synchronizeClientWorkspace,
    refreshSourceControl: sourceControl.refresh,
    resetSourceControl: sourceControl.reset,
    runGitMutation: sourceControl.runMutation,
    setGitStatusError: sourceControl.setError,
    resetTerminalWorkspace,
    resetTerminalTransport,
    showNotice,
  });

  const editor = useWorkspaceEditorCommandActions({
    files,
    activeFile,
    hasActiveFile,
    workspacePreference,
    serverWorkspace,
    editorRef,
    writeServerFile,
    recordActivity: recordProfileActivity,
    openFile: ide.openFile,
    setActiveView,
    setIdeOpen,
    setWorkspaceLayout,
    setActiveMobilePane,
    setAgentMode,
    setInput: composer.setInput,
    setAppSidebarOpen,
    closeLivePreview: () => workspaceUtilityDeckRef.current?.closeLivePreview(),
    showNotice,
  });

  return {
    ...codeApply,
    gitStatus: sourceControl.status,
    gitStatusState: sourceControl.statusState,
    gitStatusError: sourceControl.error,
    setGitStatusError: sourceControl.setError,
    gitDiff: sourceControl.diff,
    closeGitDiff: sourceControl.closeDiff,
    gitDiffLoading: sourceControl.diffLoading,
    gitMutationKey: sourceControl.mutationKey,
    gitCommitMessage: sourceControl.commitMessage,
    setGitCommitMessage: sourceControl.setCommitMessage,
    refreshSourceControl: sourceControl.refresh,
    openGitDiff: sourceControl.openDiff,
    runGitMutation: sourceControl.runMutation,
    resetSourceControl: sourceControl.reset,
    ...sourceDialogs,
    input: composer.input,
    setInput: composer.setInput,
    pendingChatAttachments: composer.attachments,
    submit: composer.submit,
    handleInputKeyDown: composer.onInputKeyDown,
    stageChatAttachments: composer.stageAttachments,
    removeChatAttachment: composer.removeAttachment,
    ...shell,
    ...ide,
    ...conversation,
    ...recovery,
    ...source,
    ...editor,
  };
}
