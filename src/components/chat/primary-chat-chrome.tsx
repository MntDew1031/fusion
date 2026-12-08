"use client";

import { useComposerViewport } from "@/hooks/use-composer-viewport";
import {
  Ellipsis,
  Folder,
  GitBranch,
  Monitor,
  PanelRightClose,
  Share2,
} from "lucide-react";
import {
  memo,
  type ComponentProps,
  type FormEventHandler,
  type ReactNode,
} from "react";
import {
  ComposerContextBar,
  ComposerContextInspector,
  ComposerStatusBar,
} from "@/components/chat/composer-controls";
import { ComposerInputShell, type ComposerInputShellProps } from "@/components/chat/composer-input-shell";
import { WorkspaceContextExplorer } from "@/components/workspace/workspace-context-explorer";
import { ChatServerChip } from "@/components/workspace/workspace-server-controls";

interface PrimaryChatActionsProps {
  canShare: boolean;
  canFocusChat: boolean;
  onShare: () => void;
  onFocusChat: () => void;
}

export interface PrimaryChatToplineProps extends PrimaryChatActionsProps {
  readonly codeWorkspaceEnabled: boolean;
  readonly workspaceLabel: string;
  readonly runtimeLabel: string;
  readonly gitBranch: string | null;
  readonly server?: ComponentProps<typeof ChatServerChip>["state"];
  readonly canMoveServer?: boolean;
  readonly onOpenWorkspaceSettings: () => void;
  readonly onOpenBranchPicker: () => void;
}

export function PrimaryChatActions({ canShare, canFocusChat, onShare, onFocusChat, companion }: PrimaryChatActionsProps & { companion?: boolean }) {
  return (
    <div className="chat-topline-actions">
      {canShare && (
        <button className="pane-control" onClick={onShare} title="Share or export conversation" aria-label="Share or export conversation">
          {companion ? <Ellipsis size={18} /> : <Share2 size={15} />}
        </button>
      )}
      {canFocusChat && (
        <button className="pane-control" onClick={onFocusChat} title="Use full chat" aria-label="Use full chat">
          <PanelRightClose size={15} />
        </button>
      )}
    </div>
  );
}

function PrimaryChatToplineComponent({
  codeWorkspaceEnabled,
  workspaceLabel,
  runtimeLabel,
  gitBranch,
  server,
  canMoveServer,
  onOpenWorkspaceSettings,
  onOpenBranchPicker,
  canShare,
  canFocusChat,
  onShare,
  onFocusChat,
}: PrimaryChatToplineProps) {
  return (
    <div className="chat-topline">
      {server && <ChatServerChip state={server} canMove={Boolean(canMoveServer)} />}
      {codeWorkspaceEnabled && <div className="chat-project" aria-label="Active workspace context">
        <button onClick={onOpenWorkspaceSettings} title="Choose workspace">
          <Folder size={13} /><span>{workspaceLabel}</span>
        </button>
        <button onClick={onOpenWorkspaceSettings} title="Configure workspace runtime">
          <Monitor size={13} /><span>{runtimeLabel}</span>
        </button>
        {gitBranch && (
          <button onClick={onOpenBranchPicker} title="Change branch">
            <GitBranch size={13} /><span>{gitBranch}</span>
          </button>
        )}
      </div>}
      <PrimaryChatActions canShare={canShare} canFocusChat={canFocusChat} onShare={onShare} onFocusChat={onFocusChat} />
    </div>
  );
}

export const PrimaryChatTopline = memo(PrimaryChatToplineComponent);
PrimaryChatTopline.displayName = "PrimaryChatTopline";

export interface PrimaryChatComposerProps {
  readonly onSubmit: FormEventHandler<HTMLFormElement>;
  readonly statusBar: ComponentProps<typeof ComposerStatusBar>;
  readonly contextExplorer: ComponentProps<typeof WorkspaceContextExplorer> | null;
  readonly contextBar: ComponentProps<typeof ComposerContextBar>;
  readonly inputShell: ComposerInputShellProps;
  readonly modelToolsUnavailable?: boolean;
  readonly footer?: ReactNode;
}

function PrimaryChatComposerComponent({
  onSubmit,
  statusBar,
  contextExplorer,
  contextBar,
  inputShell,
  modelToolsUnavailable,
  footer = inputShell.codeWorkspaceEnabled ? "Review code changes and commands." : undefined,
  serverControl,
}: PrimaryChatComposerProps & { serverControl?: ReactNode }) {
  const composerRef = useComposerViewport();
  return (
    <form ref={composerRef} className="composer" onSubmit={onSubmit}>
      <ComposerStatusBar {...statusBar} />
      {contextExplorer && <WorkspaceContextExplorer {...contextExplorer} />}
      <ComposerContextBar {...contextBar} />
      {modelToolsUnavailable && <p className="model-tools-notice" role="status">This model does not support tools. Tools and the browser agent will not work with it.</p>}
      <ComposerInputShell {...inputShell} contextInspector={<ComposerContextInspector {...statusBar} />} serverControl={serverControl} />
      {footer && <p>{footer}</p>}
    </form>
  );
}

export const PrimaryChatComposer = memo(PrimaryChatComposerComponent);
PrimaryChatComposer.displayName = "PrimaryChatComposer";
