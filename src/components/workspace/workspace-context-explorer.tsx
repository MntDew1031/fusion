import {
  ChevronDown,
  ChevronRight,
  Folder,
  FolderOpen,
  Search,
  X,
} from "lucide-react";
import type { EditorFile } from "@/lib/editor-types";
import {
  languageForPath,
  parentDirectory,
  type ExplorerRow,
} from "@/components/workspace/ide-workspace-utils";
import { WorkspaceFileGlyph } from "@/components/workspace/workspace-file-glyph";

export interface WorkspaceContextExplorerProps {
  workspaceLabel: string;
  query: string;
  rows: readonly ExplorerRow[];
  files: readonly EditorFile[];
  activePath: string | null;
  expandedFolders: readonly string[];
  onQueryChange: (value: string) => void;
  onToggleDirectory: (path: string) => void;
  onOpenFile: (path: string) => void;
  onOpenFullIde: () => void;
  onOpenWorkspaceSettings: () => void;
  onClose: () => void;
}

export function WorkspaceContextExplorer({
  workspaceLabel,
  query,
  rows,
  files,
  activePath,
  expandedFolders,
  onQueryChange,
  onToggleDirectory,
  onOpenFile,
  onOpenFullIde,
  onOpenWorkspaceSettings,
  onClose,
}: WorkspaceContextExplorerProps) {
  const searching = Boolean(query.trim());

  return (
    <section className="composer-file-explorer" role="dialog" aria-modal="false" aria-label="Workspace file explorer">
      <header>
        <div><FolderOpen size={15} /><span>{workspaceLabel}</span></div>
        <button type="button" onClick={onClose} aria-label="Close workspace file explorer"><X size={15} /></button>
      </header>
      <label>
        <Search size={14} />
        <input autoFocus value={query} onChange={(event) => onQueryChange(event.target.value)} placeholder="Find a file or folder" />
      </label>
      <nav className={searching ? "searching" : ""} aria-label="Workspace paths" role="tree">
        {rows.length === 0 && <p>No matching files or folders.</p>}
        {rows.map((row) => {
          const expanded = row.kind === "directory" && expandedFolders.includes(row.path);
          const active = row.kind === "file" && row.path === activePath;
          const language = files.find((file) => file.path === row.path)?.language ?? languageForPath(row.path);

          return (
            <button
              type="button"
              key={`context:${row.kind}:${row.path}`}
              className={`context-tree-row ${row.kind} ${active ? "active" : ""}`}
              role="treeitem"
              aria-level={searching ? 1 : row.depth + 1}
              aria-expanded={row.kind === "directory" ? expanded : undefined}
              aria-selected={active}
              title={row.path}
              onClick={() => row.kind === "directory" ? onToggleDirectory(row.path) : onOpenFile(row.path)}
            >
              {!searching && <span className="context-tree-indent" style={{ width: row.depth * 15 }} aria-hidden="true" />}
              {row.kind === "directory" ? (
                <>
                  {expanded ? <ChevronDown className="context-tree-chevron" size={13} /> : <ChevronRight className="context-tree-chevron" size={13} />}
                  {expanded ? <FolderOpen className="context-tree-folder" size={15} /> : <Folder className="context-tree-folder" size={15} />}
                </>
              ) : (
                <>
                  {!searching && <span className="context-tree-chevron-spacer" aria-hidden="true" />}
                  <WorkspaceFileGlyph language={language} />
                </>
              )}
              <span className="context-tree-label">{row.name}</span>
              {searching && <em>{parentDirectory(row.path) || "workspace root"}</em>}
            </button>
          );
        })}
      </nav>
      <footer>
        <button type="button" onClick={onOpenFullIde}>Open full IDE</button>
        <button type="button" onClick={onOpenWorkspaceSettings}>Workspace settings</button>
      </footer>
    </section>
  );
}
