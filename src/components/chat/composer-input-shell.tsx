import {
  ArrowUp,
  Check,
  ChevronDown,
  CircleStop,
  Code2,
  FolderOpen,
  Paperclip,
  Plus,
  ShieldCheck,
} from "lucide-react";
import { useEffect, useRef, useState, type KeyboardEventHandler, type ReactNode } from "react";
import { ChatAttachmentCard } from "@/components/chat/chat-attachment-card";
import { ComposerShortcutGuide } from "@/components/chat/composer-shortcut-guide";
import { ModelCombobox, type ModelOption } from "@/components/model-combobox";
import { agentAccessAllowed, type AgentAccessMode } from "@/lib/agent-access";
import { formatAttachmentBytes, type PendingComposerAttachment } from "@/lib/chat-attachment-types";

const AGENT_ACCESS_MODES: readonly {
  value: AgentAccessMode;
  label: string;
  shortLabel: string;
  description: string;
}[] = [
  { value: "ask", label: "Ask for Approval", shortLabel: "Ask for approval", description: "Review every file change and agent-run command." },
  { value: "approve-edits", label: "Approve for Me", shortLabel: "Approve for me", description: "Use your saved per-tool approval policy." },
  { value: "full-access", label: "Full Access", shortLabel: "Full access", description: "Allow edits and bounded agent commands without prompts." },
] as const;

export interface ComposerAutomaticModel {
  id: string;
  label: string;
  detail: string;
}

export interface ComposerInputShellProps {
  codeWorkspaceEnabled: boolean;
  input: string;
  attachments: readonly PendingComposerAttachment[];
  accessMode: AgentAccessMode;
  maximumAccessMode: AgentAccessMode;
  approveForMeSummary: string;
  pendingApprovals: number;
  selectedModelId: string;
  models: readonly (string | ModelOption)[];
  automaticModel?: ComposerAutomaticModel;
  modelOnline: boolean;
  providerOffline?: boolean;
  modelCatalogStaleSince?: string | null;
  modelUnavailableReason?: string;
  showModelReasoning?: boolean;
  onShowModelReasoningChange?: (show: boolean) => void;
  running: boolean;
  sendBlocked?: boolean;
  onInputChange: (value: string) => void;
  onInputKeyDown: KeyboardEventHandler<HTMLTextAreaElement>;
  onRemoveAttachment: (id: string) => void;
  onBrowseFiles: () => void;
  onBrowseFolder: () => void;
  onOpenPromptReactor: () => void;
  onOpenCommandDeck: () => void;
  onAccessModeChange: (mode: AgentAccessMode) => void;
  onModelChange: (modelId: string) => void;
  onManageModels: () => void;
  onStop: () => void;
}

