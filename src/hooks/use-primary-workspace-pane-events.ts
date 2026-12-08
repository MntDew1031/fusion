"use client";

import type {
  Dispatch,
  FormEvent,
  KeyboardEvent,
  PointerEvent,
  RefObject,
  SetStateAction,
} from "react";
import type { ChatToolPart } from "@/components/chat/chat-part-renderer";
import type { ToolApprovalIntent } from "@/components/chat/tool-execution-card";
import type { PrimaryIdeWorkspacePaneProps } from "@/components/workspace/primary-ide-workspace-pane";
import type { WorkspaceDeckHostHandle } from "@/components/workspace/workspace-deck-host";
import type { WorkspaceGitPushDialogHostHandle } from "@/components/workspace/workspace-git-push-dialog-host";
import type { WorkspaceSettingsDeckHostHandle } from "@/components/workspace/workspace-settings-deck-host";
import type { WorkspaceSourceControlDialogHostHandle } from "@/components/workspace/workspace-source-control-dialog-host";
import type { WorkspaceUtilityDeckHostHandle } from "@/components/workspace/workspace-utility-deck-host";
import type { useChatBranchController } from "@/hooks/use-chat-branch-controller";
import type { useCodeApplyController } from "@/hooks/use-code-apply-controller";
import type { useFusionChatController } from "@/hooks/use-fusion-chat-controller";
import type { useSourceControlController } from "@/hooks/use-source-control-controller";
import type { useWorkspaceConversationActions } from "@/hooks/use-workspace-conversation-actions";
import type { useWorkspaceIdeActionsController } from "@/hooks/use-workspace-ide-actions-controller";
import type { useWorkspaceSourceActions } from "@/hooks/use-workspace-source-actions";
import type { useWorkspaceSourceDialogActions } from "@/hooks/use-workspace-source-dialog-actions";
import type { AgentAccessMode } from "@/lib/agent-access";
import type { ArtifactCitationSegment } from "@/lib/chat-content";
import type { ChatMessage } from "@/lib/chat-ui-types";
import type { EditorProblem } from "@/lib/editor-problems";
import type { GitChange } from "@/lib/git-status";
import type { ToolExecutionRetryRequest } from "@/lib/tool-execution-receipt";
import { setWorkspacePaneOpen, type WorkspaceLayout } from "@/lib/workspace-layout";
import { gitChangePaths } from "@/components/workspace/ide-workspace-utils";
import { useStableEvent } from "@/hooks/use-stable-event";

type IdeEditorProps = NonNullable<PrimaryIdeWorkspacePaneProps["editor"]>;
type IdeTerminalProps = NonNullable<PrimaryIdeWorkspacePaneProps["terminal"]>;
type SourceControl = ReturnType<typeof useSourceControlController>;
type SourceActions = ReturnType<typeof useWorkspaceSourceActions>;
type SourceDialogs = ReturnType<typeof useWorkspaceSourceDialogActions>;
type IdeActions = ReturnType<typeof useWorkspaceIdeActionsController>;
type ConversationActions = ReturnType<typeof useWorkspaceConversationActions>;
type BranchActions = ReturnType<typeof useChatBranchController>;
type CodeApplyActions = ReturnType<typeof useCodeApplyController>;
type ChatController = ReturnType<typeof useFusionChatController>;

