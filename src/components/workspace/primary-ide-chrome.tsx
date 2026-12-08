"use client";

import {
  AlignLeft,
  Blocks,
  Check,
  ChevronRight,
  CircleAlert,
  Download,
  FileDiff,
  FilePlus2,
  ListTree,
  Files,
  GitBranch,
  Orbit,
  Play,
  Save,
  Search,
  Settings,
  TerminalSquare,
  TriangleAlert,
  UserRound,
  X,
} from "lucide-react";
import { memo } from "react";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";
import type { EditorProblem, EditorProblemCounts } from "@/lib/editor-problems";
import type { EditorFile } from "@/lib/editor-types";
import { canFormatDocument } from "@/lib/document-format";
import { fileName } from "@/components/workspace/ide-workspace-utils";
import { WorkspaceFileGlyph } from "@/components/workspace/workspace-file-glyph";
import { GitDiffViewer, type GitDiffPayload } from "@/components/workspace/git-diff-viewer";

export interface PrimaryIdeActivityBarProps {
  readonly explorerActive: boolean;
  readonly sourceControlOpen: boolean;
  readonly hasGitRepository: boolean;
  readonly gitChangeCount: number;
  readonly problemsOpen: boolean;
  readonly problemCount: number;
  readonly changedFileCount: number;
  readonly onOpenExplorer: () => void;
  readonly onOpenSearch: () => void;
  readonly onOpenSourceControl: () => void;
  readonly onOpenProblems: () => void;
  readonly onToggleChanges: () => void;
  readonly onOpenLivePreview: () => void;
  readonly onOpenSystemPulse: () => void;
  readonly onOpenProfile: () => void;
  readonly onOpenProviders: () => void;
}

function PrimaryIdeActivityBarComponent({
  explorerActive,
  sourceControlOpen,
  hasGitRepository,
  gitChangeCount,
  problemsOpen,
  problemCount,
  changedFileCount,
  onOpenExplorer,
  onOpenSearch,
  onOpenSourceControl,
  onOpenProblems,
  onToggleChanges,
  onOpenLivePreview,
  onOpenSystemPulse,
  onOpenProfile,
  onOpenProviders,
}: PrimaryIdeActivityBarProps) {
  useRenderCommitDiagnostic("primary-ide-activity");
  return (
    <div className="activity-bar">
      <div className="activity-group">
        <button className={explorerActive ? "active" : ""} title="Explorer" onClick={onOpenExplorer}><Files size={20} /></button>
        <button title="Search workspace" onClick={onOpenSearch}><Search size={20} /></button>
        {hasGitRepository && <button className={sourceControlOpen ? "active" : ""} title="Source Control" aria-label={`Open Source Control${gitChangeCount ? `, ${gitChangeCount} changes` : ""}`} onClick={onOpenSourceControl}><GitBranch size={20} />{gitChangeCount > 0 && <span className="activity-badge source-control-badge">{gitChangeCount}</span>}</button>}
        <button className={problemsOpen ? "active" : ""} title="Problems" aria-label={`Open Problems panel, ${problemCount} diagnostics`} onClick={onOpenProblems}><CircleAlert size={20} />{problemCount > 0 && <span className="activity-badge problem-badge">{problemCount}</span>}</button>
        <button title="Change lattice" onClick={onToggleChanges}><FileDiff size={20} /><span className="activity-badge">{changedFileCount}</span></button>
        <button title="Live Preview" onClick={onOpenLivePreview}><Play size={20} /></button>
        <button title="Status" onClick={(event) => { event.currentTarget.focus(); onOpenSystemPulse(); }}><Blocks size={20} /></button>
      </div>
      <div className="activity-group activity-bottom">
        <button title="Account" onClick={onOpenProfile}><UserRound size={20} /></button>
        <button title="Manage providers" onClick={onOpenProviders}><Settings size={20} /></button>
      </div>
    </div>
  );
}

export const PrimaryIdeActivityBar = memo(PrimaryIdeActivityBarComponent);
PrimaryIdeActivityBar.displayName = "PrimaryIdeActivityBar";

export interface PrimaryEditorHeaderProps {
  readonly files: readonly EditorFile[];
  readonly activePath: string | null;
  readonly workspaceLabel: string;
  readonly onOpenFile: (path: string) => void;
  readonly onCloseFile: (path: string) => void;
  readonly onOpenSymbols: () => void;
  readonly onFormatDocument: () => void;
  readonly onSaveFile: () => void;
}

