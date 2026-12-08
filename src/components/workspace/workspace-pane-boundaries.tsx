"use client";

import Editor from "@monaco-editor/react";
import { CircleStop, Code2, LoaderCircle, MessageSquarePlus, Save, Send, X } from "lucide-react";
import { memo, useState, type FormEvent } from "react";
import type { DefaultChatTransport } from "ai";
import { AgentBrowser } from "@/components/agent-browser";
import { ChatPartRenderer } from "@/components/chat/chat-part-renderer";
import { FusionChatSurface } from "@/components/chat/fusion-chat-surface";
import { FusionGlyph } from "@/components/fusion-glyph";
import type { InterfaceDensity } from "@/components/settings-hub";
import { ToolExecutionCard } from "@/components/chat/tool-execution-card";
import { useFusionChatController } from "@/hooks/use-fusion-chat-controller";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";
import { applyWorkspaceEditorTheme, WORKSPACE_EDITOR_THEME } from "@/hooks/use-workspace-monaco-controller";
import type { PersistedThreadSummary } from "@/lib/chat-threads";
import type { ChatMessage } from "@/lib/chat-ui-types";
import { friendlyChatError } from "@/lib/chat-error-copy";
import type { EditorFile } from "@/lib/editor-types";
import {
  auxiliaryChatPaneIsolationEqual,
  auxiliaryEditorPaneIsolationEqual,
  browserPaneIsolationEqual,
} from "@/lib/workspace-pane-isolation";

interface PanePresentationProps {
  readonly active: boolean;
  readonly order: number;
  readonly size: number;
}

export interface BrowserWorkspacePaneProps extends PanePresentationProps {
  readonly threadId: string;
  readonly workspaceKey: string;
  readonly splitView: boolean;
  readonly codeWorkspaceEnabled: boolean;
  readonly onClose: () => void;
  readonly onToggleSplit: () => void;
}

function BrowserWorkspacePaneComponent({
  active,
  order,
  size,
  threadId,
  workspaceKey,
  splitView,
  codeWorkspaceEnabled,
  onClose,
  onToggleSplit,
}: BrowserWorkspacePaneProps) {
  useRenderCommitDiagnostic("browser");
  return (
    <div
      className={`browser-workbench snap-pane ${active ? "mobile-pane-active" : ""}`}
      data-pane-kind="browser"
      style={{ order, flexBasis: `${size}%` }}
    >
      <AgentBrowser
        threadId={threadId}
        workspaceKey={workspaceKey}
        codeWorkspaceEnabled={codeWorkspaceEnabled}
        onClose={onClose}
        onToggleSplit={onToggleSplit}
        splitView={splitView}
      />
    </div>
  );
}

export const BrowserWorkspacePane = memo(BrowserWorkspacePaneComponent, browserPaneIsolationEqual);
BrowserWorkspacePane.displayName = "BrowserWorkspacePane";

export interface AuxiliaryEditorPaneProps extends PanePresentationProps {
  readonly files: EditorFile[];
  readonly workspaceLabel: string;
  readonly density: InterfaceDensity;
  readonly onChange: (path: string, content: string) => void;
  readonly onSave: (path: string) => Promise<void>;
  readonly onClose: () => void;
}

function AuxiliaryEditorPaneComponent({
  active,
  order,
  size,
  files,
  workspaceLabel,
  density,
  onChange,
  onSave,
  onClose,
}: AuxiliaryEditorPaneProps) {
  useRenderCommitDiagnostic("secondary-editor");
  const [activePath, setActivePath] = useState(files[1]?.path ?? files[0]?.path ?? "");
  const activeFile = files.find((file) => file.path === activePath) ?? files[0] ?? null;

  return (
    <div
      className={`snap-pane auxiliary-workspace-pane ${active ? "mobile-pane-active" : ""}`}
      data-pane-kind="ide-secondary"
      style={{ order, flexBasis: `${size}%` }}
    >
      <section className="auxiliary-editor-pane" aria-label="Second IDE pane">
        <header className="auxiliary-pane-header">
          <span><Code2 size={13} /><strong>IDE 2</strong><small>{workspaceLabel}</small></span>
          <label>
            <span className="sr-only">File in second IDE</span>
            <select value={activeFile?.path ?? ""} onChange={(event) => setActivePath(event.target.value)}>
              {files.map((file) => <option value={file.path} key={file.path}>{file.path}</option>)}
            </select>
          </label>
          <button type="button" disabled={!activeFile} onClick={() => activeFile && void onSave(activeFile.path)} title="Save file in second IDE" aria-label="Save file in second IDE"><Save size={13} /></button>
          <button type="button" onClick={onClose} title="Close second IDE" aria-label="Close second IDE"><X size={14} /></button>
        </header>
        <div className="auxiliary-editor-body">
          {activeFile ? <Editor
            key={activeFile.path}
            path={`secondary:${activeFile.path}`}
            language={activeFile.language}
            value={activeFile.content}
            theme={WORKSPACE_EDITOR_THEME}
            beforeMount={applyWorkspaceEditorTheme}
            onChange={(value) => onChange(activeFile.path, value ?? "")}
            options={{
              automaticLayout: true,
              fontFamily: "var(--font-mono)",
              fontLigatures: true,
              fontSize: density === "comfortable" ? 15 : 13,
              lineHeight: density === "comfortable" ? 24 : 21,
              minimap: { enabled: false },
              padding: { top: 12 },
              scrollBeyondLastLine: false,
              smoothScrolling: true,
              cursorBlinking: "smooth",
              renderLineHighlight: "all",
              bracketPairColorization: { enabled: true },
            }}
          /> : <div className="editor-empty-state"><Code2 size={25} /><strong>No file to open</strong><span>Create or load a workspace file from the primary IDE.</span></div>}
        </div>
        <footer><span>Independent view</span><span>{activeFile?.language ?? "plain text"}</span></footer>
      </section>
    </div>
  );
}