interface PrimaryWorkspacePaneEventOptions {
  readonly refs: {
    readonly deck: RefObject<WorkspaceDeckHostHandle | null>;
    readonly utilityDeck: RefObject<WorkspaceUtilityDeckHostHandle | null>;
    readonly settingsDeck: RefObject<WorkspaceSettingsDeckHostHandle | null>;
    readonly sourceDialog: RefObject<WorkspaceSourceControlDialogHostHandle | null>;
    readonly gitPushDialog: RefObject<WorkspaceGitPushDialogHostHandle | null>;
    readonly approvedToolSelections: RefObject<Map<string, Map<string, string>>>;
    readonly chatFilesInput: RefObject<HTMLInputElement | null>;
    readonly chatFolderInput: RefObject<HTMLInputElement | null>;
  };
  readonly state: {
    readonly memoryWorkspaceKey: string;
    readonly setActiveView: (view: "chat" | "profile") => void;
    readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
    readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
    readonly setActiveMobilePane: (pane: "ide") => void;
    readonly setSourceControlOpen: Dispatch<SetStateAction<boolean>>;
    readonly setExplorerOpen: Dispatch<SetStateAction<boolean>>;
    readonly setChangesOpen: Dispatch<SetStateAction<boolean>>;
    readonly setProblemsOpen: Dispatch<SetStateAction<boolean>>;
    readonly setTerminalOpen: Dispatch<SetStateAction<boolean>>;
    readonly setContextExplorerOpen: Dispatch<SetStateAction<boolean>>;
    readonly setContextExplorerQuery: Dispatch<SetStateAction<string>>;
    readonly setGitStatusError: Dispatch<SetStateAction<string | null>>;
    readonly setGitCommitMessage: Dispatch<SetStateAction<string>>;
    readonly setGitRemoteSettingsOpen: Dispatch<SetStateAction<boolean>>;
    readonly setActiveArtifactCitation: Dispatch<SetStateAction<ArtifactCitationSegment | null>>;
    readonly setEditingMessageText: Dispatch<SetStateAction<string>>;
    readonly setAgentAccessMode: (mode: AgentAccessMode) => void;
  };
  readonly ide: {
    readonly openSourceControl: () => void;
    readonly openProblemsPanel: () => void;
    readonly openSystemPulse: () => void;
    readonly editorMount: IdeEditorProps["onMount"];
    readonly editorChange: IdeEditorProps["onChange"];
    readonly openFile: IdeActions["openFile"];
    readonly closeFile: IdeActions["closeFile"];
    readonly openSymbolOutline: () => void | Promise<void>;
    readonly formatActiveDocument: () => void | Promise<void>;
    readonly saveActiveFile: () => void | Promise<void>;
    readonly openProblem: (problem: EditorProblem) => void;
    readonly toggleDirectTerminal: () => void;
    readonly startTerminalResize: IdeTerminalProps["onResizePointerDown"];
    readonly resizeTerminalByKeyboard: IdeTerminalProps["onResizeKeyDown"];
    readonly toggleTerminalExpansion: () => void;
    readonly selectTerminalTab: (id: string) => void;
    readonly closeTerminalTab: (id: string) => void;
    readonly addTerminalTab: () => void;
    readonly toggleTerminalHistory: () => void;
    readonly clearTerminalOutput: () => void;
    readonly reconnectTerminal: () => void;
    readonly clearTerminalHistory: () => void;
    readonly chooseTerminalHistory: (command: string, index: number) => void;
    readonly changeTerminalCommand: (command: string) => void;
    readonly navigateTerminalHistory: (event: KeyboardEvent<HTMLInputElement>) => void;
    readonly interruptTerminalCommand: () => void;
    readonly submitTerminalCommand: (event: FormEvent<HTMLFormElement>) => void;
    readonly refreshServerWorkspace: () => void | Promise<void>;
    readonly beginRename: () => void;
    readonly beginDelete: () => void;
    readonly createFolder: () => void;
    readonly createFile: () => void;
    readonly toggleFolder: (path: string) => void;
    readonly refreshSourceControl: () => void | Promise<void>;
    readonly runGitMutation: SourceControl["runMutation"];
    readonly openBranchPicker: SourceDialogs["openBranchPicker"];
    readonly returnToBaseWorkspace: SourceActions["returnToBaseWorkspace"];
    readonly openManagedWorktree: SourceActions["openManagedWorktree"];
    readonly openWorktreeDialog: SourceDialogs["openWorktreeDialog"];
    readonly openGitDiff: SourceControl["openDiff"];
  };
  readonly chat: {
    readonly chooseChatLayout: () => void;
    readonly openConversationShare: () => void;
    readonly submit: (event: FormEvent<HTMLFormElement>) => void;
    readonly copyMessage: ConversationActions["copyMessage"];
    readonly beginMessageEdit: BranchActions["beginMessageEdit"];
    readonly retryAssistantMessage: BranchActions["retryAssistantMessage"];
    readonly createChatBranch: BranchActions["createChatBranch"];
    readonly cancelMessageEdit: BranchActions["cancelMessageEdit"];
    readonly submitMessageEdit: BranchActions["submitMessageEdit"];
    readonly executeTerminalCommand: (command: string) => void | Promise<void>;
    readonly stageAssistantCodeApply: CodeApplyActions["stageAssistantCodeApply"];
    readonly addToolApprovalResponse: ChatController["addToolApprovalResponse"];
    readonly submitMessage: ChatController["submitMessage"];
    readonly pinChatToLatest: () => void;
    readonly selectAvailableModel: (modelId: string) => void;
    readonly stop: () => void | Promise<void>;
    readonly showNotice: (message: string) => void;
  };
}

