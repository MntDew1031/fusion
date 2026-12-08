"use client";

import { ChevronRight, FileText, Folder, FolderOpen, LoaderCircle, Maximize2, MemoryStick, RefreshCw } from "lucide-react";
import { useCallback, useEffect, useMemo, useState } from "react";
import { memoryVaultPathLabel, type MemoryVaultFileSummary, type MemoryWorkspaceSummary } from "@/lib/memory-vault-types";
import { buildMemoryVaultTree, type MemoryVaultTreeNode } from "@/lib/memory-vault-tree";

type SidebarVaultPayload = {
  inventory?: MemoryVaultFileSummary[];
  directories?: string[];
  workspaces?: MemoryWorkspaceSummary[];
  error?: string;
};

function workspaceKeyForNode(node: MemoryVaultTreeNode, activeWorkspaceKey: string) {
  if (node.workspaceKey) return node.workspaceKey;
  const match = node.path ? /^workspaces\/([^/]+)\//.exec(node.path) : null;
  return match?.[1] ?? activeWorkspaceKey;
}

function SidebarMemoryBranch({ node, activeWorkspaceKey, describePath, onOpen }: {
  node: MemoryVaultTreeNode;
  activeWorkspaceKey: string;
  describePath: (path: string) => string;
  onOpen: (workspaceKey: string, path?: string) => void;
}) {
  const startsOpen = node.id === "shared"
    || node.id === "workspaces"
    || node.id === `workspaces/${activeWorkspaceKey}`
    || (node.id === "handoffs" && node.children.length > 0);
  const [expanded, setExpanded] = useState(startsOpen);

  if (node.kind === "file") {
    return <button type="button" className="sidebar-memory-tree-file" role="treeitem" aria-selected={false} title={node.path ? describePath(node.path) : undefined} onClick={() => onOpen(workspaceKeyForNode(node, activeWorkspaceKey), node.path ?? undefined)}>
      <FileText size={14} />
      <span>{node.label}</span>
    </button>;
  }

  const isCurrent = node.id === `workspaces/${activeWorkspaceKey}`;
  return <div className={`sidebar-memory-tree-folder ${expanded ? "open" : ""} ${isCurrent ? "current" : ""}`} role="treeitem" aria-expanded={expanded} aria-selected={isCurrent}>
    <button type="button" className="sidebar-memory-tree-row" onClick={() => setExpanded((current) => !current)}>
      <ChevronRight size={13} className="sidebar-memory-tree-chevron" />
      <span className="sidebar-memory-tree-icon"><Folder size={15} className="closed" /><FolderOpen size={15} className="open" /></span>
      <span>{node.label}</span>
    </button>
    {expanded && <div role="group">
      {node.children.map((child) => <SidebarMemoryBranch key={child.id} node={child} activeWorkspaceKey={activeWorkspaceKey} describePath={describePath} onOpen={onOpen} />)}
      {node.writePrefix && node.children.length === 0 && <span className="sidebar-memory-tree-empty">No notes</span>}
    </div>}
  </div>;
}

export function MemoryVaultSidebar({ activeWorkspaceKey, onOpen }: {
  activeWorkspaceKey: string;
  onOpen: (workspaceKey: string, path?: string) => void;
}) {
  const [inventory, setInventory] = useState<MemoryVaultFileSummary[]>([]);
  const [directories, setDirectories] = useState<string[]>([]);
  const [workspaces, setWorkspaces] = useState<MemoryWorkspaceSummary[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const response = await fetch(`/api/memory-vault?workspaceKey=${encodeURIComponent(activeWorkspaceKey)}`, { cache: "no-store" });
      const payload = await response.json() as SidebarVaultPayload;
      if (!response.ok) throw new Error(payload.error ?? "Memory Vault could not be loaded.");
      setInventory(payload.inventory ?? []);
      setDirectories(payload.directories ?? []);
      setWorkspaces(payload.workspaces ?? []);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory Vault could not be loaded.");
    } finally {
      setLoading(false);
    }
  }, [activeWorkspaceKey]);

  useEffect(() => {
    const controller = new AbortController();
    void fetch(`/api/memory-vault?workspaceKey=${encodeURIComponent(activeWorkspaceKey)}`, { cache: "no-store", signal: controller.signal })
      .then(async (response) => {
        const payload = await response.json() as SidebarVaultPayload;
        if (!response.ok) throw new Error(payload.error ?? "Memory Vault could not be loaded.");
        setInventory(payload.inventory ?? []);
        setDirectories(payload.directories ?? []);
        setWorkspaces(payload.workspaces ?? []);
        setError(null);
      })
      .catch((reason) => {
        if (reason instanceof DOMException && reason.name === "AbortError") return;
        setError(reason instanceof Error ? reason.message : "Memory Vault could not be loaded.");
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [activeWorkspaceKey]);

  useEffect(() => {
    const refresh = () => void load();
    window.addEventListener("fusion:memory-vault-updated", refresh);
    return () => window.removeEventListener("fusion:memory-vault-updated", refresh);
  }, [load]);

  const describePath = useCallback((path: string) => memoryVaultPathLabel(path, workspaces), [workspaces]);
  const tree = useMemo(() => buildMemoryVaultTree(inventory, directories, workspaces), [directories, inventory, workspaces]);
  const currentLabel = workspaces.find((workspace) => workspace.key === activeWorkspaceKey)?.label ?? "active workspace";

  return <section className="sidebar-panel sidebar-memories" role="tabpanel" aria-label="Memory Vault">
    <header className="sidebar-memory-heading">
      <div><strong>Memory Vault</strong><small>Personal context across connections</small></div>
      <button type="button" onClick={() => onOpen(activeWorkspaceKey)} aria-label="Open Memory Vault editor" title="Open Memory Vault editor"><Maximize2 size={15} /></button>
      <button type="button" onClick={() => void load()} disabled={loading} aria-label="Refresh memories" title="Refresh memories"><RefreshCw className={loading ? "spin" : ""} size={15} /></button>
    </header>
    <div className="sidebar-memory-context"><MemoryStick size={14} /><span>Context target</span><strong>{currentLabel}</strong></div>
    <div className="sidebar-memory-scroll" aria-busy={loading}>
      {loading ? <div className="sidebar-memory-state"><LoaderCircle className="spin" size={17} /> Loading memories…</div> : error ? <div className="sidebar-memory-state error"><span>{error}</span><button type="button" onClick={() => void load()}>Try again</button></div> : <>
        <div className="sidebar-memory-tree" role="tree" aria-label="Memory folders">
          {tree.map((node) => <SidebarMemoryBranch key={node.id} node={node} activeWorkspaceKey={activeWorkspaceKey} describePath={describePath} onOpen={onOpen} />)}
        </div>
      </>}
    </div>
  </section>;
}
