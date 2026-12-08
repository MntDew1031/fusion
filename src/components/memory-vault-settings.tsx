"use client";

import {
  ArchiveRestore,
  ArrowLeft,
  ArrowDownLeft,
  ArrowUpRight,
  Check,
  ChevronRight,
  Copy,
  Download,
  FilePlus2,
  FileText,
  Folder,
  FolderPlus,
  History,
  Link2,
  LoaderCircle,
  MemoryStick,
  Orbit,
  RefreshCw,
  RotateCcw,
  Save,
  Search,
  ShieldCheck,
  Trash2,
  Upload,
  X,
} from "lucide-react";
import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";
import {
  DEFAULT_MEMORY_VAULT_CONFIG,
  MAX_MEMORY_VAULT_PINS,
  memoryVaultPathLabel,
  type MemoryVaultConfig,
  type MemoryVaultDocument,
  type MemoryVaultFileSummary,
  type MemoryVaultRevision,
  type MemoryVaultRevisionSummary,
  type MemoryWorkspaceSummary,
} from "@/lib/memory-vault-types";
import { buildMemoryVaultTree } from "@/lib/memory-vault-tree";
import { TreeBranch } from "@/components/memory-vault-tree-branch";
import type { MemoryNoteProvenance, MemoryNoteReference } from "@/lib/memory-galaxy-types";
import { MemoryVaultImport } from "@/components/memory-vault-import";
import { MemoryVaultArchiveImport } from "@/components/memory-vault-archive-import";
import { WorkspaceSidebarMenu } from "@/components/workspace/workspace-sidebar-menu";

type VaultPayload = {
  workspaceKey?: string;
  pinnedLimit?: number;
  inventory?: MemoryVaultFileSummary[];
  directories?: string[];
  config?: MemoryVaultConfig;
  document?: MemoryVaultDocument;
  workspaces?: MemoryWorkspaceSummary[];
  provenance?: MemoryNoteProvenance;
  history?: MemoryVaultRevisionSummary[];
  revision?: MemoryVaultRevision;
  error?: string;
};

function revisionReasonLabel(reason: MemoryVaultRevisionSummary["reason"]) {
  if (reason === "delete") return "Before delete";
  if (reason === "restore") return "Before restore";
  return "Before edit";
}

function ProvenanceList({ title, icon, memories, onOpen, describePath = (path) => path }: {
  title: string;
  icon: ReactNode;
  memories: MemoryNoteReference[];
  onOpen: (path: string) => void;
  describePath?: (path: string) => string;
}) {
  return <section>
    <header>{icon}<span>{title}</span><em>{memories.length}</em></header>
    {memories.length > 0 ? <div>{memories.map((memory) => <button type="button" key={memory.path} onClick={() => onOpen(memory.path)} title={describePath(memory.path)}>
      <FileText size={13} />
      <span><strong>{memory.label}</strong><small>{describePath(memory.path)}</small></span>
      <ChevronRight size={13} />
    </button>)}</div> : <p>No connected notes.</p>}
  </section>;
}

function MemoryRevisionHistory({ history, selected, loading, revisionLoading, busy, restoreArmed, deleted, onOpen, onSelect, onRestore }: {
  history: MemoryVaultRevisionSummary[];
  selected: MemoryVaultRevision | null;
  loading: boolean;
  revisionLoading: boolean;
  busy: boolean;
  restoreArmed: string | null;
  deleted?: boolean;
  onOpen: () => void;
  onSelect: (revision: MemoryVaultRevisionSummary) => void;
  onRestore: (revision: MemoryVaultRevision) => void;
}) {
  return <details className="memory-note-history" open={deleted || undefined} onToggle={(event) => { if (event.currentTarget.open) onOpen(); }}>
    <summary><History size={14} /><span>Version history</span><em>{history.length}</em><ChevronRight size={13} /></summary>
    <div className={selected ? "has-preview" : ""}>
      <div className="memory-history-list" role="list" aria-busy={loading}>
        {loading ? <span className="memory-history-state"><LoaderCircle className="spin" size={14} /> Loading history…</span> : history.length === 0 ? <span className="memory-history-state">No earlier versions yet.</span> : history.map((revision) => <button type="button" role="listitem" key={revision.id} className={selected?.id === revision.id ? "selected" : ""} onClick={() => onSelect(revision)}>
          <RotateCcw size={13} />
          <span><strong>{revisionReasonLabel(revision.reason)}</strong><small>{new Date(revision.createdAt).toLocaleString()} · {Math.max(1, Math.ceil(revision.size / 1024))} KB</small></span>
          <ChevronRight size={13} />
        </button>)}
      </div>
      {selected && <section className="memory-history-preview" aria-busy={revisionLoading}>
        <header><span>{revisionReasonLabel(selected.reason)}</span><time dateTime={new Date(selected.createdAt).toISOString()}>{new Date(selected.createdAt).toLocaleString()}</time></header>
        <pre>{selected.content}</pre>
        <footer><span>Restoring preserves the current version in history.</span><button type="button" className={restoreArmed === selected.id ? "armed" : ""} disabled={busy || revisionLoading} onClick={() => onRestore(selected)}>{busy ? <LoaderCircle className="spin" size={13} /> : <RotateCcw size={13} />} {restoreArmed === selected.id ? "Confirm restore" : deleted ? "Recover this version" : "Restore this version"}</button></footer>
      </section>}
    </div>
  </details>;
}