export function ComposerInputShell({
  codeWorkspaceEnabled,
  input,
  attachments,
  accessMode,
  maximumAccessMode,
  approveForMeSummary,
  pendingApprovals,
  selectedModelId,
  models,
  automaticModel,
  modelOnline,
  providerOffline,
  modelCatalogStaleSince,
  modelUnavailableReason,
  showModelReasoning,
  onShowModelReasoningChange,
  running,
  sendBlocked,
  onInputChange,
  onInputKeyDown,
  onRemoveAttachment,
  onBrowseFiles,
  onBrowseFolder,
  onOpenPromptReactor,
  onOpenCommandDeck,
  onAccessModeChange,
  onModelChange,
  onManageModels,
  onStop,
  contextInspector,
  serverControl,
}: ComposerInputShellProps & { contextInspector: ReactNode; serverControl?: ReactNode }) {
  const [attachmentMenuOpen, setAttachmentMenuOpen] = useState(false);
  const [accessMenuOpen, setAccessMenuOpen] = useState(false);
  const previousAttachmentCount = useRef(attachments.length);
  const activeAccessMode = AGENT_ACCESS_MODES.find((mode) => mode.value === accessMode) ?? AGENT_ACCESS_MODES[0];
  const availableAccessModes = AGENT_ACCESS_MODES.filter((mode) => agentAccessAllowed(mode.value, maximumAccessMode));
  const canSubmit = !sendBlocked && Boolean(input.trim() || attachments.length > 0);

  useEffect(() => {
    if (attachments.length !== previousAttachmentCount.current) {
      setAttachmentMenuOpen(false);
      previousAttachmentCount.current = attachments.length;
    }
  }, [attachments.length]);

  return (
    <div className="composer-box">
      {attachments.length > 0 && (
        <div className="composer-attachment-tray" aria-label="Attachments ready to send">
          <header>
            <span>{attachments.length} {attachments.length === 1 ? "attachment" : "attachments"}</span>
            <small>{formatAttachmentBytes(attachments.reduce((sum, attachment) => sum + attachment.bytes, 0))} / 1.25 MB</small>
          </header>
          <div>
            {attachments.map((attachment) => (
              <ChatAttachmentCard
                key={attachment.id}
                name={attachment.part.filename ?? "Attachment"}
                mediaType={attachment.part.mediaType}
                bytes={attachment.bytes}
                url={attachment.kind === "image" ? attachment.part.url : undefined}
                onRemove={() => onRemoveAttachment(attachment.id)}
              />
            ))}
          </div>
        </div>
      )}
      <div className="composer-input-row">
        {codeWorkspaceEnabled && <span className="composer-terminal-prompt" aria-hidden="true"><b>&gt;</b><i>_</i></span>}
        <textarea
          value={input}
          onChange={(event) => onInputChange(event.target.value)}
          onKeyDown={onInputKeyDown}
          placeholder={codeWorkspaceEnabled ? "Ask, build, debug, or run a task" : "Message the agent…"}
          aria-label="Message Fusion"
          rows={3}
        />
      </div>
      <div className="composer-footer">
        <div className="composer-tools">
          <div className="chat-attachment-picker" onKeyDown={(event) => { if (event.key === "Escape") setAttachmentMenuOpen(false); }}>
            {attachmentMenuOpen && <button type="button" className="chat-attachment-dismiss" aria-label="Close attachment menu" onClick={() => setAttachmentMenuOpen(false)} />}
            <button type="button" aria-label="Attach context" aria-haspopup="menu" aria-expanded={attachmentMenuOpen} title="Attach context" onClick={() => setAttachmentMenuOpen((open) => !open)}>
              <Plus size={16} aria-hidden="true" />
              {attachments.length > 0 && <span className="chat-attachment-count">{attachments.length}</span>}
            </button>
            {attachmentMenuOpen && (
              <div className="chat-attachment-menu" role="menu" aria-label="Attach context">
                <header><strong>Attach context</strong><span>Text and code are parsed safely. Images stay visual.</span></header>
                <button type="button" role="menuitem" onClick={() => { setAttachmentMenuOpen(false); onBrowseFiles(); }}><Paperclip size={15} /><span><strong>Files or images</strong><small>Up to 12 files · 1.25 MB total</small></span></button>
                <button type="button" role="menuitem" onClick={() => { setAttachmentMenuOpen(false); onBrowseFolder(); }}><FolderOpen size={15} /><span><strong>{codeWorkspaceEnabled ? "Folder or repository" : "Folder"}</strong><small>Preserve relative paths as context</small></span></button>
              </div>
            )}
          </div>
          {codeWorkspaceEnabled && <button type="button" aria-label="Open Prompt Reactor" title="Open Prompt Reactor" onClick={onOpenPromptReactor}><Code2 size={17} /></button>}
          {codeWorkspaceEnabled && <ComposerShortcutGuide codeWorkspaceEnabled={codeWorkspaceEnabled} onOpenCommandDeck={onOpenCommandDeck} />}
          <div className="agent-access-picker" onKeyDown={(event) => { if (event.key === "Escape") setAccessMenuOpen(false); }}>
            {accessMenuOpen && <button type="button" className="agent-access-dismiss" aria-label="Close access menu" onClick={() => setAccessMenuOpen(false)} />}
            <button type="button" className="approval-mode" aria-label={`Agent access: ${activeAccessMode.label}`} aria-haspopup="menu" aria-expanded={accessMenuOpen} title={`Agent access: ${activeAccessMode.label}`} onClick={() => setAccessMenuOpen((open) => !open)}>
              <ShieldCheck size={14} />
              <span>{pendingApprovals ? `${pendingApprovals} approval pending` : activeAccessMode.shortLabel}</span>
              <ChevronDown size={11} />
            </button>
            {accessMenuOpen && (
              <div className="agent-access-menu" role="menu" aria-label="Agent access level">
                <header><strong>Agent access</strong><span>Resets to Ask in a new browser session.</span></header>
                {availableAccessModes.map((mode) => (
                  <button
                    type="button"
                    role="menuitemradio"
                    aria-checked={accessMode === mode.value}
                    key={mode.value}
                    className={accessMode === mode.value ? "active" : ""}
                    onClick={() => { onAccessModeChange(mode.value); setAccessMenuOpen(false); }}
                  >
                    <span><strong>{mode.label}</strong><small>{codeWorkspaceEnabled
                      ? (mode.value === "approve-edits" ? approveForMeSummary : mode.description)
                      : mode.value === "ask" ? "Review Memory Vault writes."
                        : mode.value === "approve-edits" ? "Use your saved Memory Vault write policy." : "Allow Memory Vault writes for this session."}</small></span>
                    {accessMode === mode.value && <Check size={14} />}
                  </button>
                ))}
              </div>
            )}
          </div>
          {serverControl}
        </div>
        <div className="composer-actions">
          {contextInspector}
          <ModelCombobox
            compact
            label="Active model"
            value={selectedModelId}
            models={models}
            automatic={automaticModel}
            online={modelOnline}
            offline={providerOffline}
            staleSince={modelCatalogStaleSince}
            unavailableReason={modelUnavailableReason}
            footerExtra={onShowModelReasoningChange && (
              <label className="model-combobox-reasoning">
                <input type="checkbox" checked={showModelReasoning} onChange={(event) => onShowModelReasoningChange(event.target.checked)} />
                Show model reasoning
              </label>
            )}
            onChange={onModelChange}
            onManage={onManageModels}
          />
          {running ? (
            <button type="button" className="composer-execution stop" aria-label="Stop agent" title="Stop agent" onClick={onStop}><CircleStop size={16} /></button>
          ) : (
            <button type="submit" className="composer-execution send" disabled={!canSubmit} aria-label="Send message" title="Send message"><ArrowUp size={16} aria-hidden="true" /></button>
          )}
        </div>
      </div>
    </div>
  );
}