function PrimaryEditorHeaderComponent({
  files,
  activePath,
  workspaceLabel,
  onOpenFile,
  onCloseFile,
  onOpenSymbols,
  onFormatDocument,
  onSaveFile,
}: PrimaryEditorHeaderProps) {
  useRenderCommitDiagnostic("primary-ide-header");
  const activeFile = files.find((file) => file.path === activePath) ?? null;
  return (
    <>
      <div className="editor-tabs">
        {files.map((file) => (
          <div key={file.path} className={`editor-tab ${file.path === activePath ? "active" : ""}`}>
            <button className="editor-tab-select" onClick={() => onOpenFile(file.path)} aria-label={`Open ${file.path}`}><WorkspaceFileGlyph language={file.language} /><span>{fileName(file.path)}</span>{file.version > 1 && <i />}</button>
            <button className="tab-close" onClick={() => onCloseFile(file.path)} aria-label={`Close ${file.path}`}><X size={13} /></button>
          </div>
        ))}
        <div className="editor-tab-actions">
          <button type="button" data-action="symbol-outline" disabled={!activeFile} title={activeFile ? "Go to symbol (Cmd/Ctrl+Shift+O)" : "Open a file to inspect its symbols"} aria-label="Go to symbol in active file" onClick={onOpenSymbols}><ListTree size={14} /></button>
          <button type="button" data-action="format-document" disabled={!activeFile || !canFormatDocument(activeFile.language)} title={!activeFile ? "Open a file to format it" : canFormatDocument(activeFile.language) ? "Format document (Shift+Alt+F)" : `No formatter is available for ${activeFile.language} files`} aria-label="Format active document" onClick={onFormatDocument}><AlignLeft size={14} /></button>
          <button type="button" data-action="save-active-file" disabled={!activeFile} title={activeFile ? "Save active file" : "Open or create a file to save"} aria-label="Save active file" onClick={onSaveFile}><Save size={14} /></button>
        </div>
      </div>
      <div className="breadcrumbs"><span>{workspaceLabel}</span>{activeFile && <><ChevronRight size={12} /><span>{activeFile.path}</span></>}</div>
    </>
  );
}

export const PrimaryEditorHeader = memo(PrimaryEditorHeaderComponent);
PrimaryEditorHeader.displayName = "PrimaryEditorHeader";

export interface PrimaryEditorEmptyStateProps {
  readonly onCreateFile: () => void;
}

function PrimaryEditorEmptyStateComponent({ onCreateFile }: PrimaryEditorEmptyStateProps) {
  return (
    <div className="editor-empty-state">
      <Orbit size={30} />
      <strong>This workspace is empty</strong>
      <span>Create a file, upload a codebase, or choose another workspace.</span>
      <button onClick={onCreateFile}><FilePlus2 size={15} /> Create first file</button>
    </div>
  );
}

export const PrimaryEditorEmptyState = memo(PrimaryEditorEmptyStateComponent);
PrimaryEditorEmptyState.displayName = "PrimaryEditorEmptyState";

export interface PrimaryChangeLatticeProps {
  readonly files: readonly EditorFile[];
  readonly changedFileCount: number;
  readonly onClose: () => void;
  readonly onOpenFile: (path: string) => void;
  readonly onExportSession: () => void;
}

function PrimaryChangeLatticeComponent({
  files,
  changedFileCount,
  onClose,
  onOpenFile,
  onExportSession,
}: PrimaryChangeLatticeProps) {
  const changedFiles = files.filter((file) => file.version > 1);
  return (
    <aside className="change-lattice" aria-label="Workspace change lattice">
      <header><span><FileDiff size={14} /> CHANGE LATTICE</span><button onClick={onClose} aria-label="Close change lattice"><X size={14} /></button></header>
      <div className="change-lattice-body">
        {changedFiles.map((file) => (
          <button key={file.path} onClick={() => onOpenFile(file.path)}>
            <WorkspaceFileGlyph language={file.language} />
            <span><strong>{file.path}</strong><small>working signal · revision {file.version}</small></span>
            <ChevronRight size={13} />
          </button>
        ))}
        {changedFileCount === 0 && <div className="lattice-stable"><Orbit size={22} /><strong>Field is stable</strong><span>No browser-workspace files have changed.</span></div>}
      </div>
      <footer><span>{changedFileCount} active signal{changedFileCount === 1 ? "" : "s"}</span><button onClick={onExportSession}><Download size={12} /> Export session</button></footer>
    </aside>
  );
}

export const PrimaryChangeLattice = memo(PrimaryChangeLatticeComponent);
PrimaryChangeLattice.displayName = "PrimaryChangeLattice";

export interface PrimaryGitDiffSheetProps {
  readonly payload: GitDiffPayload;
  readonly onClose: () => void;
}

function PrimaryGitDiffSheetComponent({ payload, onClose }: PrimaryGitDiffSheetProps) {
  return (
    <aside className="source-diff-sheet" aria-label={`Git diff for ${payload.path}`}>
      <header><span><FileDiff size={14} /><strong>{payload.path}</strong><em>{payload.scope === "staged" ? "staged" : "working tree"}</em></span><button onClick={onClose} aria-label="Close Git diff" title="Close Git diff"><X size={14} /></button></header>
      {payload.diff ? <GitDiffViewer payload={payload} /> : <div className="source-control-state source-control-clean"><Check size={18} /><strong>No textual diff</strong><span>This file may be untracked, binary, or unchanged in the selected scope.</span></div>}
    </aside>
  );
}

