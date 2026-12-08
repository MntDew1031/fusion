"use client";

import { CircleStop, History, LoaderCircle, Maximize2, Play, Plus, TerminalSquare, TriangleAlert, X } from "lucide-react";
import { memo, type CSSProperties, type FormEventHandler, type KeyboardEventHandler, type PointerEventHandler, type RefObject } from "react";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";

export interface TerminalEntry {
  id: string;
  command: string;
  cwd: string;
  exitCode: number | null;
  stdout: string;
  stderr: string;
  running: boolean;
}

export interface TerminalTab {
  id: string;
  label: string;
  cwd: string;
  entries: TerminalEntry[];
}

export type TerminalConnectionState = "idle" | "connecting" | "connected" | "reconnecting" | "error";

interface PrimaryTerminalPanelProps {
  height: number;
  expanded: boolean;
  tabs: TerminalTab[];
  activeTabId: string;
  running: boolean;
  connectionState: TerminalConnectionState;
  connectionError: string | null;
  historyOpen: boolean;
  history: string[];
  entries: TerminalEntry[];
  command: string;
  cwd: string;
  workspaceLabel: string;
  outputRef: RefObject<HTMLDivElement | null>;
  onResizePointerDown: PointerEventHandler<HTMLButtonElement>;
  onResizeKeyDown: KeyboardEventHandler<HTMLButtonElement>;
  onToggleExpansion: () => void;
  onSelectTab: (id: string) => void;
  onCloseTab: (id: string) => void;
  onAddTab: () => void;
  onToggleHistory: () => void;
  onClearOutput: () => void;
  onClose: () => void;
  onReconnect: () => void;
  onClearHistory: () => void;
  onChooseHistory: (command: string, index: number) => void;
  onCommandChange: (command: string) => void;
  onCommandKeyDown: KeyboardEventHandler<HTMLInputElement>;
  onInterrupt: () => void;
  onSubmit: FormEventHandler<HTMLFormElement>;
}

function streamStateLabel(state: TerminalConnectionState) {
  if (state === "connected") return "● Stream live";
  if (state === "connecting") return "Connecting…";
  if (state === "reconnecting") return "Reconnecting…";
  if (state === "error") return "Stream offline";
  return "Stream ready";
}

