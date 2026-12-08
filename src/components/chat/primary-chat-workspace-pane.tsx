"use client";

import {
  ArrowRight,
  ChevronDown,
  Copy,
  Code2,
  GitFork,
  History,
  LoaderCircle,
  Pencil,
  RefreshCw,
  RotateCcw,
  Server,
} from "lucide-react";
import { memo, type ComponentProps } from "react";
import { ChatHistoryWindowControls } from "@/components/chat/chat-history-window-controls";
import { ChatPartRenderer, type ChatToolPart } from "@/components/chat/chat-part-renderer";
import { FusionChatSurface } from "@/components/chat/fusion-chat-surface";
import { PrimaryChatComposer, PrimaryChatTopline } from "@/components/chat/primary-chat-chrome";
import {
  ToolExecutionCard,
  type ToolApprovalIntent,
} from "@/components/chat/tool-execution-card";
import type { AssistantCodeFileProposal } from "@/components/chat-message-content";
import { FusionGlyph } from "@/components/fusion-glyph";
import { ChatServerChip } from "@/components/workspace/workspace-server-controls";
import { WEB_CODE_WORKSPACE_NOTICE } from "@/lib/web-companion-copy";
import { recoveredApprovalCount } from "@/lib/suspended-approval";
import type { ArtifactCitationSegment } from "@/lib/chat-content";
import type { ChatMessage } from "@/lib/chat-ui-types";
import type { EditorFile } from "@/lib/editor-types";
import type { ToolExecutionRetryRequest } from "@/lib/tool-execution-receipt";

type ToplineProps = ComponentProps<typeof PrimaryChatTopline>;
type ComposerProps = ComponentProps<typeof PrimaryChatComposer>;
type SurfaceProps = Pick<ComponentProps<typeof FusionChatSurface>,
  "viewportRef" | "onViewportScroll" | "loadState" | "threadId" | "messages" |
  "status" | "executionRuntime" | "errorMessage" | "onDismissError" | "onReconnectError"
>;

interface ChatHistoryWindowProps {
  readonly hiddenMessageCount: number;
  readonly revealStep: number;
  readonly approvalSafetyExpansionCount: number;
  readonly onRevealEarlier: () => void;
  readonly onRevealAll: () => void;
}

interface ChatEmptyStateProps {
  readonly codeWorkspaceEnabled: boolean;
  readonly showUnavailableThread: boolean;
  readonly ideOpen: boolean;
  readonly onOpenIde: () => void;
  readonly onChooseWorkspace: () => void;
}

interface ChatMessageControls {
  readonly branchActionsDisabled: boolean;
  readonly branchBusyMessageId: string | null;
  readonly editingMessageId: string | null;
  readonly editingMessageText: string;
  readonly assistantCanRetry: (message: ChatMessage) => boolean;
  readonly onCopyMessage: (message: ChatMessage) => void;
  readonly onBeginMessageEdit: (message: ChatMessage) => void;
  readonly onRetryAssistant: (message: ChatMessage) => void;
  readonly onCreateBranch: (message: ChatMessage) => void;
  readonly onEditingMessageTextChange: (text: string) => void;
  readonly onCancelMessageEdit: () => void;
  readonly onSubmitMessageEdit: (message: ChatMessage) => void;
}

interface ChatToolControls {
  readonly codeWorkspaceEnabled: boolean;
  readonly showModelReasoning?: boolean;
  readonly canRunShell: boolean;
  readonly files: readonly EditorFile[];
  readonly threadId: string;
  readonly onRunShell: (command: string) => void;
  readonly onOpenMemoryCitation: (path: string) => void;
  readonly onOpenArtifactCitation: (citation: ArtifactCitationSegment) => void;
  readonly onProposeFileEdit: (proposal: AssistantCodeFileProposal) => void;
  readonly onApprovalIntent: (part: ChatToolPart, intent: ToolApprovalIntent) => void;
  readonly onRetryIntent: (request: ToolExecutionRetryRequest) => boolean;
}

export interface PrimaryChatWorkspacePaneProps {
  readonly active: boolean;
  readonly order: number;
  readonly size: number;
  readonly topline: ToplineProps;
  readonly surface: SurfaceProps;
  readonly displayName: string;
  readonly emptyState: ChatEmptyStateProps;
  readonly historyWindow: ChatHistoryWindowProps | null;
  readonly renderDependencies: readonly unknown[];
  readonly messageControls: ChatMessageControls;
  readonly toolControls: ChatToolControls;
  readonly jumpToLatest: boolean;
  readonly onJumpToLatest: () => void;
  readonly composer: ComposerProps;
}

