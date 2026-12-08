"use client";

import { useMemo, useState } from "react";
import { ProfileView } from "@/components/profile-view";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";
import { useWorkspaceCommandController } from "@/hooks/use-workspace-command-controller";
import { useWorkspaceActionRuntime } from "@/hooks/use-workspace-action-runtime";
import { usePrimaryChatComposerPresentation } from "@/hooks/use-primary-chat-composer-presentation";
import { useWorkspaceSidebarPresentation } from "@/hooks/use-workspace-sidebar-presentation";
import { useCompactWorkspaceChrome } from "@/hooks/use-compact-workspace-chrome";
import { usePrimaryWorkspacePaneEvents } from "@/hooks/use-primary-workspace-pane-events";
import { useWorkspaceSessionPresentation } from "@/hooks/use-workspace-session-presentation";
import {
  useWorkspaceCoreRuntime,
  type WorkspaceAuthIdentity,
} from "@/hooks/use-workspace-core-runtime";
import { useStableEvent } from "@/hooks/use-stable-event";
import { MemoryGalaxy } from "@/components/memory-galaxy";
import { MemoryVaultPane } from "@/components/memory-vault-settings";
import type { WorkspaceSettingsMemoryTarget } from "@/components/workspace/workspace-settings-deck-host";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import { checkpointBelongsToWorkspace } from "@/hooks/use-workspace-recovery-controller";
import { chatBranchTopology } from "@/lib/chat-branching";
import { setWorkspacePaneOpen } from "@/lib/workspace-layout";
import { WorkspaceIconRail, WorkspaceSidebarResize } from "@/components/workspace/workspace-icon-rail";
import { WorkspaceWindowBar } from "@/components/workspace/workspace-window-bar";
import { WorkspaceOverlayLayer } from "@/components/workspace/workspace-overlay-layer";
import { WorkspaceAppSidebar, type WorkspaceActiveView } from "@/components/workspace/workspace-app-sidebar";
import { WorkspacePaneSurface } from "@/components/workspace/workspace-pane-surface";
import { WORKSPACE_PROMPT_RECIPES } from "@/components/workspace/ide-workspace-defaults";
import { messageText } from "@/components/workspace/ide-workspace-utils";
import { getClientChatSelection } from "@/lib/client-chat-context";