export function usePrimaryWorkspacePaneEvents({
  refs,
  state,
  ide,
  chat,
}: PrimaryWorkspacePaneEventOptions) {
  const openIde = useStableEvent(() => {
    state.setIdeOpen(true);
    state.setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    state.setActiveMobilePane("ide");
  });
  const openIdeInChat = useStableEvent(() => {
    state.setActiveView("chat");
    openIde();
  });

  const primaryIde = {
    openExplorer: useStableEvent(() => {
      state.setSourceControlOpen(false);
      state.setExplorerOpen(true);
    }),
    openSearch: useStableEvent(() => refs.deck.current?.openCodeSearch()),
    openSourceControl: useStableEvent(ide.openSourceControl),
    openProblems: useStableEvent(ide.openProblemsPanel),
    toggleChanges: useStableEvent(() => state.setChangesOpen((open) => !open)),
    closeChanges: useStableEvent(() => state.setChangesOpen(false)),
    openChangedFile: useStableEvent((path: string) => {
      ide.openFile(path);
      state.setChangesOpen(false);
    }),
    openLivePreview: useStableEvent(() => refs.utilityDeck.current?.openLivePreview()),
    openSystemPulse: useStableEvent(ide.openSystemPulse),
    openProfile: useStableEvent(() => state.setActiveView("profile")),
    openProviders: useStableEvent(() => refs.settingsDeck.current?.openProvider()),
    mountEditor: useStableEvent(ide.editorMount),
    changeEditorContent: useStableEvent(ide.editorChange),
    openEditorFile: useStableEvent(ide.openFile),
    closeEditorFile: useStableEvent(ide.closeFile),
    openSymbols: useStableEvent(() => void ide.openSymbolOutline()),
    formatDocument: useStableEvent(() => void ide.formatActiveDocument()),
    saveFile: useStableEvent(() => void ide.saveActiveFile()),
    closeProblems: useStableEvent(() => state.setProblemsOpen(false)),
    openProblem: useStableEvent(ide.openProblem),
    toggleTerminal: useStableEvent(ide.toggleDirectTerminal),
    resizeTerminal: useStableEvent((event: PointerEvent<HTMLButtonElement>) => ide.startTerminalResize(event)),
    resizeTerminalWithKeyboard: useStableEvent((event: KeyboardEvent<HTMLButtonElement>) => ide.resizeTerminalByKeyboard(event)),
    expandTerminal: useStableEvent(ide.toggleTerminalExpansion),
    selectTerminalTab: useStableEvent(ide.selectTerminalTab),
    closeTerminalTab: useStableEvent(ide.closeTerminalTab),
    addTerminalTab: useStableEvent(ide.addTerminalTab),
    toggleTerminalHistory: useStableEvent(ide.toggleTerminalHistory),
    clearTerminalOutput: useStableEvent(ide.clearTerminalOutput),
    closeTerminal: useStableEvent(() => state.setTerminalOpen(false)),
    reconnectTerminal: useStableEvent(ide.reconnectTerminal),
    clearTerminalHistory: useStableEvent(ide.clearTerminalHistory),
    chooseTerminalHistory: useStableEvent(ide.chooseTerminalHistory),
    changeTerminalCommand: useStableEvent(ide.changeTerminalCommand),
    navigateTerminalHistory: useStableEvent(ide.navigateTerminalHistory),
    interruptTerminal: useStableEvent(ide.interruptTerminalCommand),
    submitTerminal: useStableEvent(ide.submitTerminalCommand),
    closeExplorer: useStableEvent(() => state.setExplorerOpen(false)),
    openWorkspaceVault: useStableEvent(() => refs.utilityDeck.current?.openWorkspaceVault()),
    refreshServerWorkspace: useStableEvent(() => void ide.refreshServerWorkspace()),
    renameWorkspacePath: useStableEvent(ide.beginRename),
    deleteWorkspacePath: useStableEvent(ide.beginDelete),
    createWorkspaceFolder: useStableEvent(ide.createFolder),
    createWorkspaceFile: useStableEvent(ide.createFile),
    toggleExplorerFolder: useStableEvent(ide.toggleFolder),
    openExplorerFile: useStableEvent(ide.openFile),
    openExplorerOutline: useStableEvent(() => void ide.openSymbolOutline()),
    refreshSourceControl: useStableEvent(() => void ide.refreshSourceControl()),
    closeSourceControl: useStableEvent(() => state.setSourceControlOpen(false)),
    switchSourceBranch: useStableEvent((name: string) => void ide.runGitMutation({ action: "switch-branch", name }, `branch:${name}`)),
    createSourceBranch: useStableEvent(ide.openBranchPicker),
    returnSourceBase: useStableEvent(() => void ide.returnToBaseWorkspace()),
    openSourceWorktree: useStableEvent((name: string, branch?: string | null) => void ide.openManagedWorktree(name, branch ?? null)),
    removeSourceWorktree: useStableEvent((name: string) => {
      state.setGitStatusError(null);
      refs.sourceDialog.current?.openRemoveWorktree(name);
    }),
    createSourceWorktree: useStableEvent(ide.openWorktreeDialog),
    commitSourceChanges: useStableEvent((message: string) => void ide.runGitMutation({ action: "commit", message }, "commit")),
    changeSourceCommitMessage: useStableEvent(state.setGitCommitMessage),
    openSourceDiff: useStableEvent((change: GitChange, scope: "working" | "staged") => void ide.openGitDiff(change, scope)),
    openSourceFile: useStableEvent(ide.openFile),
    resolveSourceChange: useStableEvent((change: GitChange) => void ide.runGitMutation({ action: "stage", paths: gitChangePaths(change) }, `resolve:${change.path}`)),
    stageSourceChange: useStableEvent((change: GitChange) => void ide.runGitMutation({ action: "stage", paths: gitChangePaths(change) }, `stage:${change.path}`)),
    unstageSourceChange: useStableEvent((change: GitChange) => void ide.runGitMutation({ action: "unstage", paths: gitChangePaths(change) }, `unstage:${change.path}`)),
    openSourceRemoteSettings: useStableEvent(() => state.setGitRemoteSettingsOpen(true)),
    openSourcePush: useStableEvent(() => refs.gitPushDialog.current?.open()),
  };

  const primaryChat = {
    openWorkspaceSettings: useStableEvent(() => refs.settingsDeck.current?.openWorkspace()),
    focusChat: useStableEvent(chat.chooseChatLayout),
    shareChat: useStableEvent(chat.openConversationShare),
    submit: useStableEvent(chat.submit),
    openIde: openIdeInChat,
    chooseWorkspace: useStableEvent(() => refs.settingsDeck.current?.openWorkspace()),
    copyMessage: useStableEvent(chat.copyMessage),
    beginMessageEdit: useStableEvent(chat.beginMessageEdit),
    retryAssistantMessage: useStableEvent(chat.retryAssistantMessage),
    branchMessage: useStableEvent((message: ChatMessage) => void chat.createChatBranch(message, "through")),
    changeEditingMessage: useStableEvent(state.setEditingMessageText),
    cancelMessageEdit: useStableEvent(chat.cancelMessageEdit),
    submitMessageEdit: useStableEvent(chat.submitMessageEdit),
    runShell: useStableEvent((command: string) => {
      openIdeInChat();
      state.setTerminalOpen(true);
      void chat.executeTerminalCommand(command);
    }),
    openMemoryCitation: useStableEvent((path: string) => {
      const citedWorkspace = /^workspaces\/([^/]+)\//.exec(path)?.[1];
      refs.settingsDeck.current?.openMemory({
        workspaceKey: citedWorkspace ?? state.memoryWorkspaceKey,
        initialPath: path,
      });
    }),
    openArtifactCitation: useStableEvent(state.setActiveArtifactCitation),
    proposeFileEdit: useStableEvent(chat.stageAssistantCodeApply),
    approveTool: useStableEvent((part: ChatToolPart, intent: ToolApprovalIntent) => {
      if (intent.approved && intent.selections) refs.approvedToolSelections.current.set(
        part.toolCallId,
        new Map(intent.selections.map((selection) => [selection.path, selection.content])),
      );
      else refs.approvedToolSelections.current.delete(part.toolCallId);
      void chat.addToolApprovalResponse({ id: intent.approvalId, approved: intent.approved });
    }),
    retryTool: useStableEvent((request: ToolExecutionRetryRequest) => chat.submitMessage({ text: request.prompt })),
    jumpToLatest: useStableEvent(chat.pinChatToLatest),
    openContextFile: useStableEvent((path: string) => {
      ide.openFile(path);
      openIdeInChat();
      state.setContextExplorerOpen(false);
    }),
    openFullIde: useStableEvent(() => {
      state.setContextExplorerOpen(false);
      openIde();
      state.setExplorerOpen(true);
    }),
    openWorkspaceFromExplorer: useStableEvent(() => {
      state.setContextExplorerOpen(false);
      refs.settingsDeck.current?.openWorkspace();
    }),
    closeContextExplorer: useStableEvent(() => state.setContextExplorerOpen(false)),
    toggleContextExplorer: useStableEvent(() => {
      state.setContextExplorerQuery("");
      state.setContextExplorerOpen((open) => !open);
    }),
    openMemory: useStableEvent(() => refs.settingsDeck.current?.openMemory()),
    openActiveFile: openIdeInChat,
    inspectSelection: openIde,
    browseFiles: useStableEvent(() => refs.chatFilesInput.current?.click()),
    browseFolder: useStableEvent(() => refs.chatFolderInput.current?.click()),
    openPromptReactor: useStableEvent(() => refs.deck.current?.openPromptReactor()),
    openCommandDeck: useStableEvent(() => refs.deck.current?.openCommands()),
    changeAgentAccess: useStableEvent((mode: AgentAccessMode) => {
      state.setAgentAccessMode(mode);
      chat.showNotice(`${mode === "ask" ? "Ask for Approval" : mode === "approve-edits" ? "Approve for Me" : "Full Access"} enabled for this browser session.`);
    }),
    changeModel: useStableEvent(chat.selectAvailableModel),
    manageModels: useStableEvent(() => refs.settingsDeck.current?.openProvider()),
    stop: useStableEvent(() => void chat.stop()),
  };

  return { primaryIde, primaryChat } as const;
}
