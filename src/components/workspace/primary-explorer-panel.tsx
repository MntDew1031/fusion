"use client";

import { ChevronDown, ChevronRight, Database, FilePlus2, Folder, FolderOpen, FolderPlus, ListTree, Pencil, RefreshCw, Trash2, X } from "lucide-react";
import { memo } from "react";
import { WorkspaceFileGlyph as FileGlyph } from "@/components/workspace/workspace-file-glyph";
import type { ExplorerRow, WorkspaceTreeSelection } from "@/components/workspace/ide-workspace-utils";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";
import type { EditorFile } from "@/lib/editor-types";

interface PrimaryExplorerPanelProps {
  workspaceLabel: string;
  serverWorkspace: boolean;
  rows: ExplorerRow[];
  files: EditorFile[];
  expandedFolders: string[];
  selected: WorkspaceTreeSelection;
  activePath: string | null;
  onClose: () => void;
  onOpenVault: () => void;
  onRefresh: () => void;
  onRename: () => void;
  onDelete: () => void;
  onCreateFolder: () => void;
  onCreateFile: () => void;
  onToggleFolder: (path: string) => void;
  onOpenFile: (path: string) => void;
  onOpenOutline: () => void;
}

export const PrimaryExplorerPanel = memo(function PrimaryExplorerPanel({
  workspaceLabel,
  serverWorkspace,
  rows,
  files,
  expandedFolders,
  selected,
  activePath,
  onClose,
  onOpenVault,
  onRefresh,
  onRename,
  onDelete,
  onCreateFolder,
  onCreateFile,
  onToggleFolder,
  onOpenFile,
  onOpenOutline,
}: PrimaryExplorerPanelProps) {
  useRenderCommitDiagnostic("primary-ide-explorer");
  const filesByPath = new Map(files.map((file) => [file.path, file]));

  return <aside className="explorer-panel">
    <div className="explorer-title"><span>Explorer</span><button onClick={onClose} title="Close Explorer" aria-label="Close Explorer"><X size={14} /></button></div>
    <div className="explorer-project">
      <ChevronDown size={13} />
      <span>{workspaceLabel}</span>
      <div className="explorer-project-actions">
        <button type="button" onClick={onOpenVault} title="Workspace Vault" aria-label="Open Workspace Vault"><Database size={14} /></button>
        {serverWorkspace && <button type="button" onClick={onRefresh} title="Refresh server workspace" aria-label="Refresh server workspace"><RefreshCw size={14} /></button>}
        <button type="button" data-action="rename-workspace-path" disabled={!selected.path} onClick={onRename} title={selected.path ? `Rename ${selected.path} (F2)` : "Select a file or folder to rename"} aria-label="Rename selected workspace path"><Pencil size={13} /></button>
        <button type="button" data-action="delete-workspace-path" disabled={!selected.path} onClick={onDelete} title={selected.path ? `Delete ${selected.path}` : "Select a file or folder to delete"} aria-label="Delete selected workspace path"><Trash2 size={13} /></button>
        <button type="button" data-action="new-workspace-folder" onClick={onCreateFolder} title="New folder" aria-label="Create workspace folder"><FolderPlus size={14} /></button>
        <button type="button" data-action="new-workspace-file" onClick={onCreateFile} title="New file" aria-label="Create workspace file"><FilePlus2 size={14} /></button>
      </div>
    </div>
    <nav className="file-tree" aria-label="Workspace files and folders" role="tree">
      {rows.map((row) => {
        if (row.kind === "directory") {
          const expanded = expandedFolders.includes(row.path);
          const rowSelected = selected.kind === "directory" && selected.path === row.path;
          return <button type="button" role="treeitem" aria-expanded={expanded} aria-selected={rowSelected} key={`directory:${row.path}`} className={`tree-row directory ${rowSelected ? "selected" : ""}`} style={{ paddingLeft: 8 + row.depth * 16 }} title={row.path} onClick={() => onToggleFolder(row.path)}>
            {expanded ? <ChevronDown className="tree-chevron" size={13} /> : <ChevronRight className="tree-chevron" size={13} />}
            {expanded ? <FolderOpen className="tree-folder" size={15} /> : <Folder className="tree-folder" size={15} />}
            <span>{row.name}</span>
          </button>;
        }
        const file = filesByPath.get(row.path);
        if (!file) return null;
        const rowSelected = selected.kind === "file" && selected.path === file.path;
        return <button type="button" role="treeitem" aria-selected={rowSelected} key={`file:${file.path}`} className={`tree-row file ${file.path === activePath ? "active" : ""} ${rowSelected ? "selected" : ""}`} style={{ paddingLeft: 24 + row.depth * 16 }} title={file.path} onClick={() => onOpenFile(file.path)}>
          <FileGlyph language={file.language} /><span>{row.name}</span>{file.version > 1 && <i />}
        </button>;
      })}
    </nav>
    <button type="button" className="explorer-section explorer-action" data-action="symbol-outline" disabled={!activePath} onClick={onOpenOutline} title={activePath ? "Go to symbol in active file (Cmd/Ctrl+Shift+O)" : "Open a file to inspect its symbols"}><ListTree size={13} /><span>Outline</span><kbd>⌘⇧O</kbd></button>
  </aside>;
});