export function MemoryVaultPane({ codeWorkspaceEnabled, workspaceKey, serverSelection, initialPath, sidebarTarget, onClose, onOpenTree, onChooseNote, onOpenGalaxy }: {
  codeWorkspaceEnabled: boolean;
  workspaceKey: string;
  serverSelection?: string;
  initialPath?: string | null;
  sidebarTarget: HTMLDivElement | null;
  onClose: () => void;
  onOpenTree: () => void;
  onChooseNote: () => void;
  onOpenGalaxy: () => void;
}) {
  const [inventory, setInventory] = useState<MemoryVaultFileSummary[]>([]);
  const [directories, setDirectories] = useState<string[]>([]);
  const [workspaces, setWorkspaces] = useState<MemoryWorkspaceSummary[]>([]);
  const [pinWorkspaceKey, setPinWorkspaceKey] = useState(workspaceKey);
  const [config, setConfig] = useState<MemoryVaultConfig>(DEFAULT_MEMORY_VAULT_CONFIG);
  const [pinnedLimit, setPinnedLimit] = useState(MAX_MEMORY_VAULT_PINS);
  const [query, setQuery] = useState("");
  const [selectedFolder, setSelectedFolder] = useState(`workspaces/${workspaceKey}`);
  const [selectedPath, setSelectedPath] = useState<string | null>(null);
  const [document, setDocument] = useState<MemoryVaultDocument | null>(null);
  const [provenance, setProvenance] = useState<MemoryNoteProvenance | null>(null);
  const [history, setHistory] = useState<MemoryVaultRevisionSummary[]>([]);
  const [historyRevision, setHistoryRevision] = useState<MemoryVaultRevision | null>(null);
  const [historyLoadedPath, setHistoryLoadedPath] = useState<string | null>(null);
  const [historyLoading, setHistoryLoading] = useState(false);
  const [revisionLoading, setRevisionLoading] = useState(false);
  const [restoreArmed, setRestoreArmed] = useState<string | null>(null);
  const [recoverPath, setRecoverPath] = useState<string | null>(null);
  const [draft, setDraft] = useState("");
  const [newPath, setNewPath] = useState("");
  const [creating, setCreating] = useState<"file" | "folder" | null>(null);
  const [busy, setBusy] = useState(false);
  const [loading, setLoading] = useState(true);
  const [deleteArmed, setDeleteArmed] = useState(false);
  const [folderDeleteArmed, setFolderDeleteArmed] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [citationCopied, setCitationCopied] = useState(false);
  const [importOpen, setImportOpen] = useState(false);
  const [archiveImportOpen, setArchiveImportOpen] = useState(false);
  const [exportOpen, setExportOpen] = useState(false);
  const [includeExportHistory, setIncludeExportHistory] = useState(false);
  const openedInitialPath = useRef<string | null>(null);
  const scoped = !codeWorkspaceEnabled;
  const allServers = scoped && serverSelection === "all";
  const baseUrl = "/api/memory-vault";
  const vaultUrl = scoped && serverSelection ? `${baseUrl}?server=${encodeURIComponent(serverSelection)}` : baseUrl;
  const vaultRead = scoped ? `${vaultUrl}${vaultUrl === baseUrl ? "?" : "&"}`
    : `${baseUrl}?workspaceKey=${encodeURIComponent(pinWorkspaceKey)}&`;
  const loadedScope = useRef(false);

  const loadVault = useCallback(async (signal?: AbortSignal) => {
    if (signal?.aborted) return;
    try {
      const response = await fetch(vaultRead, { cache: "no-store", signal });
      const payload = await response.json() as VaultPayload;
      if (!response.ok) throw new Error(payload.error ?? "Memory Vault could not be loaded.");
      if (signal?.aborted) return;
      setInventory(payload.inventory ?? []);
      setDirectories(payload.directories ?? []);
      setWorkspaces(payload.workspaces ?? []);
      setConfig(payload.config ?? DEFAULT_MEMORY_VAULT_CONFIG);
      setPinnedLimit(payload.pinnedLimit ?? MAX_MEMORY_VAULT_PINS);
      if (scoped && payload.workspaceKey) {
        setPinWorkspaceKey(payload.workspaceKey);
        if (!loadedScope.current) {
          loadedScope.current = true;
          if (!openedInitialPath.current) setSelectedFolder(allServers ? "shared" : `workspaces/${payload.workspaceKey}`);
        }
      }
      setError(null);
    } catch (reason) {
      if (!signal?.aborted) setError(reason instanceof Error ? reason.message : "Memory Vault could not be loaded.");
    } finally {
      if (!signal?.aborted) setLoading(false);
    }
  }, [allServers, scoped, vaultRead]);

  useEffect(() => {
    const controller = new AbortController();
    const refresh = (event: Event) => {
      if (event instanceof CustomEvent && event.detail === "connected-servers") void loadVault(controller.signal);
    };
    queueMicrotask(() => void loadVault(controller.signal));
    window.addEventListener("fusion:memory-vault-updated", refresh);
    return () => {
      controller.abort();
      window.removeEventListener("fusion:memory-vault-updated", refresh);
    };
  }, [loadVault]);

  const describePath = useCallback((path: string) => memoryVaultPathLabel(path, workspaces), [workspaces]);
  const pinWorkspaceLabel = allServers ? "All servers" : describePath(`workspaces/${pinWorkspaceKey}`);
  const tree = useMemo(() => buildMemoryVaultTree(inventory, query ? [] : directories, workspaces, query, scoped), [directories, inventory, query, scoped, workspaces]);

  const resetHistory = useCallback(() => {
    setHistory([]);
    setHistoryRevision(null);
    setHistoryLoadedPath(null);
    setRestoreArmed(null);
  }, []);

  const loadHistory = useCallback(async (filePath: string, force = false) => {
    if (!force && historyLoadedPath === filePath) return;
    setHistoryLoading(true);
    setError(null);
    try {
      const response = await fetch(`${vaultRead}path=${encodeURIComponent(filePath)}&view=history`, { cache: "no-store" });
      const payload = await response.json() as VaultPayload;
      if (!response.ok) throw new Error(payload.error ?? "Memory history could not be loaded.");
      setHistory(payload.history ?? []);
      setHistoryLoadedPath(filePath);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory history could not be loaded.");
    } finally {
      setHistoryLoading(false);
    }
  }, [historyLoadedPath, vaultRead]);

  const openHistoryRevision = useCallback(async (filePath: string, revision: MemoryVaultRevisionSummary) => {
    setRevisionLoading(true);
    setRestoreArmed(null);
    setError(null);
    try {
      const response = await fetch(`${vaultRead}path=${encodeURIComponent(filePath)}&view=history&revisionId=${encodeURIComponent(revision.id)}`, { cache: "no-store" });
      const payload = await response.json() as VaultPayload;
      if (!response.ok || !payload.revision) throw new Error(payload.error ?? "Memory version could not be opened.");
      setHistoryRevision(payload.revision);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory version could not be opened.");
    } finally {
      setRevisionLoading(false);
    }
  }, [vaultRead]);

  const openDocument = useCallback(async (filePath: string, options: { preserveHistory?: boolean } = {}) => {
    setBusy(true);
    setError(null);
    setDeleteArmed(false);
    setRecoverPath(null);
    if (!options.preserveHistory) resetHistory();
    try {
      const response = await fetch(`${vaultRead}path=${encodeURIComponent(filePath)}&view=provenance`, { cache: "no-store" });
      const payload = await response.json() as VaultPayload;
      if (!response.ok || !payload.document) throw new Error(payload.error ?? "Memory note could not be opened.");
      setSelectedPath(payload.document.path);
      setSelectedFolder(payload.document.path.split("/").slice(0, -1).join("/"));
      setDocument(payload.document);
      setProvenance(payload.provenance ?? null);
      setDraft(payload.document.content);
      setCreating(null);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory note could not be opened.");
    } finally {
      setBusy(false);
    }
  }, [vaultRead, resetHistory]);

  useEffect(() => {
    if (!initialPath || openedInitialPath.current === initialPath) return;
    openedInitialPath.current = initialPath;
    void openDocument(initialPath);
  }, [initialPath, openDocument]);

  const beginCreate = (kind: "file" | "folder") => {
    if (scoped && (loading || allServers)) return;
    setImportOpen(false);
    setCreating(kind);
    setSelectedPath(null);
    setDocument(null);
    setProvenance(null);
    setRecoverPath(null);
    resetHistory();
    setNewPath(`${selectedFolder}/${kind === "file" ? "memory.md" : "folder"}`);
    setDraft(kind === "file" ? "# Memory\n\n" : "");
    setDeleteArmed(false);
    setError(null);
    setNotice(null);
  };

  const saveDocument = async () => {
    const filePath = creating === "file" ? newPath.trim() : document?.path;
    if (!filePath) return;
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      const response = await fetch(vaultUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "write", path: filePath, content: draft, mode: creating === "file" ? "create" : "overwrite", expectedHash: document?.hash }),
      });
      const payload = await response.json() as VaultPayload;
      if (!response.ok || !payload.document) throw new Error(payload.error ?? "Memory note could not be saved.");
      setDocument(payload.document);
      setSelectedPath(payload.document.path);
      setSelectedFolder(payload.document.path.split("/").slice(0, -1).join("/"));
      setCreating(null);
      setNotice("Memory note saved. Agents can read and update it immediately.");
      await loadVault();
      await openDocument(payload.document.path, { preserveHistory: true });
      await loadHistory(payload.document.path, true);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory note could not be saved.");
    } finally {
      setBusy(false);
    }
  };

  const createFolder = async () => {
    if (!newPath.trim()) return;
    setBusy(true);
    setError(null);
    try {
      const response = await fetch(vaultUrl, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action: "createDirectory", path: newPath.trim() }) });
      const payload = await response.json() as VaultPayload;
      if (!response.ok) throw new Error(payload.error ?? "Memory folder could not be created.");
      setSelectedFolder(newPath.trim());
      setCreating(null);
      setNotice("Memory folder created.");
      await loadVault();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory folder could not be created.");
    } finally {
      setBusy(false);
    }
  };

  const deleteFolder = async () => {
    if (!directories.includes(selectedFolder)) return;
    if (!folderDeleteArmed) { setFolderDeleteArmed(true); return; }
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      const response = await fetch(vaultUrl, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action: "deleteDirectory", path: selectedFolder }) });
      const payload = await response.json() as VaultPayload;
      if (!response.ok) throw new Error(payload.error ?? "Memory folder could not be deleted.");
      const parent = selectedFolder.split("/").slice(0, -1).join("/");
      setSelectedFolder(parent);
      setFolderDeleteArmed(false);
      setNotice("Empty memory folder deleted. Any workspace using it was reset to its own memory root.");
      await loadVault();
      window.dispatchEvent(new CustomEvent("fusion:memory-vault-updated"));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory folder could not be deleted.");
    } finally {
      setBusy(false);
    }
  };

  const deleteDocument = async () => {
    if (!document) return;
    if (!deleteArmed) { setDeleteArmed(true); return; }
    setBusy(true);
    setError(null);
    try {
      const response = await fetch(vaultUrl, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action: "delete", path: document.path, expectedHash: document.hash }) });
      const payload = await response.json() as VaultPayload;
      if (!response.ok) throw new Error(payload.error ?? "Memory note could not be deleted.");
      const deletedPath = document.path;
      setDocument(null); setSelectedPath(null); setDraft(""); setDeleteArmed(false);
      setProvenance(null);
      setRecoverPath(deletedPath);
      setHistoryRevision(null);
      setRestoreArmed(null);
      setNotice("Memory note removed. Its saved versions remain available for recovery below.");
      await loadVault();
      await loadHistory(deletedPath, true);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory note could not be deleted.");
    } finally {
      setBusy(false);
    }
  };

  const restoreRevision = async (revision: MemoryVaultRevision) => {
    const filePath = recoverPath ?? document?.path;
    if (!filePath) return;
    if (restoreArmed !== revision.id) {
      setRestoreArmed(revision.id);
      return;
    }
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      const response = await fetch(vaultUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "restore", path: filePath, revisionId: revision.id, expectedHash: document?.hash }),
      });
      const payload = await response.json() as VaultPayload;
      if (!response.ok || !payload.document) throw new Error(payload.error ?? "Memory version could not be restored.");
      setRecoverPath(null);
      setNotice("Memory version restored. The version it replaced is still available in history.");
      await loadVault();
      await openDocument(payload.document.path, { preserveHistory: true });
      await loadHistory(payload.document.path, true);
    } catch (reason) {
      setRestoreArmed(null);
      setError(reason instanceof Error ? reason.message : "Memory version could not be restored.");
    } finally {
      setBusy(false);
    }
  };

  const saveConfig = async (next: MemoryVaultConfig) => {
    if (allServers) return;
    setBusy(true); setError(null);
    try {
      const response = await fetch(vaultUrl, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action: "configure", workspaceKey: pinWorkspaceKey, config: next }) });
      const payload = await response.json() as VaultPayload;
      if (!response.ok || !payload.config) throw new Error(payload.error ?? "Memory context could not be updated.");
      setConfig(payload.config); setNotice(`Memory settings updated for ${pinWorkspaceLabel}.`);
      setPinnedLimit(payload.pinnedLimit ?? MAX_MEMORY_VAULT_PINS);
      window.dispatchEvent(new CustomEvent("fusion:memory-vault-updated"));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory context could not be updated.");
    } finally { setBusy(false); }
  };

  const togglePinned = (filePath: string) => {
    if (!pinnedLimit) return;
    const selectedPaths = config.selectedPaths.includes(filePath) ? config.selectedPaths.filter((candidate) => candidate !== filePath) : [...config.selectedPaths, filePath].slice(-pinnedLimit);
    void saveConfig({ ...config, selectedPaths });
  };

  const copyCitation = async () => {
    if (!document) return;
    try {
      await navigator.clipboard.writeText(`[Memory: ${document.path}]`);
      setCitationCopied(true);
      window.setTimeout(() => setCitationCopied(false), 1_500);
    } catch {
      setError("The citation could not be copied. Copy the exact note path shown above instead.");
    }
  };

  const downloadExport = async () => {
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      const response = await fetch("/api/memory-vault/export", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ includeHistory: includeExportHistory }),
      });
      if (!response.ok) {
        const payload = await response.json() as { error?: string };
        throw new Error(payload.error ?? "Memory Vault could not be exported.");
      }
      const blob = await response.blob();
      const disposition = response.headers.get("Content-Disposition") ?? "";
      const filename = disposition.match(/filename="([^"]+)"/)?.[1] ?? `fusion-memory-vault-${new Date().toISOString().slice(0, 10)}.json`;
      const url = URL.createObjectURL(blob);
      const anchor = window.document.createElement("a");
      anchor.href = url;
      anchor.download = filename;
      anchor.click();
      URL.revokeObjectURL(url);
      setNotice(`Portable Memory Vault downloaded${includeExportHistory ? " with version history" : ""}.`);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory Vault could not be exported.");
    } finally { setBusy(false); }
  };

  const canDeleteSelectedFolder = directories.includes(selectedFolder);
  const selectedFolderLabel = describePath(selectedFolder);
  const displayPath = scoped ? describePath : (path: string) => path;
  const canCreate = !scoped || (!loading && !allServers);

  const openTransfer = (action: "import" | "restore" | "export") => {
    setImportOpen(action === "import");
    setArchiveImportOpen(action === "restore");
    setExportOpen(action === "export");
    setCreating(null);
    setDocument(null);
    setRecoverPath(null);
    setSelectedPath(null);
    if (!codeWorkspaceEnabled) onChooseNote();
  };

  return <section className="memory-vault-settings memory-vault-pane" aria-labelledby="memory-vault-title">
      <header className="settings-header">
        {codeWorkspaceEnabled && <button type="button" onClick={onOpenTree} aria-label="Back to memory folders" title="Show memory folders"><Folder size={17} /></button>}
        <h2 id="memory-vault-title" className={codeWorkspaceEnabled ? undefined : "sr-only"}>Memory Vault</h2>
        <div className="memory-pane-actions">
          <button type="button" disabled={!canCreate} onClick={() => beginCreate("file")} aria-label={`New Markdown note in ${selectedFolderLabel}`} title="New Markdown note"><FilePlus2 size={15} /></button>
          <button type="button" disabled={!canCreate} onClick={() => beginCreate("folder")} aria-label={`New folder in ${selectedFolderLabel}`} title="New folder"><FolderPlus size={15} /></button>
          {codeWorkspaceEnabled && <>
            <button type="button" onClick={() => openTransfer("import")} aria-label={`Import Markdown into ${selectedFolderLabel}`} title="Import Markdown"><Upload size={15} /></button>
            <button type="button" onClick={() => openTransfer("restore")} aria-label="Restore portable Memory Vault archive" title="Restore Memory Vault archive"><ArchiveRestore size={15} /></button>
            <button type="button" onClick={() => openTransfer("export")} aria-label="Export Memory Vault" title="Export Memory Vault"><Download size={15} /></button>
          </>}
        </div>
        <button type="button" onClick={onClose} aria-label="Close Memory Vault"><X size={18} /></button>
      </header>
      {sidebarTarget && createPortal(
        <aside className="memory-vault-browser">
          {!codeWorkspaceEnabled && <div className="sidebar-vault-header">
            <p>These notes are stored on this server.</p>
            <div className="sidebar-mini-actions">
              <button type="button" onClick={onOpenGalaxy} aria-label="Memory Galaxy" title="Memory Galaxy"><Orbit size={15} /></button>
              <WorkspaceSidebarMenu label="Memory Vault options" items={[
                ...(!allServers ? [{ label: "Import Markdown", icon: <Upload size={15} />, onSelect: () => openTransfer("import") }] : []),
                { label: "Restore portable Memory Vault archive", icon: <ArchiveRestore size={15} />, onSelect: () => openTransfer("restore") },
                { label: "Export Memory Vault", icon: <Download size={15} />, onSelect: () => openTransfer("export") },
              ]} />
            </div>
          </div>}
          <div className="memory-context-target">
            {codeWorkspaceEnabled && <><label htmlFor="memory-context-workspace">Automatic context for</label>
              <select id="memory-context-workspace" value={pinWorkspaceKey} onChange={(event) => setPinWorkspaceKey(event.target.value)}>{workspaces.map((workspace) => <option key={workspace.key} value={workspace.key}>{workspace.label}</option>)}</select></>}
            <label className="memory-shared-toggle"><input type="checkbox" disabled={allServers || loading} checked={config.includeShared} onChange={(event) => void saveConfig({ ...config, includeShared: event.target.checked })} /><span><strong>Include pinned Shared notes</strong><small>Only pinned notes enter the agent prompt.</small></span></label>
          </div>
          <div className="memory-browser-tools">
            <label><Search size={14} /><input value={query} onChange={(event) => setQuery(event.target.value)} placeholder="Filter notes" aria-label="Filter memory notes" /></label>
            <button type="button" onClick={() => { setLoading(true); void loadVault(); }} disabled={loading} aria-label="Refresh Memory Vault" title="Refresh Memory Vault"><RefreshCw className={loading ? "spin" : ""} size={15} /></button>
          </div>
          <div className="memory-selected-folder"><Folder size={13} /><span>{selectedFolderLabel}</span></div>
          <div className="memory-tree" role="tree" aria-label="Memory Vault folders" aria-busy={loading}>
            {loading ? <div className="memory-empty"><LoaderCircle className="spin" size={17} /> Loading your vault…</div> : tree.map((node) => <TreeBranch key={node.id} node={node} selectedPath={selectedPath} selectedFolder={selectedFolder} pinnedPaths={config.selectedPaths} pinWorkspaceKey={scoped ? undefined : pinWorkspaceKey} pinWorkspaceLabel={pinWorkspaceLabel} describePath={describePath} onOpen={(path) => { onChooseNote(); void openDocument(path); }} onSelectFolder={(prefix) => { setSelectedFolder(prefix); setCreating(null); setDocument(null); setProvenance(null); setRecoverPath(null); resetHistory(); setSelectedPath(null); setFolderDeleteArmed(false); }} onTogglePin={allServers || !pinnedLimit ? undefined : togglePinned} />)}
          </div>
        </aside>,
        sidebarTarget,
      )}
      <div className="memory-vault-body">
        <section className="memory-document-panel" aria-label="Memory editor">
          {importOpen ? <MemoryVaultImport destination={selectedFolder} describePath={displayPath} serverSelection={serverSelection} onBack={() => setImportOpen(false)} onComplete={async () => { await loadVault(); window.dispatchEvent(new CustomEvent("fusion:memory-vault-updated")); }} /> : archiveImportOpen ? <MemoryVaultArchiveImport workspaces={workspaces} serverSelection={serverSelection} onBack={() => setArchiveImportOpen(false)} onComplete={async () => { await loadVault(); window.dispatchEvent(new CustomEvent("fusion:memory-vault-updated")); }} /> : exportOpen ? <section className="memory-export-panel">
            <header><button type="button" aria-label="Back to Memory Vault" onClick={() => setExportOpen(false)}><ArrowLeft size={16} /></button><div><span>Portable backup</span><h3>Export Memory Vault</h3></div></header>
            <div className="memory-export-intro"><Download size={24} /><strong>Your context, in a readable archive</strong><span>Download a versioned Fusion JSON file containing the current vault for this signed-in identity.</span></div>
            <div className="memory-export-scope">
              <div><Check size={15} /><span><strong>Current notes and folders</strong><small>{inventory.length} note{inventory.length === 1 ? "" : "s"} and {directories.length} explicit folder{directories.length === 1 ? "" : "s"}</small></span><em>Included</em></div>
              <div><Check size={15} /><span><strong>Agent context settings</strong><small>Pinned notes and default write folders for every workspace</small></span><em>Included</em></div>
              <label><input type="checkbox" checked={includeExportHistory} onChange={(event) => setIncludeExportHistory(event.target.checked)} /><span><strong>Include version history</strong><small>Add overwritten, restored, and deleted-note revisions. This can reveal content you removed.</small></span><em>Optional</em></label>
            </div>
            <div className="memory-export-privacy"><ShieldCheck size={17} /><span><strong>Identity-isolated export</strong><small>Credentials, provider keys, connection secrets, owner identifiers, and hidden runtime files are never included.</small></span></div>
            <footer><span>Maximum portable archive size: 12 MB</span><button type="button" onClick={() => void downloadExport()} disabled={busy}>{busy ? <LoaderCircle className="spin" size={14} /> : <Download size={14} />} Download .json</button></footer>
          </section> : creating || document || recoverPath ? <>
            <div className="memory-document-header">
              <div><span>{recoverPath ? "Deleted memory note" : creating === "folder" ? "New folder" : creating === "file" ? "New Markdown note" : "Editing Markdown note"}</span>{creating ? <input value={scoped ? newPath.slice(selectedFolder.length + 1) : newPath} onChange={(event) => setNewPath(scoped ? `${selectedFolder}/${event.target.value}` : event.target.value)} aria-label={creating === "folder" ? "Memory folder path" : "Memory note path"} spellCheck={false} /> : <code>{displayPath(recoverPath ?? document?.path ?? "")}</code>}</div>
              {!creating && document && <div className="memory-document-header-actions"><button type="button" className="memory-copy-citation" onClick={() => void copyCitation()} disabled={busy}>{citationCopied ? <Check size={14} /> : <Copy size={14} />} {citationCopied ? "Copied" : "Copy citation"}</button><button type="button" className={deleteArmed ? "danger armed" : "danger"} onClick={() => void deleteDocument()} disabled={busy}>{deleteArmed ? "Confirm delete" : <><Trash2 size={14} /> Delete</>}</button></div>}
            </div>
            {recoverPath ? <div className="memory-deleted-recovery"><div><History size={26} /><strong>Recover a deleted note</strong><span>The note is no longer active, but Fusion preserved its last content. Choose a version below to recreate <code>{displayPath(recoverPath)}</code>.</span></div><MemoryRevisionHistory history={history} selected={historyRevision} loading={historyLoading} revisionLoading={revisionLoading} busy={busy} restoreArmed={restoreArmed} deleted onOpen={() => void loadHistory(recoverPath)} onSelect={(revision) => void openHistoryRevision(recoverPath, revision)} onRestore={(revision) => void restoreRevision(revision)} /></div> : creating === "folder" ? <div className="memory-folder-create"><FolderPlus size={28} /><strong>Create a real folder</strong><span>Folders can contain more folders and Markdown notes. Agent writes create missing parent folders automatically.</span><button type="button" onClick={() => void createFolder()} disabled={busy || !newPath.trim()}>{busy ? <LoaderCircle className="spin" size={14} /> : <FolderPlus size={14} />} Create folder</button></div> : <><textarea value={draft} onChange={(event) => setDraft(event.target.value)} aria-label="Memory note content" spellCheck={false} placeholder="# Durable context" /><div className="memory-document-actions"><span>{draft.length.toLocaleString()} characters · Markdown is stored as a real .md file</span><button type="button" onClick={() => void saveDocument()} disabled={busy || !draft.trim() || (creating === "file" && !newPath.trim())}>{busy ? <LoaderCircle className="spin" size={14} /> : <Save size={14} />} Save note</button></div>{!creating && document && <><details className="memory-note-provenance" open><summary><Link2 size={14} /><span>Connected memories</span><em>{(provenance?.incoming.length ?? 0) + (provenance?.outgoing.length ?? 0)}</em><ChevronRight size={13} /></summary><div><ProvenanceList title="References" icon={<ArrowUpRight size={13} />} memories={provenance?.outgoing ?? []} describePath={displayPath} onOpen={(path) => void openDocument(path)} /><ProvenanceList title="Backlinks" icon={<ArrowDownLeft size={13} />} memories={provenance?.incoming ?? []} describePath={displayPath} onOpen={(path) => void openDocument(path)} /></div>{provenance?.truncated && <footer>Backlinks are partial because link parsing reached its responsive content budget.</footer>}</details><MemoryRevisionHistory history={history} selected={historyRevision} loading={historyLoading} revisionLoading={revisionLoading} busy={busy} restoreArmed={restoreArmed} onOpen={() => void loadHistory(document.path)} onSelect={(revision) => void openHistoryRevision(document.path, revision)} onRestore={(revision) => void restoreRevision(revision)} /></>}</>}
          </> : allServers ? <div className="memory-editor-empty"><MemoryStick size={25} /><strong>All servers</strong><span>Select a server to change automatic context or create notes.</span></div> : <div className="memory-editor-empty">
            <MemoryStick size={25} /><strong>Agent default folder</strong>
            <span>{describePath(config.defaultWriteFolder ?? `workspaces/${pinWorkspaceKey}`)}</span>
            <span>Change the default in Connected servers. New notes you create here go in {selectedFolderLabel}.</span>
            <div>
              <button type="button" disabled={!canCreate} onClick={() => beginCreate("file")}><FilePlus2 size={14} /> New note</button>
              <button type="button" disabled={!canCreate} onClick={() => beginCreate("folder")}><FolderPlus size={14} /> New folder</button>
              {canDeleteSelectedFolder && <button type="button" className={folderDeleteArmed ? "memory-delete-folder armed" : "memory-delete-folder"} disabled={busy} onClick={() => void deleteFolder()}><Trash2 size={14} /> {folderDeleteArmed ? "Confirm empty-folder delete" : "Delete empty folder"}</button>}
            </div>
          </div>}
        </section>
      </div>
      {(error || notice) && <div className={`memory-vault-feedback ${error ? "error" : "success"}`} role={error ? "alert" : "status"}>{error ?? notice}</div>}
      <footer className="settings-footer"><span>{allServers ? "Select a server to change automatic context." : `${config.selectedPaths.length} of ${pinnedLimit} notes pinned for ${pinWorkspaceLabel} · 32 KB automatic context budget`}</span></footer>
    </section>;
}