export const PrimaryGitDiffSheet = memo(PrimaryGitDiffSheetComponent);
PrimaryGitDiffSheet.displayName = "PrimaryGitDiffSheet";

export interface PrimaryProblemsPanelProps {
  readonly problems: readonly EditorProblem[];
  readonly counts: EditorProblemCounts;
  readonly onClose: () => void;
  readonly onOpenProblem: (problem: EditorProblem) => void;
}

function PrimaryProblemsPanelComponent({
  problems,
  counts,
  onClose,
  onOpenProblem,
}: PrimaryProblemsPanelProps) {
  useRenderCommitDiagnostic("primary-ide-problems");
  return (
    <section className="problems-panel" aria-label="Problems panel">
      <header className="problems-tabs">
        <strong><CircleAlert size={13} /> PROBLEMS</strong>
        <span aria-label={`${counts.errors} errors and ${counts.warnings} warnings`}><b>{counts.errors}</b> errors <i>{counts.warnings}</i> warnings</span>
        <button onClick={onClose} title="Close Problems panel" aria-label="Close Problems panel"><X size={14} /></button>
      </header>
      <div className="problems-list" aria-live="polite">
        {problems.map((problem) => (
          <button
            className={`problem-row problem-${problem.severity}`}
            key={problem.id}
            onClick={() => onOpenProblem(problem)}
            title={`${problem.message} — ${problem.source} · ${problem.path}:${problem.line}:${problem.column}`}
            aria-label={`${problem.severity}: ${problem.message}. ${problem.path}, line ${problem.line}, column ${problem.column}. Source: ${problem.source}.`}
          >
            {problem.severity === "error" ? <CircleAlert size={14} /> : <TriangleAlert size={14} />}
            <span><strong>{problem.message}</strong><small>{problem.source} · {problem.path}:{problem.line}:{problem.column}</small></span>
            <em>{problem.severity}</em>
          </button>
        ))}
        {counts.total === 0 && <div className="problems-empty"><Check size={18} /><span><strong>No problems detected</strong><small>Monaco diagnostics for loaded editor files will appear here.</small></span></div>}
      </div>
    </section>
  );
}

export const PrimaryProblemsPanel = memo(PrimaryProblemsPanelComponent);
PrimaryProblemsPanel.displayName = "PrimaryProblemsPanel";

export interface PrimaryEditorStatusBarProps {
  readonly hasGitRepository: boolean;
  readonly branchLabel: string;
  readonly gitChangeCount: number;
  readonly persistenceLabel: "explicit save" | "browser autosave";
  readonly problemCounts: EditorProblemCounts;
  readonly serverWorkspace: boolean;
  readonly hasActiveFile: boolean;
  readonly cursor: { readonly line: number; readonly column: number };
  readonly language: string;
  readonly onOpenSourceControl: () => void;
  readonly onOpenProblems: () => void;
  readonly onToggleTerminal: () => void;
}

function PrimaryEditorStatusBarComponent({
  hasGitRepository,
  branchLabel,
  gitChangeCount,
  persistenceLabel,
  problemCounts,
  serverWorkspace,
  hasActiveFile,
  cursor,
  language,
  onOpenSourceControl,
  onOpenProblems,
  onToggleTerminal,
}: PrimaryEditorStatusBarProps) {
  useRenderCommitDiagnostic("primary-ide-status");
  return (
    <div className="editor-statusbar">
      <div>
        {hasGitRepository && <button onClick={onOpenSourceControl} title="Open Source Control"><GitBranch size={12} />{branchLabel}{gitChangeCount > 0 && <em className="git-change-count">{gitChangeCount}</em>}</button>}
        <span className="save-signal">● {persistenceLabel}</span>
        <button className={`problems-status ${problemCounts.total > 0 ? "has-problems" : ""}`} onClick={onOpenProblems} title="Open Problems panel" aria-label={`Open Problems panel, ${problemCounts.errors} errors and ${problemCounts.warnings} warnings`}><CircleAlert size={12} /> {problemCounts.errors}<TriangleAlert size={12} /> {problemCounts.warnings}</button>
      </div>
      <div>
        {serverWorkspace && <button onClick={onToggleTerminal}><TerminalSquare size={12} /> Terminal</button>}
        {hasActiveFile && <><span>Ln {cursor.line}, Col {cursor.column}</span><span>Spaces: 2</span><span>UTF-8</span><span>{language}</span></>}
      </div>
    </div>
  );
}

export const PrimaryEditorStatusBar = memo(PrimaryEditorStatusBarComponent);
PrimaryEditorStatusBar.displayName = "PrimaryEditorStatusBar";