function shallowRecordEqual(left: object | null, right: object | null) {
  if (left === right) return true;
  if (!left || !right) return false;
  const leftRecord = left as Readonly<Record<string, unknown>>;
  const rightRecord = right as Readonly<Record<string, unknown>>;
  const keys = Object.keys(leftRecord);
  if (keys.length !== Object.keys(rightRecord).length) return false;
  return keys.every((key) => Object.is(leftRecord[key], rightRecord[key]));
}

export function primaryChatWorkspacePaneEqual(
  previous: PrimaryChatWorkspacePaneProps,
  next: PrimaryChatWorkspacePaneProps,
) {
  return previous.active === next.active
    && previous.order === next.order
    && previous.size === next.size
    && previous.displayName === next.displayName
    && previous.renderDependencies === next.renderDependencies
    && previous.jumpToLatest === next.jumpToLatest
    && previous.onJumpToLatest === next.onJumpToLatest
    && shallowRecordEqual(previous.topline, next.topline)
    && shallowRecordEqual(previous.surface, next.surface)
    && shallowRecordEqual(previous.emptyState, next.emptyState)
    && shallowRecordEqual(previous.historyWindow, next.historyWindow)
    && shallowRecordEqual(previous.messageControls, next.messageControls)
    && shallowRecordEqual(previous.toolControls, next.toolControls)
    && shallowRecordEqual(previous.composer, next.composer);
}

function PrimaryChatEmptyState({
  codeWorkspaceEnabled,
  showUnavailableThread,
  ideOpen,
  onOpenIde,
  onChooseWorkspace,
}: ChatEmptyStateProps) {
  return (
    <div className="empty-chat">
      {showUnavailableThread && (
        <div className="session-empty-note">
          <History size={17} />
          <div>
            <strong>No saved messages for this account</strong>
            <span>This local chat shortcut points to a conversation that is not available to the current WorkOS identity. You can continue here or remove it from Chats.</span>
          </div>
        </div>
      )}
      {codeWorkspaceEnabled ? <>
        <h1>Start at the prompt.</h1>
        <p className="empty-copy">Ask about the current workspace, or open the editor to work directly in code.</p>
      </> : <>
        <h1>What would you like to work on?</h1>
        <p className="empty-copy">Ask a question. {WEB_CODE_WORKSPACE_NOTICE}</p>
      </>}
      {codeWorkspaceEnabled && !ideOpen && (
        <div className="ignition-panel">
          <button className="ignition-primary" onClick={onOpenIde}>
            <Code2 size={18} />
            <span><strong>Open code workspace</strong><small>Edit files beside the conversation</small></span>
            <ArrowRight size={16} />
          </button>
          <button className="ignition-secondary" onClick={onChooseWorkspace}><Server size={14} />Choose workspace</button>
        </div>
      )}
    </div>
  );
}

