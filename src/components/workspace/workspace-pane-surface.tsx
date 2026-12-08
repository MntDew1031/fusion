"use client";

import { PrimaryChatWorkspacePane } from "@/components/chat/primary-chat-workspace-pane";
import { PrimaryIdeWorkspacePane } from "@/components/workspace/primary-ide-workspace-pane";
import {
  AuxiliaryChatWorkspacePane,
  AuxiliaryEditorWorkspacePane,
  BrowserWorkspacePane,
} from "@/components/workspace/workspace-pane-boundaries";
import type { usePrimaryChatComposerPresentation } from "@/hooks/use-primary-chat-composer-presentation";
import type { usePrimaryWorkspacePaneEvents } from "@/hooks/use-primary-workspace-pane-events";
import type { useWorkspaceActionRuntime } from "@/hooks/use-workspace-action-runtime";
import type { useWorkspaceCoreRuntime } from "@/hooks/use-workspace-core-runtime";
import type { useWorkspaceSessionPresentation } from "@/hooks/use-workspace-session-presentation";
import { friendlyChatError } from "@/lib/chat-error-copy";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";

interface WorkspacePaneSurfaceProps {
  core: ReturnType<typeof useWorkspaceCoreRuntime>;
  actions: ReturnType<typeof useWorkspaceActionRuntime>;
  session: ReturnType<typeof useWorkspaceSessionPresentation>;
  paneEvents: ReturnType<typeof usePrimaryWorkspacePaneEvents>;
  composer: ReturnType<typeof usePrimaryChatComposerPresentation>;
  renderDependencies: readonly unknown[];
  resourceId: string;
}