export const AuxiliaryEditorWorkspacePane = memo(AuxiliaryEditorPaneComponent, auxiliaryEditorPaneIsolationEqual);
AuxiliaryEditorWorkspacePane.displayName = "AuxiliaryEditorWorkspacePane";

export interface AuxiliaryChatPaneProps extends PanePresentationProps {
  readonly codeWorkspaceEnabled: boolean;
  readonly threadId: string;
  readonly threads: PersistedThreadSummary[];
  readonly transport: DefaultChatTransport<ChatMessage>;
  readonly resourceId: string;
  readonly files: EditorFile[];
  readonly displayName: string;
  readonly onThreadChange: (threadId: string) => void;
  readonly onClose: () => void;
}

function AuxiliaryChatPaneComponent({
  codeWorkspaceEnabled,
  active,
  order,
  size,
  threadId,
  threads,
  transport,
  resourceId,
  files,
  displayName,
  onThreadChange,
  onClose,
}: AuxiliaryChatPaneProps) {
  const [input, setInput] = useState("");
  const {
    messages,
    submitMessage,
    status,
    error,
    clearError,
    stop,
    addToolApprovalResponse,
    loadState,
    executionRuntime,
  } = useFusionChatController({ threadId, resourceId, transport, enabled: true });
  const submit = (event: FormEvent) => {
    event.preventDefault();
    const text = input.trim();
    if (!text) return;
    if (submitMessage({ text })) setInput("");
  };

  return (
    <div
      className={`snap-pane auxiliary-workspace-pane ${active ? "mobile-pane-active" : ""}`}
      data-pane-kind="chat-secondary"
      style={{ order, flexBasis: `${size}%` }}
    >
      <section className="auxiliary-chat-pane" aria-label="Second chat pane">
        <header className="auxiliary-pane-header">
          <span><MessageSquarePlus size={13} /><strong>Chat 2</strong></span>
          <label>
            <span className="sr-only">Conversation in second chat</span>
            <select value={threadId} onChange={(event) => onThreadChange(event.target.value)}>
              {!threads.some((thread) => thread.id === threadId) && <option value={threadId}>New secondary chat</option>}
              {threads.map((thread) => <option value={thread.id} key={thread.id}>{thread.title}</option>)}
            </select>
          </label>
          <button type="button" onClick={onClose} title="Close second chat" aria-label="Close second chat"><X size={14} /></button>
        </header>
        <FusionChatSurface
          className="auxiliary-chat-messages"
          ariaLabel="Second Fusion conversation"
          loadState={loadState}
          threadId={threadId}
          messages={messages}
          status={status}
          executionRuntime={executionRuntime}
          userAvatar={displayName.slice(0, 1).toUpperCase()}
          assistantAvatar={<FusionGlyph size={20} />}
          renderDependencies={[displayName, files, threadId, codeWorkspaceEnabled]}
          loadingState={<div className="auxiliary-pane-state"><LoaderCircle className="spin" size={17} /><span>Loading conversation…</span></div>}
          emptyState={<div className="auxiliary-pane-state"><MessageSquarePlus size={20} /><strong>Second conversation ready</strong><span>Use this pane for a parallel task or comparison.</span></div>}
          renderPart={(context) => (
            <ChatPartRenderer
              {...context}
              canRunShell={false}
              renderTool={(part) => (
                <ToolExecutionCard
                  key={part.toolCallId}
                  part={part}
                  codeWorkspaceEnabled={codeWorkspaceEnabled}
                  files={files}
                  threadId={threadId}
                  onApprovalIntent={({ approvalId, approved }) => void addToolApprovalResponse({ id: approvalId, approved })}
                  onRetryIntent={({ prompt }) => submitMessage({ text: prompt })}
                />
              )}
            />
          )}
          errorMessage={error ? friendlyChatError(error.message) : null}
          onDismissError={clearError}
        />
        <form className="auxiliary-chat-composer" onSubmit={submit}>
          <span aria-hidden="true">&gt;_</span>
          <textarea value={input} onChange={(event) => setInput(event.target.value)} placeholder="Ask in this conversation" aria-label="Message second Fusion chat" rows={2} />
          {status === "streaming" || status === "submitted" ? <button type="button" onClick={stop} aria-label="Stop second chat"><CircleStop size={14} /></button> : <button type="submit" disabled={!input.trim()} aria-label="Send second chat"><Send size={14} /></button>}
        </form>
      </section>
    </div>
  );
}

export const AuxiliaryChatWorkspacePane = memo(AuxiliaryChatPaneComponent, auxiliaryChatPaneIsolationEqual);
AuxiliaryChatWorkspacePane.displayName = "AuxiliaryChatWorkspacePane";