export const PrimaryTerminalPanel = memo(function PrimaryTerminalPanel(props: PrimaryTerminalPanelProps) {
  const {
    height, expanded, tabs, activeTabId, running, connectionState,
    connectionError, historyOpen, history, entries, command, cwd,
    workspaceLabel, outputRef, onResizePointerDown, onResizeKeyDown,
    onToggleExpansion, onSelectTab, onCloseTab, onAddTab, onToggleHistory,
    onClearOutput, onClose, onReconnect, onClearHistory, onChooseHistory,
    onCommandChange, onCommandKeyDown, onInterrupt, onSubmit,
  } = props;
  useRenderCommitDiagnostic("primary-ide-terminal");

  return <div className="terminal-panel" style={{ "--terminal-height": `${height}px` } as CSSProperties}>
    <button className="terminal-resize-handle" type="button" role="separator" aria-label="Resize terminal panel" aria-orientation="horizontal" aria-valuemin={150} aria-valuemax={640} aria-valuenow={height} onPointerDown={onResizePointerDown} onKeyDown={onResizeKeyDown} onDoubleClick={onToggleExpansion} title="Drag to resize. Double-click to maximize or restore."><span /></button>
    <div className="terminal-tabs">
      <strong><TerminalSquare size={13} /> Direct terminal</strong><em>No AI usage</em>
      <div className="terminal-tab-list" role="tablist" aria-label="Terminal sessions">
        {tabs.map((tab) => <div className={tab.id === activeTabId ? "active" : ""} key={tab.id}>
          <button type="button" role="tab" aria-selected={tab.id === activeTabId} disabled={running && tab.id !== activeTabId} onClick={() => onSelectTab(tab.id)}>{tab.label}</button>
          {tabs.length > 1 && <button type="button" className="terminal-tab-close" disabled={running} aria-label={`Close ${tab.label}`} onClick={() => onCloseTab(tab.id)}><X size={11} /></button>}
        </div>)}
        <button type="button" className="terminal-tab-add" disabled={running} onClick={onAddTab} title="New terminal session" aria-label="New terminal session"><Plus size={12} /></button>
      </div>
      <span className={`terminal-stream-state ${connectionState}`} role="status"><span>{streamStateLabel(connectionState)}</span></span>
      <button type="button" className={historyOpen ? "active" : ""} onClick={onToggleHistory} title="Command history" aria-label="Toggle command history"><History size={13} /></button>
      <button onClick={onToggleExpansion} title={expanded ? "Restore terminal height" : "Maximize terminal"} aria-label={expanded ? "Restore terminal height" : "Maximize terminal"}><Maximize2 size={13} /></button>
      <button onClick={onClearOutput} disabled={entries.length === 0 || running} title="Clear terminal output">Clear</button>
      <button onClick={onClose} title="Close terminal" aria-label="Close terminal"><X size={14} /></button>
    </div>
    {connectionError && <div className="terminal-stream-error" role="alert"><TriangleAlert size={13} /><span>{connectionError}</span>{connectionState === "error" && <button type="button" onClick={onReconnect}>Reconnect</button>}</div>}
    {historyOpen && <div className="terminal-history" aria-label="Command history">
      <header><span>Command history</span><button type="button" disabled={history.length === 0} onClick={onClearHistory}>Clear history</button></header>
      {history.length > 0 ? history.slice(0, 20).map((historyCommand, index) => <button type="button" key={`${historyCommand}:${index}`} onClick={() => onChooseHistory(historyCommand, index)}><History size={11} /><code>{historyCommand}</code></button>) : <p>No commands saved for this connection.</p>}
    </div>}
    <div className="terminal-output" ref={outputRef} role="log" aria-live="polite" aria-label="Direct terminal output">
      {entries.length === 0 && <div className="terminal-welcome"><strong>Run commands yourself.</strong><span>This terminal does not send prompts, create chat messages, or consume model usage. Shell chains and system-administration commands are blocked.</span></div>}
      {entries.map((entry) => <div className="terminal-entry" key={entry.id}>
        <div><span className="terminal-prompt">fusion</span><span>:</span><span className="terminal-path">{workspaceLabel}/{entry.cwd === "." ? "" : entry.cwd}</span><span>$</span><code>{entry.command}</code>{entry.running && <LoaderCircle className="spin" size={13} />}</div>
        {entry.stdout && <pre>{entry.stdout}</pre>}
        {entry.stderr && <pre className="terminal-error">{entry.stderr}</pre>}
        {entry.exitCode !== null && <small className={entry.exitCode === 0 ? "success" : "failure"}>exit {entry.exitCode}</small>}
      </div>)}
    </div>
    <form className="terminal-content" onSubmit={onSubmit}>
      <span className="terminal-prompt">fusion</span><span>:</span><span className="terminal-path">{workspaceLabel}/{cwd === "." ? "" : cwd}</span><span>$</span>
      <input value={command} onChange={(event) => onCommandChange(event.target.value)} onKeyDown={onCommandKeyDown} placeholder="npm test, git status, ls -la…" aria-label="Direct terminal command" autoComplete="off" />
      {running ? <button type="button" className="terminal-interrupt" onClick={onInterrupt}><CircleStop size={13} /> Interrupt</button> : <button type="submit" disabled={!command.trim() || connectionState === "connecting" || connectionState === "reconnecting"}>{connectionState === "connecting" ? <LoaderCircle className="spin" size={13} /> : <Play size={13} />} Run</button>}
    </form>
  </div>;
});
