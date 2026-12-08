"use client";

import { memo, type ComponentProps } from "react";
import type { EditorFile } from "@/lib/editor-types";
import { WorkspaceMonacoEditor } from "@/components/workspace/workspace-monaco-editor";
import {
  PrimaryChangeLattice,
  PrimaryEditorEmptyState,
  PrimaryEditorHeader,
  PrimaryEditorStatusBar,
  PrimaryGitDiffSheet,
  PrimaryIdeActivityBar,
  PrimaryProblemsPanel,
} from "@/components/workspace/primary-ide-chrome";
import { PrimaryExplorerPanel } from "@/components/workspace/primary-explorer-panel";
import { PrimarySourceControlPanel } from "@/components/workspace/primary-source-control-panel";
import { PrimaryTerminalPanel } from "@/components/workspace/primary-terminal-panel";

type ActivityBarProps = ComponentProps<typeof PrimaryIdeActivityBar>;
type SourceControlProps = ComponentProps<typeof PrimarySourceControlPanel>;
type ExplorerProps = ComponentProps<typeof PrimaryExplorerPanel>;
type EditorHeaderProps = ComponentProps<typeof PrimaryEditorHeader>;
type ProblemsProps = ComponentProps<typeof PrimaryProblemsPanel>;
type TerminalProps = ComponentProps<typeof PrimaryTerminalPanel>;
type ChangesProps = ComponentProps<typeof PrimaryChangeLattice>;
type GitDiffProps = ComponentProps<typeof PrimaryGitDiffSheet>;
type StatusBarProps = ComponentProps<typeof PrimaryEditorStatusBar>;
type MonacoProps = ComponentProps<typeof WorkspaceMonacoEditor>;

export interface PrimaryIdeWorkspacePaneProps {
  readonly active: boolean;
  readonly order: number;
  readonly size: number;
  readonly compact: boolean;
  readonly explorerOpen: boolean;
  readonly sourceControlOpen: boolean;
  readonly activityBar: ActivityBarProps;
  readonly sourceControl: SourceControlProps;
  readonly explorer: ExplorerProps;
  readonly editorHeader: EditorHeaderProps;
  readonly editor: MonacoProps | null;
  readonly editorFile: EditorFile | null;
  readonly onCreateFile: () => void;
  readonly problems: ProblemsProps | null;
  readonly terminal: TerminalProps | null;
  readonly changes: ChangesProps | null;
  readonly gitDiff: GitDiffProps | null;
  readonly statusBar: StatusBarProps;
}

function shallowRecordEqual(
  left: object | null,
  right: object | null,
) {
  if (left === right) return true;
  if (!left || !right) return false;
  const leftRecord = left as Readonly<Record<string, unknown>>;
  const rightRecord = right as Readonly<Record<string, unknown>>;
  const keys = Object.keys(leftRecord);
  if (keys.length !== Object.keys(rightRecord).length) return false;
  return keys.every((key) => Object.is(leftRecord[key], rightRecord[key]));
}

export function primaryIdeWorkspacePaneEqual(
  previous: PrimaryIdeWorkspacePaneProps,
  next: PrimaryIdeWorkspacePaneProps,
) {
  return previous.active === next.active
    && previous.order === next.order
    && previous.size === next.size
    && previous.compact === next.compact
    && previous.explorerOpen === next.explorerOpen
    && previous.sourceControlOpen === next.sourceControlOpen
    && previous.editorFile === next.editorFile
    && previous.onCreateFile === next.onCreateFile
    && shallowRecordEqual(previous.activityBar, next.activityBar)
    && shallowRecordEqual(previous.sourceControl, next.sourceControl)
    && shallowRecordEqual(previous.explorer, next.explorer)
    && shallowRecordEqual(previous.editorHeader, next.editorHeader)
    && shallowRecordEqual(previous.editor, next.editor)
    && shallowRecordEqual(previous.problems, next.problems)
    && shallowRecordEqual(previous.terminal, next.terminal)
    && shallowRecordEqual(previous.changes, next.changes)
    && shallowRecordEqual(previous.gitDiff, next.gitDiff)
    && shallowRecordEqual(previous.statusBar, next.statusBar);
}

function PrimaryIdeWorkspacePaneComponent({
  active,
  order,
  size,
  compact,
  explorerOpen,
  sourceControlOpen,
  activityBar,
  sourceControl,
  explorer,
  editorHeader,
  editor,
  editorFile,
  onCreateFile,
  problems,
  terminal,
  changes,
  gitDiff,
  statusBar,
}: PrimaryIdeWorkspacePaneProps) {
  return (
    <section
      className={`ide-workbench snap-pane ${active ? "mobile-pane-active" : ""} ${explorerOpen || sourceControlOpen ? "" : "explorer-collapsed"} ${compact ? "snap-compact" : ""}`}
      data-pane-kind="ide"
      style={{ order, flexBasis: `${size}%` }}
    >
      <PrimaryIdeActivityBar {...activityBar} />
      {sourceControlOpen
        ? <PrimarySourceControlPanel {...sourceControl} />
        : <PrimaryExplorerPanel {...explorer} />}
      <section className="editor-pane">
        <PrimaryEditorHeader {...editorHeader} />
        <div className="monaco-wrap">
          {editor && editorFile
            ? <WorkspaceMonacoEditor key={editorFile.path} {...editor} />
            : <PrimaryEditorEmptyState onCreateFile={onCreateFile} />}
        </div>
        {problems && <PrimaryProblemsPanel {...problems} />}
        {terminal && <PrimaryTerminalPanel {...terminal} />}
        {changes && <PrimaryChangeLattice {...changes} />}
        {gitDiff && <PrimaryGitDiffSheet {...gitDiff} />}
        <PrimaryEditorStatusBar {...statusBar} />
      </section>
    </section>
  );
}

export const PrimaryIdeWorkspacePane = memo(PrimaryIdeWorkspacePaneComponent, primaryIdeWorkspacePaneEqual);
PrimaryIdeWorkspacePane.displayName = "PrimaryIdeWorkspacePane";