export function IdeWorkspace({
  codeWorkspaceEnabled = false,
  authEnabled = false,
  canAdminister = false,
  identity = null,
  resourceId = "fusion-local-owner",
}: {
  codeWorkspaceEnabled?: boolean;
  authEnabled?: boolean;
  canAdminister?: boolean;
  identity?: WorkspaceAuthIdentity;
  resourceId?: string;
}) {
  useRenderCommitDiagnostic("workspace-root");
  const coreRuntime = useWorkspaceCoreRuntime({ identity, resourceId, codeWorkspaceEnabled });
  const actionRuntime = useWorkspaceActionRuntime(coreRuntime);
  const {
    files, activePath,
    activeFile, hasActiveFile,
    threadId, branchName, sidebarSection, setSidebarSection,
    agentMode, setAgentMode,
    agentModeMenuOpen, setAgentModeMenuOpen, focusMode, setFocusMode, ideWidth,
    editorSide,
    contextExplorerOpen, setContextExplorerOpen, setChangesOpen,
    appSidebarOpen, setAppSidebarOpen, setExplorerOpen, ideOpen, setIdeOpen,
    browserOpen, setBrowserOpen,
    setProblemsOpen,
    setTerminalOpen, setSourceControlOpen,
    uploadMenuOpen, setUploadMenuOpen, activeView, setActiveView,
    workspacePreference,
    serverWorkspace, hasGitRepository,
    devContainer, devContainerRuntime, previewBusy, previewDiscovery, previewError,
    previewSessions, refreshPreviewProcesses, selectedPreviewId, setSelectedPreviewId,
    startPreviewProcess, stopPreviewProcess, gitRemoteSettingsOpen, setGitRemoteSettingsOpen,
    activeArtifactCitation, setActiveArtifactCitation, interfaceDensity,
    notice, showNotice, providerPreference,
    subscriptionRuntime, saveProvider, selectAvailableModel,
    synchronizeServerModel, hydrated, threadHistory,
    sessionQuery, setSessionQuery, showArchivedChats, setShowArchivedChats,
    threadPresentationBusyId, requestThreadSync, undoDeleteThread,
    archivedThreadCount, visibleThreads,
    deploymentPayload, statusPayload,
    layout: workspaceLayout, setLayout: setWorkspaceLayout, visiblePanes, chatOpen,
    menuOpen: workspaceLayoutMenuOpen, setMenuOpen: setWorkspaceLayoutMenuOpen,
    draggedPane: draggedWorkspacePane, setDraggedPane: setDraggedWorkspacePane,
    activeMobilePane, setActiveMobilePane,
    choosePreset: chooseWorkspaceLayout, togglePane: toggleWorkspacePane,
    movePane: shiftWorkspacePane, movePaneTo: moveWorkspacePaneToTarget,
    approvedToolSelections, importInputRef,
    uploadFilesInputRef, uploadFolderInputRef, chatFilesInputRef, chatFolderInputRef,
    workspaceDeckRef, workspaceUtilityDeckRef, workspaceSettingsDeckRef,
    workspaceFileDialogRef, workspaceSourceControlDialogRef, workspaceConversationDialogRef,
    workspaceUploadDialogRef, workspaceGitPushDialogRef, workspaceCodeReviewDialogRef,
    maximumAgentAccess, agentAccessMode, setAgentAccessMode,
    userToolPolicy, userToolPolicyMaximum, approveForMeSummary, persistUserToolPolicy,
    profile, activity, recordProfileActivity,
    startTerminalResize, resizeTerminalByKeyboard,
    toggleTerminalExpansion, selectTerminalTab, closeTerminalTab, addTerminalTab,
    toggleTerminalHistory, clearTerminalOutput, reconnectTerminal, clearTerminalHistory,
    chooseTerminalHistory, changeTerminalCommand, navigateTerminalHistory,
    interruptTerminalCommand, submitTerminalCommand, executeTerminalCommand,
    expandedFolders,
    selectedTreeEntry,
    contextExplorerQuery, setContextExplorerQuery,
    explorerRows, contextExplorerRows, checkpoints, hostedCheckpoints, legacyCheckpointsAvailable,
    contextInspectorOpen, setContextInspectorOpen, excludedContextPaths,
    excludeContextPath, restoreContextPath,
    messages, status, stop,
    addToolApprovalResponse, submitMessage,
    threadLoadState, threadLoadingId,
    pinChatToLatest,
  } = coreRuntime;

  // Desktop navigation must not become an open modal drawer merely because
  // the viewport crosses into compact mode (rotation, split view, or resize).
  useCompactWorkspaceChrome(setAppSidebarOpen, setExplorerOpen);

  const {
    stageAssistantCodeApply, rejectAssistantCodeProposal, applyAssistantCodeProposal, applyReviewConflict,
    gitStatus, gitStatusError, setGitStatusError,
    gitMutationKey, setGitCommitMessage,
    refreshSourceControl, openGitDiff, runGitMutation, resetSourceControl,
    openBranchPicker, saveBranch, openWorktreeDialog,
    input, setInput, pendingChatAttachments, submit, handleInputKeyDown,
    stageChatAttachments, removeChatAttachment,
    changeInterfaceDensity, changeEditorSide, toggleEditorSide, saveProfile,
    problemCounts, openFile, openProblemsPanel, openProblem,
    openDirectTerminal, toggleDirectTerminal, toggleFolder, beginRename, beginDelete, renameWorkspaceEntry, deleteWorkspaceEntry,
    closeFile, updateActiveFile, handleMount, createFile, createFolder,
    createWorkspaceFile, createWorkspaceFolder, stageWorkspaceUpload, applyWorkspaceUpload,
    newTask, openThread, toggleThreadPin, openSessionManager, renameManagedSession,
    archiveManagedSession, removeManagedSession, openQuickFile, exportSession,
    conversationShareTargetFor, openConversationShare, copyMessage, activateBranch,
    createManualCheckpoint, restoreCheckpoint, restoreHosted, exportWorkspaceBundle, importWorkspaceBundle,
    saveWorkspace, refreshServerWorkspace, openSourceControl, openManagedWorktree,
    returnToBaseWorkspace, createManagedWorktree, removeManagedWorktree,
    loadGitPushRemotes, previewGitPush, applyGitPush, saveActiveFile,
    formatActiveDocument, openSymbolOutline, openCodeSearchResult, selectPromptRecipe,
    requestPreviewStarter,
  } = actionRuntime;

  const sessionPresentation = useWorkspaceSessionPresentation({
    provider: {
      providerPreference,
      subscriptionRuntime,
      statusPayload,
      onServerModelChange: synchronizeServerModel,
    },
    branch: {
      threadId,
      messages,
      status,
      loadingThreadId: threadLoadingId,
      loadState: threadLoadState,
      submitMessage,
      recordActivity: recordProfileActivity,
      onActivateBranch: activateBranch,
      onNotice: showNotice,
    },
    context: {
      files,
      activePath,
      excludedPaths: excludedContextPaths,
      conversationText: messages.map(messageText).join("\n"),
      conversationMessageCount: messages.length,
      attachments: pendingChatAttachments,
    },
    contextActions: {
      excludePath: excludeContextPath,
      restorePath: restoreContextPath,
      removeAttachment: removeChatAttachment,
      onNotice: showNotice,
    },
    files,
    activePath,
    selection: getClientChatSelection(),
    messages,
    threadId,
    threadHistory,
    hasGitRepository,
    setSourceControlOpen,
    resetSourceControl,
    persistUserToolPolicy,
    showNotice,
  });
  const {
    modelName,
    modelReady,
    modelContext, modelUnavailableReason, modelToolsUnavailable, picker,
    toolParts,
    pendingApprovals,
    completedTools,
    runLedgerEntries,
    selectionLabel,
    activeThread,
    contextContributions,
    estimatedContextTokens,
    preview,
    saveUserToolPolicy,
    handleContextContributionAction,
    editingMessageId,
    editingMessageText,
    setEditingMessageText,
    branchBusyMessageId,
    beginMessageEdit,
    cancelMessageEdit,
    submitMessageEdit,
    retryAssistantMessage,
    createChatBranch,
  } = sessionPresentation;
  const showReasoningInChat = picker.showModelReasoning;
  const openSystemPulse = useStableEvent((opener?: HTMLElement | null) => workspaceSettingsDeckRef.current?.openStatus(opener));
  const paneEvents = usePrimaryWorkspacePaneEvents({
    refs: {
      deck: workspaceDeckRef, utilityDeck: workspaceUtilityDeckRef,
      settingsDeck: workspaceSettingsDeckRef, sourceDialog: workspaceSourceControlDialogRef,
      gitPushDialog: workspaceGitPushDialogRef, approvedToolSelections,
      chatFilesInput: chatFilesInputRef, chatFolderInput: chatFolderInputRef,
    },
    state: {
      memoryWorkspaceKey: memoryWorkspaceKey(workspacePreference.mode, workspacePreference.connectionId, workspacePreference.workspaceRoot),
      setActiveView, setIdeOpen, setWorkspaceLayout, setActiveMobilePane,
      setSourceControlOpen, setExplorerOpen, setChangesOpen, setProblemsOpen,
      setTerminalOpen, setContextExplorerOpen, setContextExplorerQuery,
      setGitStatusError, setGitCommitMessage, setGitRemoteSettingsOpen,
      setActiveArtifactCitation, setEditingMessageText, setAgentAccessMode,
    },
    ide: {
      openSourceControl, openProblemsPanel, openSystemPulse, editorMount: handleMount,
      editorChange: updateActiveFile, openFile, closeFile, openSymbolOutline,
      formatActiveDocument, saveActiveFile, openProblem, toggleDirectTerminal,
      startTerminalResize, resizeTerminalByKeyboard, toggleTerminalExpansion,
      selectTerminalTab, closeTerminalTab, addTerminalTab, toggleTerminalHistory,
      clearTerminalOutput, reconnectTerminal, clearTerminalHistory, chooseTerminalHistory,
      changeTerminalCommand, navigateTerminalHistory, interruptTerminalCommand,
      submitTerminalCommand, refreshServerWorkspace, beginRename, beginDelete, createFolder,
      createFile, toggleFolder, refreshSourceControl, runGitMutation,
      openBranchPicker, returnToBaseWorkspace, openManagedWorktree, openWorktreeDialog,
      openGitDiff,
    },
    chat: {
      chooseChatLayout: () => chooseWorkspaceLayout(["chat"]), openConversationShare,
      submit, copyMessage, beginMessageEdit, retryAssistantMessage, createChatBranch,
      cancelMessageEdit, submitMessageEdit, executeTerminalCommand,
      stageAssistantCodeApply, addToolApprovalResponse, submitMessage,
      pinChatToLatest: () => pinChatToLatest(), selectAvailableModel, stop, showNotice,
    },
  });
  const { primaryIde, primaryChat } = paneEvents;
  const branchTopology = useMemo(() => chatBranchTopology(messages), [messages]);
  const primaryChatRenderDependencies = useMemo(() => [
    profile.displayName,
    status,
    pendingApprovals,
    branchBusyMessageId,
    editingMessageId,
    editingMessageText,
    workspacePreference.mode,
    files,
    threadId,
    branchTopology,
    showReasoningInChat,
  ], [
    profile.displayName,
    status,
    pendingApprovals,
    branchBusyMessageId,
    editingMessageId,
    editingMessageText,
    workspacePreference.mode,
    files,
    threadId,
    branchTopology,
    showReasoningInChat,
  ]);
  const { commands, runCommand } = useWorkspaceCommandController({
    codeWorkspaceEnabled,
    ideOpen,
    browserOpen,
    editorSide,
    focusMode,
    problemCount: problemCounts.total,
    actions: {
      newChat: newTask,
      togglePane: toggleWorkspacePane,
      toggleIdeShortcut: () => { setActiveView("chat"); setIdeOpen((open) => !open); },
      flipEditor: () => { setActiveView("chat"); setIdeOpen(true); toggleEditorSide(); },
      createFile: () => { setActiveView("chat"); setIdeOpen(true); createFile(); },
      createFolder: () => { setActiveView("chat"); setIdeOpen(true); createFolder(); },
      openModels: () => workspaceSettingsDeckRef.current?.openProvider(),
      openConnections: () => workspaceSettingsDeckRef.current?.openWorkspace(),
      openProfile: () => setActiveView("profile"),
      openPulse: openSystemPulse,
      openChanges: () => { setActiveView("chat"); setIdeOpen(true); setChangesOpen(true); },
      openProblems: openProblemsPanel,
      formatDocument: () => void formatActiveDocument(),
      openSymbols: () => void openSymbolOutline(),
      exportSession,
      shareConversation: () => openConversationShare(),
      openQuickFile: () => workspaceDeckRef.current?.openQuickFile(),
      openCodeSearch: () => workspaceDeckRef.current?.openCodeSearch(),
      openPromptReactor: () => workspaceDeckRef.current?.openPromptReactor(),
      openPreview: () => workspaceUtilityDeckRef.current?.openLivePreview(),
      openWorkspaceVault: () => workspaceUtilityDeckRef.current?.openWorkspaceVault(),
      exportWorkspace: exportWorkspaceBundle,
      importWorkspace: () => importInputRef.current?.click(),
      openRunLedger: () => workspaceUtilityDeckRef.current?.openRunLedger(),
      toggleFocus: () => setFocusMode((active) => !active),
      toggleCommands: () => workspaceDeckRef.current?.toggleCommands(),
      saveActiveFile: () => window.document.querySelector<HTMLButtonElement>("[data-action='save-active-file']")?.click(),
      closeTransientSurfaces: () => {
        setWorkspaceLayoutMenuOpen(false);
        setContextInspectorOpen(false);
        workspaceDeckRef.current?.closeAll();
        setChangesOpen(false);
        workspaceUtilityDeckRef.current?.closeAll();
        workspaceSettingsDeckRef.current?.closeAll();
        workspaceFileDialogRef.current?.close();
        workspaceSourceControlDialogRef.current?.close();
        workspaceConversationDialogRef.current?.closeAll();
        workspaceUploadDialogRef.current?.close();
        workspaceGitPushDialogRef.current?.close();
      },
    },
  });

  const primaryChatComposer = usePrimaryChatComposerPresentation({
    codeWorkspaceEnabled,
    onSubmit: primaryChat.submit,
    modelToolsUnavailable,
    statusBar: {
      mode: agentMode,
      menuOpen: agentModeMenuOpen,
      estimatedContextTokens,
      modelContext,
      contextContributions,
      contextInspectorOpen,
      onMenuOpenChange: setAgentModeMenuOpen,
      onModeChange: setAgentMode,
      onContextInspectorOpenChange: setContextInspectorOpen,
      onContextContributionAction: handleContextContributionAction,
    },
    contextExplorer: {
      open: contextExplorerOpen,
      workspaceLabel: workspacePreference.mode === "server" ? serverWorkspace.label : "Fusion workspace",
      query: contextExplorerQuery,
      rows: contextExplorerRows,
      files,
      activePath: hasActiveFile ? activeFile.path : null,
      expandedFolders,
      onQueryChange: setContextExplorerQuery,
      onToggleDirectory: primaryIde.toggleExplorerFolder,
      onOpenFile: primaryChat.openContextFile,
      onOpenFullIde: primaryChat.openFullIde,
      onOpenWorkspaceSettings: primaryChat.openWorkspaceFromExplorer,
      onClose: primaryChat.closeContextExplorer,
    },
    contextBar: {
      workspaceMode: workspacePreference.mode,
      connectionId: workspacePreference.connectionId,
      workspaceRoot: workspacePreference.workspaceRoot ?? ".",
      serverLabel: serverWorkspace.label,
      activeFilePath: hasActiveFile ? activeFile.path : null,
      selectionLabel,
      gitBranch: hasGitRepository ? serverWorkspace.gitBranch ?? branchName : null,
      onBrowseWorkspace: primaryChat.toggleContextExplorer,
      onOpenMemoryVault: primaryChat.openMemory,
      onOpenActiveFile: primaryChat.openActiveFile,
      onInspectSelection: primaryChat.inspectSelection,
      onOpenBranchPicker: primaryIde.createSourceBranch,
    },
    inputShell: {
      input,
      attachments: pendingChatAttachments,
      accessMode: agentAccessMode,
      maximumAccessMode: maximumAgentAccess,
      approveForMeSummary,
      pendingApprovals,
      ...picker,
      running: status === "streaming" || status === "submitted",
      onInputChange: setInput,
      onInputKeyDown: handleInputKeyDown,
      onRemoveAttachment: removeChatAttachment,
      onBrowseFiles: primaryChat.browseFiles,
      onBrowseFolder: primaryChat.browseFolder,
      onOpenPromptReactor: primaryChat.openPromptReactor,
      onOpenCommandDeck: primaryChat.openCommandDeck,
      onAccessModeChange: primaryChat.changeAgentAccess,
      onModelChange: primaryChat.changeModel,
      onManageModels: primaryChat.manageModels,
      onStop: primaryChat.stop,
    },
  });

  const [memoryPane, setMemoryPane] = useState<(WorkspaceSettingsMemoryTarget & { returnView: WorkspaceActiveView }) | null>(null);
  const [memoryTreeTarget, setMemoryTreeTarget] = useState<HTMLDivElement | null>(null);
  const openMemoryPane = useStableEvent((target: WorkspaceSettingsMemoryTarget) => {
    setMemoryPane((current) => ({ ...target, returnView: activeView === "memory" ? current?.returnView ?? "chat" : activeView }));
    setActiveView("memory");
    setFocusMode(false);
    setSidebarSection("memories");
    setAppSidebarOpen(!target.initialPath || !window.matchMedia("(max-width: 1040px)").matches);
  });
  const closeMemoryPane = useStableEvent(() => {
    setActiveView(memoryPane?.returnView ?? "chat");
    setMemoryPane(null);
    window.dispatchEvent(new CustomEvent("fusion:memory-vault-updated"));
  });
  const workspaceSidebar = useWorkspaceSidebarPresentation({
    state: {
      codeWorkspaceEnabled,
      activeView, sidebarSection, browserOpen, showArchivedChats, archivedThreadCount,
      sessionQuery, visibleThreads, currentThreadId: threadId, threadLoadingId, runningThreadIds: coreRuntime.runningThreadIds,
      threadPresentationBusyId, workspacePreference, serverWorkspaceLabel: serverWorkspace.label,
      uploadMenuOpen, selectedTreeEntry, explorerRows, expandedFolders, files,
      activePath: hasActiveFile ? activeFile.path : null, profileDisplayName: profile.displayName,
    },
    setActiveView, setSidebarSection, setAppSidebarOpen, setIdeOpen, setBrowserOpen,
    setExplorerOpen, setUploadMenuOpen, setSessionQuery, setShowArchivedChats,
    setWorkspaceLayout, setActiveMobilePane,
    openCommands: () => workspaceDeckRef.current?.openCommands(),
    openSettings: (opener) => workspaceSettingsDeckRef.current?.openHub(opener),
    openConnectedServers: (startAdding) => workspaceSettingsDeckRef.current?.openConnectedServers(startAdding),
    newTask,
    openConversationImport: () => workspaceConversationDialogRef.current?.openImport(),
    openThread,
    toggleThreadPin: (thread) => { void toggleThreadPin(thread); },
    openSessionManager,
    openWorkspaceSettings: () => workspaceSettingsDeckRef.current?.openWorkspace(),
    refreshServerWorkspace,
    openUploadFiles: () => uploadFilesInputRef.current?.click(),
    openUploadFolder: () => uploadFolderInputRef.current?.click(),
    beginRename, beginDelete, createFolder, createFile, openDirectTerminal, toggleFolder, openFile,
    openMemory: (targetKey, initialPath) => workspaceSettingsDeckRef.current?.openMemory({ workspaceKey: targetKey, initialPath }),
  });

  const handleConversationImported = useStableEvent((thread: { id: string; title: string; updatedAt: number }) => {
    activateBranch(thread);
    requestThreadSync();
  });
  const handleWorkflowPrompt = useStableEvent((prompt: string) => {
    setInput(prompt);
    setActiveView("chat");
    showNotice("Workflow loaded into the composer for review.");
  });
  const openArtifactCitationFile = useStableEvent((path: string, line: number) => {
    if (!codeWorkspaceEnabled || !activeArtifactCitation) return;
    setActiveView("chat");
    setIdeOpen(true);
    setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    setActiveMobilePane("ide");
    openProblem({
      id: `citation-${activeArtifactCitation.reference}-${path}-${line}`,
      path,
      severity: "info",
      message: "Opened from cited source evidence.",
      source: "Fusion citation",
      line,
      column: 1,
      endLine: line,
      endColumn: 1,
    });
    setActiveArtifactCitation(null);
  });
  return (
    <main
      className={`fusion-shell ui-${interfaceDensity} editor-${editorSide} ${appSidebarOpen ? "" : "app-sidebar-collapsed"} ${visiblePanes.length === 1 && chatOpen ? "chat-only" : ""} ${focusMode ? "focus-field" : ""}`}
      style={{ "--ide-share": `${ideWidth}%` } as React.CSSProperties}
      data-hydrated={hydrated}
      data-code-workspace-enabled={codeWorkspaceEnabled}
      data-active-view={activeView}
      data-thread-id={threadId}
      data-agent-mode={agentMode}
      data-focus-mode={focusMode}
      data-ide-width={ideWidth}
      data-editor-side={editorSide}
      data-pane-count={visiblePanes.length}
    >
      <WorkspaceWindowBar
        codeWorkspaceEnabled={codeWorkspaceEnabled}
        modelReady={modelReady}
        title={activeView === "memory" ? "Memory Vault" : activeView === "galaxy" ? (codeWorkspaceEnabled ? "Memory Galaxy" : "Fusion") : activeView === "profile" ? "Account" : !codeWorkspaceEnabled && activeMobilePane === "browser" ? "Browser" : activeThread?.title ?? "New chat"}
        chat={activeView === "chat" && chatOpen ? { events: primaryChat, hasMessages: messages.length > 0 } : undefined}
        focusMode={focusMode}
        sidebarOpen={appSidebarOpen}
        browserOpen={browserOpen}
        ideOpen={ideOpen}
        layoutMenuOpen={workspaceLayoutMenuOpen}
        layout={workspaceLayout}
        draggedPane={draggedWorkspacePane}
        onToggleSidebar={() => setAppSidebarOpen((open) => !open)}
        onOpenPulse={openSystemPulse}
        onOpenCommands={() => workspaceDeckRef.current?.openCommands()}
        onFocusModeChange={setFocusMode}
        onLayoutMenuOpenChange={setWorkspaceLayoutMenuOpen}
        onLayoutPreset={chooseWorkspaceLayout}
        onTogglePane={toggleWorkspacePane}
        onMovePane={shiftWorkspacePane}
        onMovePaneTo={moveWorkspacePaneToTarget}
        onDraggedPaneChange={setDraggedWorkspacePane}
        onOpenSettings={(opener) => workspaceSettingsDeckRef.current?.openHub(opener)}
      />
      <WorkspaceIconRail
        section={activeView === "memory" || activeView === "galaxy" || (codeWorkspaceEnabled && appSidebarOpen && sidebarSection === "memories") ? "memory" : activeMobilePane === "browser" ? "browser" : activeView === "chat" ? "chat" : null}
        onChat={() => {
          setActiveView("chat");
          setSidebarSection("sessions");
          if (chatOpen) setActiveMobilePane("chat");
          else toggleWorkspacePane("chat");
          setAppSidebarOpen(!window.matchMedia("(max-width: 1040px)").matches);
        }}
        onMemory={() => {
          if (!codeWorkspaceEnabled) return workspaceSettingsDeckRef.current?.openMemory();
          setFocusMode(false);
          setSidebarSection("memories");
          setAppSidebarOpen(true);
        }}
        onBrowser={workspaceSidebar.onOpenAgentBrowser}
        onSettings={(opener) => workspaceSettingsDeckRef.current?.openHub(opener)}
      />
      <WorkspaceSidebarResize />
      <WorkspaceAppSidebar {...workspaceSidebar} showScrim={appSidebarOpen} memoryTreeRef={setMemoryTreeTarget} serverPicker={codeWorkspaceEnabled ? undefined : coreRuntime.chatServers} />

      <section className="main-stage">
        {activeView === "profile" ? (
          <ProfileView profile={profile} activity={activity} identity={identity} authEnabled={authEnabled} onBack={() => setActiveView("chat")} onSave={saveProfile} />
        ) : activeView === "memory" && memoryPane ? (
          <MemoryVaultPane key={codeWorkspaceEnabled ? memoryPane.workspaceKey : coreRuntime.chatServers.selection} {...memoryPane} codeWorkspaceEnabled={codeWorkspaceEnabled} serverSelection={codeWorkspaceEnabled ? undefined : coreRuntime.chatServers.selection}
            sidebarTarget={memoryTreeTarget} onClose={closeMemoryPane} onOpenGalaxy={workspaceSidebar.onOpenMemoryGalaxy}
            onOpenTree={() => { setSidebarSection("memories"); setAppSidebarOpen(true); }}
            onChooseNote={() => { if (window.matchMedia("(max-width: 1040px)").matches) setAppSidebarOpen(false); }}
          />
        ) : activeView === "galaxy" ? (
          <MemoryGalaxy
            workspaceKey={memoryWorkspaceKey(workspacePreference.mode, workspacePreference.connectionId, workspacePreference.workspaceRoot)}
            onOpenVault={(targetKey) => workspaceSettingsDeckRef.current?.openMemory({ workspaceKey: targetKey })}
          />
        ) : (
          <WorkspacePaneSurface
            core={coreRuntime}
            actions={actionRuntime}
            session={sessionPresentation}
            paneEvents={paneEvents}
            composer={primaryChatComposer}
            renderDependencies={primaryChatRenderDependencies}
            resourceId={resourceId}
          />
        )}
      </section>

      <WorkspaceOverlayLayer
        refs={{
          deck: workspaceDeckRef, utilityDeck: workspaceUtilityDeckRef,
          settingsDeck: workspaceSettingsDeckRef, conversationDialog: workspaceConversationDialogRef,
          gitPushDialog: workspaceGitPushDialogRef, sourceControlDialog: workspaceSourceControlDialogRef,
          uploadDialog: workspaceUploadDialogRef, fileDialog: workspaceFileDialogRef,
          codeReviewDialog: workspaceCodeReviewDialogRef,
        }}
        deck={{ codeWorkspaceEnabled, commands, files, promptRecipes: WORKSPACE_PROMPT_RECIPES, onRunCommand: runCommand, onOpenFile: openQuickFile, onOpenSearchResult: openCodeSearchResult, onSelectPromptRecipe: selectPromptRecipe }}
        utilityDeck={{
          workspaceVault: {
            browserAvailable: workspacePreference.mode === "browser",
            checkpointAvailable: legacyCheckpointsAvailable,
            serverWorkspace: workspacePreference.mode === "server",
            hostedCheckpoints,
            checkpoints: checkpoints.filter((checkpoint) => {
              const currentKey = memoryWorkspaceKey(workspacePreference.mode, workspacePreference.connectionId, workspacePreference.workspaceRoot);
              return checkpointBelongsToWorkspace(checkpoint, currentKey, workspacePreference.mode);
            }),
            onCreate: createManualCheckpoint,
            onRestore: restoreCheckpoint,
            onRestoreHosted: restoreHosted,
            onExport: exportWorkspaceBundle,
            onImport: () => importInputRef.current?.click(),
          },
          livePreview: { document: preview.document, available: preview.available, onRequestStarter: requestPreviewStarter, serverWorkspace: workspacePreference.mode === "server" && serverWorkspace.connectionKind === "mounted", previewDiscovery, previewSessions, selectedPreviewId, previewBusy, previewError, devContainer, devContainerRuntime, onSelectPreview: setSelectedPreviewId, onStartPreview: (script) => void startPreviewProcess(script), onStopPreview: (id) => void stopPreviewProcess(id), onRefreshPreviews: refreshPreviewProcesses },
          runLedger: { threadLabel: threadId.slice(-8), agentMode, messageCount: messages.length, toolCount: toolParts.length, completedCount: completedTools, pendingCount: pendingApprovals, entries: runLedgerEntries, modelName, modelReady, onExport: exportSession },
        }}
        conversationDialog={{ presentationBusyId: threadPresentationBusyId, shareTargetForThread: conversationShareTargetFor, onRename: renameManagedSession, onTogglePin: toggleThreadPin, onArchive: archiveManagedSession, onDelete: removeManagedSession, onUndoDelete: undoDeleteThread, onImported: handleConversationImported }}
        settingsDeck={{
          canAdminister,
          status: {
            modelReady, modelName, modelUnavailableReason, deployment: deploymentPayload, identity,
            approvalMode: agentAccessMode, canExportSession: messages.length > 0, onExportSession: exportSession,
          },
          hub: { codeWorkspaceEnabled, density: interfaceDensity, editorSide, toolPolicy: userToolPolicy, maximumToolPolicy: userToolPolicyMaximum, onDensityChange: changeInterfaceDensity, onEditorSideChange: changeEditorSide, onToolPolicySave: saveUserToolPolicy },
          provider: { codeWorkspaceEnabled, value: providerPreference, initialStatus: statusPayload, onSave: saveProvider },
          workspace: { value: workspacePreference, serverAvailable: serverWorkspace.available, serverLabel: serverWorkspace.mountLabel, onSave: saveWorkspace },
          memory: { workspaceKey: memoryWorkspaceKey(workspacePreference.mode, workspacePreference.connectionId, workspacePreference.workspaceRoot), workspaceLabel: workspacePreference.mode === "server" ? serverWorkspace.label : "Browser workspace", initialPath: null, serverSelection: codeWorkspaceEnabled ? undefined : coreRuntime.chatServers.selection },
          onShowMemory: openMemoryPane,
          profile: { profile, activity, identity, authEnabled, onSave: saveProfile }, onShowMemoryGalaxy: workspaceSidebar.onOpenMemoryGalaxy, onOpenChatShares: openConversationShare,
          onShowWorkspaceVault: () => workspaceUtilityDeckRef.current?.openWorkspaceVault(), onUseWorkflowPrompt: handleWorkflowPrompt,
        }}
        artifactCitation={activeArtifactCitation ? { citation: activeArtifactCitation, onClose: () => setActiveArtifactCitation(null), canOpenFile: (path) => files.some((file) => file.path === path), onOpenFile: codeWorkspaceEnabled ? openArtifactCitationFile : undefined } : null}
        gitRemoteSettings={gitRemoteSettingsOpen ? { workspaceKey: memoryWorkspaceKey(workspacePreference.mode, workspacePreference.connectionId, workspacePreference.workspaceRoot), onClose: () => setGitRemoteSettingsOpen(false) } : null}
        gitPushDialog={{ onLoadRemotes: loadGitPushRemotes, onPreview: previewGitPush, onApply: applyGitPush, onManageRemotes: () => setGitRemoteSettingsOpen(true) }}
        sourceControlDialog={{ branches: (gitStatus?.branches ?? []).map((branch) => branch.name), currentBranch: gitStatus?.branch ?? serverWorkspace.gitBranch, mutationKey: gitMutationKey, mutationError: gitStatusError, onSaveBranch: saveBranch, onCreateWorktree: createManagedWorktree, onRemoveWorktree: removeManagedWorktree }}
        uploadDialog={{ targetLabel: workspacePreference.mode === "server" ? serverWorkspace.label : "Browser workspace", onApply: applyWorkspaceUpload }}
        fileDialog={{ onCreateFile: createWorkspaceFile, onCreateFolder: createWorkspaceFolder, onRename: renameWorkspaceEntry, onDelete: deleteWorkspaceEntry }}
        codeReviewDialog={{ onRejectAssistant: rejectAssistantCodeProposal, onApplyAssistant: applyAssistantCodeProposal, onApplyConflict: applyReviewConflict }}
        inputs={{ importInput: importInputRef, uploadFilesInput: uploadFilesInputRef, uploadFolderInput: uploadFolderInputRef, chatFilesInput: chatFilesInputRef, chatFolderInput: chatFolderInputRef, onImport: importWorkspaceBundle, onUpload: stageWorkspaceUpload, onChatAttachment: stageChatAttachments }}
        notice={notice}
      />
    </main>
  );
}
