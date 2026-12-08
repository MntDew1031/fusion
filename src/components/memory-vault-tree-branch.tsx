"use client";

import { Check, ChevronRight, FileText, Folder, FolderOpen, Pin } from "lucide-react";
import { useState } from "react";
import type { MemoryVaultTreeNode } from "@/lib/memory-vault-tree";

function descendantFileCount(node: MemoryVaultTreeNode): number {
  return node.kind === "file"
    ? 1
    : node.children.reduce((total, child) => total + descendantFileCount(child), 0);
}

export function TreeBranch({ node, selectedPath, selectedFolder, pinnedPaths, pinWorkspaceKey, pinWorkspaceLabel, describePath, onOpen, onSelectFolder, onTogglePin }: {
  node: MemoryVaultTreeNode;
  selectedPath: string | null;
  selectedFolder: string;
  pinnedPaths: string[];
  pinWorkspaceKey?: string;
  pinWorkspaceLabel: string;
  describePath: (path: string) => string;
  onOpen: (path: string) => void;
  onSelectFolder: (prefix: string) => void;
  onTogglePin?: (path: string) => void;
}) {
  const [expanded, setExpanded] = useState(true);
  if (node.kind === "file" && node.path && node.summary) {
    const pinned = pinnedPaths.includes(node.path);
    const canPin = !pinWorkspaceKey || node.path.startsWith("shared/") || node.path.startsWith("handoffs/") || node.path.startsWith(`workspaces/${pinWorkspaceKey}/`);
    return <div className={`memory-tree-file ${selectedPath === node.path ? "selected" : ""}`} role="treeitem" aria-selected={selectedPath === node.path}>
      <button type="button" className="memory-tree-file-open" onClick={() => onOpen(node.path!)} title={describePath(node.path)}>
        <FileText size={14} /><span>{node.label}</span><small>{Math.max(1, Math.ceil(node.summary.size / 1024))} KB</small>
      </button>
      {onTogglePin && canPin && <button type="button" className={`memory-pin ${pinned ? "active" : ""}`} aria-pressed={pinned} aria-label={`${pinned ? "Unpin" : "Pin"} ${describePath(node.path)} for ${pinWorkspaceLabel}`} title={`${pinned ? "Remove from" : "Add to"} ${pinWorkspaceLabel} automatic context`} onClick={() => onTogglePin(node.path!)}>{pinned ? <Check size={13} /> : <Pin size={13} />}</button>}
    </div>;
  }

  const selected = Boolean(node.writePrefix && selectedFolder === node.writePrefix);
  return <div className={`memory-tree-folder ${selected ? "selected" : ""} ${expanded ? "open" : ""}`} role="treeitem" aria-expanded={expanded} aria-selected={selected}>
    <button type="button" className="memory-tree-folder-row" onClick={() => { setExpanded((current) => !current); if (node.writePrefix) onSelectFolder(node.writePrefix); }}>
      <ChevronRight size={13} className="memory-tree-chevron" />
      <span className="memory-tree-folder-icon"><Folder size={14} className="closed" /><FolderOpen size={14} className="open" /></span>
      <strong>{node.label}</strong>
      <em>{descendantFileCount(node) || ""}</em>
    </button>
    {expanded && <div role="group">
      {node.children.map((child) => <TreeBranch key={child.id} node={child} selectedPath={selectedPath} selectedFolder={selectedFolder} pinnedPaths={pinnedPaths} pinWorkspaceKey={pinWorkspaceKey} pinWorkspaceLabel={pinWorkspaceLabel} describePath={describePath} onOpen={onOpen} onSelectFolder={onSelectFolder} onTogglePin={onTogglePin} />)}
      {node.writePrefix && node.children.length === 0 && <span className="memory-tree-empty">No notes</span>}
    </div>}
  </div>;
}