function PrimaryChatWorkspacePaneComponent({
  active,
  order,
  size,
  topline,
  surface,
  displayName,
  emptyState,
  historyWindow,
  renderDependencies,
  messageControls,
  toolControls,
  jumpToLatest,
  onJumpToLatest,
  composer,
}: PrimaryChatWorkspacePaneProps) {
  return (
    <section
      className={`chat-surface snap-pane ${active ? "mobile-pane-active" : ""}`}
      data-pane-kind="chat"
      style={{ order, flexBasis: `${size}%` }}
    >
      {topline.codeWorkspaceEnabled && <PrimaryChatTopline {...topline} />}
      <FusionChatSurface
        {...surface}
        className="message-list"
        ariaLabel="Primary Fusion conversation"
        userAvatar={displayName.slice(0, 1).toUpperCase()}
        assistantAvatar={<FusionGlyph size={22} />}
        emptyState={<PrimaryChatEmptyState {...emptyState} />}
        beforeTranscript={historyWindow ? <ChatHistoryWindowControls {...historyWindow} /> : null}
        afterTranscript={topline.server?.notices?.map(({ id, label }) => (
          <p key={id} className="chat-server-notice">Moved to {label}. Future messages use this server.</p>
        ))}
        renderDependencies={renderDependencies}
        renderActions={({ message }) => {
          const canRetryAssistant = messageControls.assistantCanRetry(message);
          return (
            <div className="message-actions" aria-label={`${message.role} message actions`}>
              <button type="button" onClick={() => messageControls.onCopyMessage(message)} title="Copy message" aria-label={`Copy ${message.role} message`}><Copy size={13} /></button>
              {message.role === "user" && (
                <button type="button" disabled={messageControls.branchActionsDisabled} onClick={() => messageControls.onBeginMessageEdit(message)} title="Edit and continue in a branch" aria-label="Edit message and continue in a branch"><Pencil size={13} /></button>
              )}
              {canRetryAssistant && (
                <button type="button" disabled={messageControls.branchActionsDisabled} onClick={() => messageControls.onRetryAssistant(message)} title="Try again in a branch" aria-label="Try assistant response again in a branch"><RotateCcw size={13} /></button>
              )}
              <button type="button" disabled={messageControls.branchActionsDisabled} onClick={() => messageControls.onCreateBranch(message)} title="Fork conversation from here" aria-label="Fork conversation from this message">
                {messageControls.branchBusyMessageId === message.id ? <LoaderCircle className="spin" size={13} /> : <GitFork size={13} />}
              </button>
            </div>
          );
        }}
        renderPrelude={({ message }) => {
          const restoredCount = recoveredApprovalCount(message);
          return (
            <>
              {messageControls.editingMessageId === message.id && message.role === "user" && (
                <form className="message-edit" onSubmit={(event) => { event.preventDefault(); messageControls.onSubmitMessageEdit(message); }}>
                  <label htmlFor={`edit-${message.id}`}>Edit prompt</label>
                  <textarea
                    id={`edit-${message.id}`}
                    autoFocus
                    value={messageControls.editingMessageText}
                    onChange={(event) => messageControls.onEditingMessageTextChange(event.target.value)}
                    onKeyDown={(event) => {
                      if (event.key === "Escape") {
                        event.preventDefault();
                        messageControls.onCancelMessageEdit();
                      }
                      if ((event.metaKey || event.ctrlKey) && event.key === "Enter") {
                        event.preventDefault();
                        messageControls.onSubmitMessageEdit(message);
                      }
                    }}
                  />
                  <div>
                    <span>The original chat stays unchanged.</span>
                    <button type="button" className="button-secondary" onClick={messageControls.onCancelMessageEdit}>Cancel</button>
                    <button type="submit" className="button-primary" disabled={messageControls.branchActionsDisabled}>
                      {messageControls.branchBusyMessageId === message.id ? <LoaderCircle className="spin" size={13} /> : <GitFork size={13} />}
                      Send as branch
                    </button>
                  </div>
                </form>
              )}
              {restoredCount > 0 && (
                <div className="approval-restored" role="status">
                  <RefreshCw size={14} />
                  <span><strong>Approval restored</strong><small>{restoredCount === 1 ? "This action" : `${restoredCount} actions`} survived the reconnect. Review it before continuing.</small></span>
                </div>
              )}
            </>
          );
        }}
        renderPart={(context) => (
          <ChatPartRenderer
            {...context}
            canRunShell={toolControls.canRunShell}
            showModelReasoning={toolControls.showModelReasoning}
            onRunShell={toolControls.onRunShell}
            onOpenMemoryCitation={toolControls.onOpenMemoryCitation}
            onOpenArtifactCitation={toolControls.onOpenArtifactCitation}
            onProposeFileEdit={toolControls.codeWorkspaceEnabled ? toolControls.onProposeFileEdit : undefined}
            renderTool={(part) => (
              <ToolExecutionCard
                key={part.toolCallId}
                part={part}
                codeWorkspaceEnabled={toolControls.codeWorkspaceEnabled}
                files={toolControls.files}
                threadId={toolControls.threadId}
                onApprovalIntent={(intent) => toolControls.onApprovalIntent(part, intent)}
                onRetryIntent={toolControls.onRetryIntent}
              />
            )}
          />
        )}
        jumpToLatest={{
          visible: jumpToLatest,
          onActivate: onJumpToLatest,
          icon: <ChevronDown size={14} />,
        }}
      />
      <PrimaryChatComposer {...composer} serverControl={!topline.codeWorkspaceEnabled && topline.server
        ? <ChatServerChip state={topline.server} canMove={Boolean(topline.canMoveServer)} />
        : null} />
    </section>
  );
}

export const PrimaryChatWorkspacePane = memo(PrimaryChatWorkspacePaneComponent, primaryChatWorkspacePaneEqual);
PrimaryChatWorkspacePane.displayName = "PrimaryChatWorkspacePane";