export function WorkspacePaneSurface({
  core,
  actions,
  session,
  paneEvents,
  composer,
  renderDependencies,
  resourceId,
}: WorkspacePaneSurfaceProps) {
  const {
    codeWorkspaceEnabled,
    activeFile, activeMobilePane, branchName, browserOpen, changedFiles, changesOpen,
    chatOpen, cursor, error, executionRuntime, expandedFolders, explorerOpen,
    explorerRows, files, handleChatScroll, hasActiveFile, hasGitRepository,
    hiddenMessageCount, historyRevealStep, ideOpen, interfaceDensity,
    isChatNearBottom, messageListRef, messages, openFiles, problems, problemsOpen,
    profile, revealAllHistory, revealEarlierHistory, secondaryThreadId,
    secondaryTransport, selectedTreeEntry, serverWorkspace, setSecondaryThreadId,
    sourceControlOpen, startBoundaryResize, status, terminalCommand,
    terminalCommandHistory, terminalConnectionError, terminalConnectionState,
    terminalCwd, terminalEntries, terminalExpanded, terminalHeight,
    terminalHistoryOpen, terminalOpen, terminalOutputRef, terminalRunning,
    terminalTabs, activeTerminalTabId, threadHistory, threadId, threadLoadState,
    visibleMessages, visiblePanes, workspacePreference,
    layout: workspaceLayout,
    resizeBoundaryWithKeyboard,
    approvalSafetyExpansionCount,
    clearError, resumeStream,
  } = core;
  const {
    closeBrowserPane, closeGitDiff, closeSecondaryChatPane, closeSecondaryEditorPane,
    createFile, exportSession, gitCommitMessage, gitDiff, gitDiffLoading,
    gitMutationKey, gitStatus, gitStatusError, gitStatusState, problemCounts,
    saveWorkspaceFile, toggleChatFromBrowser, updateWorkspaceFile,
  } = actions;
  const {
    activeThread, assistantCanRetry, branchActionsDisabled, branchBusyMessageId, editingMessageId,
    editingMessageText,
  } = session;
  const { primaryChat, primaryIde } = paneEvents;

  return (
    <div className={`workspace-surface snap-workspace pane-count-${visiblePanes.length}`}>
      {browserOpen && (
        <BrowserWorkspacePane
          active={activeMobilePane === "browser"}
          codeWorkspaceEnabled={codeWorkspaceEnabled}
          order={workspaceLayout.order.indexOf("browser")}
          size={workspaceLayout.sizes.browser}
          threadId={threadId}
          workspaceKey={!codeWorkspaceEnabled && core.chatServers.browserServerId
            ? core.chatServers.browserServerId
            : memoryWorkspaceKey(workspacePreference.mode, workspacePreference.connectionId, workspacePreference.workspaceRoot)}
          onClose={closeBrowserPane}
          onToggleSplit={toggleChatFromBrowser}
          splitView={chatOpen}
        />
      )}
      {ideOpen && (
        <PrimaryIdeWorkspacePane
          active={activeMobilePane === "ide"}
          order={workspaceLayout.order.indexOf("ide")}
          size={workspaceLayout.sizes.ide}
          compact={visiblePanes.length >= 3}
          explorerOpen={explorerOpen}
          sourceControlOpen={sourceControlOpen}
          activityBar={{
            explorerActive: explorerOpen && !sourceControlOpen, sourceControlOpen, hasGitRepository,
            gitChangeCount: gitStatus?.changes.length ?? 0, problemsOpen, problemCount: problemCounts.total,
            changedFileCount: changedFiles, onOpenExplorer: primaryIde.openExplorer, onOpenSearch: primaryIde.openSearch,
            onOpenSourceControl: primaryIde.openSourceControl, onOpenProblems: primaryIde.openProblems,
            onToggleChanges: primaryIde.toggleChanges, onOpenLivePreview: primaryIde.openLivePreview,
            onOpenSystemPulse: primaryIde.openSystemPulse, onOpenProfile: primaryIde.openProfile,
            onOpenProviders: primaryIde.openProviders,
          }}
          sourceControl={{
            status: gitStatus, state: gitStatusState, error: gitStatusError,
            fallbackBranch: serverWorkspace.gitBranch ?? "Repository", workspaceRoot: serverWorkspace.workspaceRoot,
            mutationKey: gitMutationKey, terminalRunning, diffLoading: gitDiffLoading, commitMessage: gitCommitMessage,
            onCommitMessageChange: primaryIde.changeSourceCommitMessage, onRefresh: primaryIde.refreshSourceControl,
            onClose: primaryIde.closeSourceControl, onSwitchBranch: primaryIde.switchSourceBranch,
            onCreateBranch: primaryIde.createSourceBranch, onReturnBase: primaryIde.returnSourceBase,
            onOpenWorktree: primaryIde.openSourceWorktree, onRemoveWorktree: primaryIde.removeSourceWorktree,
            onCreateWorktree: primaryIde.createSourceWorktree, onCommit: primaryIde.commitSourceChanges,
            onOpenDiff: primaryIde.openSourceDiff, onOpenFile: primaryIde.openSourceFile,
            onResolve: primaryIde.resolveSourceChange, onStage: primaryIde.stageSourceChange,
            onUnstage: primaryIde.unstageSourceChange, onOpenRemoteSettings: primaryIde.openSourceRemoteSettings,
            onOpenPush: primaryIde.openSourcePush,
          }}
          explorer={{
            workspaceLabel: workspacePreference.mode === "server" ? serverWorkspace.label : "Fusion",
            serverWorkspace: workspacePreference.mode === "server", rows: explorerRows, files,
            expandedFolders, selected: selectedTreeEntry, activePath: hasActiveFile ? activeFile.path : null,
            onClose: primaryIde.closeExplorer, onOpenVault: primaryIde.openWorkspaceVault,
            onRefresh: primaryIde.refreshServerWorkspace, onRename: primaryIde.renameWorkspacePath,
            onDelete: primaryIde.deleteWorkspacePath,
            onCreateFolder: primaryIde.createWorkspaceFolder, onCreateFile: primaryIde.createWorkspaceFile,
            onToggleFolder: primaryIde.toggleExplorerFolder, onOpenFile: primaryIde.openExplorerFile,
            onOpenOutline: primaryIde.openExplorerOutline,
          }}
          editorHeader={{
            files: openFiles, activePath: hasActiveFile ? activeFile.path : null,
            workspaceLabel: workspacePreference.mode === "server" ? serverWorkspace.label : "fusion",
            onOpenFile: primaryIde.openEditorFile, onCloseFile: primaryIde.closeEditorFile,
            onOpenSymbols: primaryIde.openSymbols, onFormatDocument: primaryIde.formatDocument,
            onSaveFile: primaryIde.saveFile,
          }}
          editor={hasActiveFile ? {
            file: activeFile, density: interfaceDensity, onMount: primaryIde.mountEditor,
            onChange: primaryIde.changeEditorContent,
          } : null}
          editorFile={hasActiveFile ? activeFile : null}
          onCreateFile={createFile}
          problems={problemsOpen ? {
            problems, counts: problemCounts, onClose: primaryIde.closeProblems, onOpenProblem: primaryIde.openProblem,
          } : null}
          terminal={terminalOpen && workspacePreference.mode === "server" ? {
            height: terminalHeight, expanded: terminalExpanded, tabs: terminalTabs,
            activeTabId: activeTerminalTabId, running: terminalRunning, connectionState: terminalConnectionState,
            connectionError: terminalConnectionError, historyOpen: terminalHistoryOpen,
            history: terminalCommandHistory, entries: terminalEntries, command: terminalCommand,
            cwd: terminalCwd, workspaceLabel: serverWorkspace.label, outputRef: terminalOutputRef,
            onResizePointerDown: primaryIde.resizeTerminal, onResizeKeyDown: primaryIde.resizeTerminalWithKeyboard,
            onToggleExpansion: primaryIde.expandTerminal, onSelectTab: primaryIde.selectTerminalTab,
            onCloseTab: primaryIde.closeTerminalTab, onAddTab: primaryIde.addTerminalTab,
            onToggleHistory: primaryIde.toggleTerminalHistory, onClearOutput: primaryIde.clearTerminalOutput,
            onClose: primaryIde.closeTerminal, onReconnect: primaryIde.reconnectTerminal,
            onClearHistory: primaryIde.clearTerminalHistory, onChooseHistory: primaryIde.chooseTerminalHistory,
            onCommandChange: primaryIde.changeTerminalCommand, onCommandKeyDown: primaryIde.navigateTerminalHistory,
            onInterrupt: primaryIde.interruptTerminal, onSubmit: primaryIde.submitTerminal,
          } : null}
          changes={changesOpen ? {
            files, changedFileCount: changedFiles, onClose: primaryIde.closeChanges,
            onOpenFile: primaryIde.openChangedFile, onExportSession: exportSession,
          } : null}
          gitDiff={gitDiff ? { payload: gitDiff, onClose: closeGitDiff } : null}
          statusBar={{
            hasGitRepository, branchLabel: gitStatus?.branch ?? serverWorkspace.gitBranch ?? branchName,
            gitChangeCount: gitStatus?.changes.length ?? 0,
            persistenceLabel: workspacePreference.mode === "server" ? "explicit save" : "browser autosave",
            problemCounts, serverWorkspace: workspacePreference.mode === "server", hasActiveFile,
            cursor, language: activeFile.language, onOpenSourceControl: primaryIde.openSourceControl,
            onOpenProblems: primaryIde.openProblems, onToggleTerminal: primaryIde.toggleTerminal,
          }}
        />
      )}

      {workspaceLayout.open["ide-secondary"] && (
        <AuxiliaryEditorWorkspacePane
          active={activeMobilePane === "ide-secondary"}
          order={workspaceLayout.order.indexOf("ide-secondary")}
          size={workspaceLayout.sizes["ide-secondary"]}
          files={files}
          workspaceLabel={workspacePreference.mode === "server" ? serverWorkspace.label : "Browser workspace"}
          density={interfaceDensity}
          onChange={updateWorkspaceFile}
          onSave={saveWorkspaceFile}
          onClose={closeSecondaryEditorPane}
        />
      )}

      {workspaceLayout.open["chat-secondary"] && (
        <AuxiliaryChatWorkspacePane
          codeWorkspaceEnabled={codeWorkspaceEnabled}
          active={activeMobilePane === "chat-secondary"}
          order={workspaceLayout.order.indexOf("chat-secondary")}
          size={workspaceLayout.sizes["chat-secondary"]}
          threadId={secondaryThreadId}
          threads={threadHistory}
          transport={secondaryTransport}
          resourceId={resourceId}
          files={files}
          displayName={profile.displayName}
          onThreadChange={setSecondaryThreadId}
          onClose={closeSecondaryChatPane}
        />
      )}

      {visiblePanes.slice(0, -1).map((pane, boundaryIndex) => {
        const boundary = visiblePanes.slice(0, boundaryIndex + 1).reduce((sum, kind) => sum + workspaceLayout.sizes[kind], 0);
        return <button key={`${pane}-separator`} className="workspace-resizer snap-resizer" data-boundary-index={boundaryIndex} style={{ left: `${boundary}%` }} onPointerDown={startBoundaryResize(boundaryIndex)} onKeyDown={resizeBoundaryWithKeyboard(boundaryIndex)} role="separator" aria-orientation="vertical" aria-valuemin={18} aria-valuemax={82} aria-valuenow={Math.round(boundary)} aria-label={`Resize ${visiblePanes[boundaryIndex]} and ${visiblePanes[boundaryIndex + 1]} panes`} title="Drag to resize. Arrow keys resize; Enter balances panes."><span /></button>;
      })}

      {chatOpen && (
        <PrimaryChatWorkspacePane
          active={activeMobilePane === "chat"}
          order={workspaceLayout.order.indexOf("chat")}
          size={workspaceLayout.sizes.chat}
          topline={{
            codeWorkspaceEnabled,
            workspaceLabel: workspacePreference.mode === "server" ? serverWorkspace.label : "Fusion",
            runtimeLabel: workspacePreference.mode === "server" ? "Server" : "Browser",
            gitBranch: hasGitRepository ? serverWorkspace.gitBranch ?? branchName : null,
            canShare: messages.length > 0, canFocusChat: ideOpen || browserOpen,
            server: !codeWorkspaceEnabled || core.chatServers.assignmentLabel ? core.chatServers : undefined,
            canMoveServer: !codeWorkspaceEnabled && (status === "ready" || status === "error"),
            onOpenWorkspaceSettings: primaryChat.openWorkspaceSettings,
            onOpenBranchPicker: primaryIde.createSourceBranch, onShare: primaryChat.shareChat,
            onFocusChat: primaryChat.focusChat,
          }}
          surface={{
            viewportRef: messageListRef, onViewportScroll: handleChatScroll,
            loadState: threadLoadState, threadId, messages: visibleMessages, status,
            executionRuntime, errorMessage: error ? friendlyChatError(error.message) : null,
            onReconnectError: () => void resumeStream(),
            onDismissError: clearError,
          }}
          displayName={profile.displayName}
          emptyState={{
            codeWorkspaceEnabled,
            showUnavailableThread: threadLoadState === "empty" && Boolean(activeThread)
              && activeThread?.title !== "Untitled session" && activeThread?.title !== "Fusion session",
            ideOpen, onOpenIde: primaryChat.openIde, onChooseWorkspace: primaryChat.chooseWorkspace,
          }}
          historyWindow={hiddenMessageCount > 0 ? {
            hiddenMessageCount, revealStep: historyRevealStep, approvalSafetyExpansionCount,
            onRevealEarlier: revealEarlierHistory, onRevealAll: revealAllHistory,
          } : null}
          renderDependencies={renderDependencies}
          messageControls={{
            branchActionsDisabled, branchBusyMessageId, editingMessageId, editingMessageText,
            assistantCanRetry, onCopyMessage: primaryChat.copyMessage,
            onBeginMessageEdit: primaryChat.beginMessageEdit,
            onRetryAssistant: primaryChat.retryAssistantMessage, onCreateBranch: primaryChat.branchMessage,
            onEditingMessageTextChange: primaryChat.changeEditingMessage,
            onCancelMessageEdit: primaryChat.cancelMessageEdit, onSubmitMessageEdit: primaryChat.submitMessageEdit,
          }}
          toolControls={{
            codeWorkspaceEnabled, canRunShell: codeWorkspaceEnabled && workspacePreference.mode === "server", files, threadId,
            showModelReasoning: composer.inputShell.showModelReasoning,
            onRunShell: primaryChat.runShell, onOpenMemoryCitation: primaryChat.openMemoryCitation,
            onOpenArtifactCitation: primaryChat.openArtifactCitation,
            onProposeFileEdit: primaryChat.proposeFileEdit, onApprovalIntent: primaryChat.approveTool,
            onRetryIntent: primaryChat.retryTool,
          }}
          jumpToLatest={!isChatNearBottom && messages.length > 0}
          onJumpToLatest={primaryChat.jumpToLatest}
          composer={core.chatServers.assignmentLabel ? { ...composer, inputShell: { ...composer.inputShell, sendBlocked: true } } : composer}
        />
      )}
    </div>
  );
}
