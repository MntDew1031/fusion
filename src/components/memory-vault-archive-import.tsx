"use client";

import { AlertTriangle, ArchiveRestore, ArrowLeft, Check, CheckCircle2, ChevronRight, FileJson, FileText, History, LoaderCircle, RefreshCw, ShieldCheck } from "lucide-react";
import { useMemo, useRef, useState } from "react";
import type { MemoryArchiveImportPreview, MemoryArchiveImportPreviewItem, MemoryArchiveImportResult, MemoryArchiveWorkspaceMapping } from "@/lib/memory-vault-archive-import-types";
import { MAX_MEMORY_ARCHIVE_IMPORT_BYTES } from "@/lib/memory-vault-archive-import-types";
import type { MemoryWorkspaceSummary } from "@/lib/memory-vault-types";
import { memoryVaultPathLabel } from "@/lib/memory-vault-types";

interface MemoryVaultArchiveImportProps {
  readonly workspaces: MemoryWorkspaceSummary[];
  readonly serverSelection?: string;
  readonly onBack: () => void;
  readonly onComplete: () => Promise<void> | void;
}

type ArchivePayload = Partial<MemoryArchiveImportPreview & MemoryArchiveImportResult> & { error?: string };

function objectValue(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function sourceWorkspaceKeys(archive: unknown) {
  const record = objectValue(archive);
  if (!record || record.kind !== "fusion.memory-vault" || record.version !== 1) throw new Error("Choose a Fusion Memory Vault JSON archive (schema version 1).");
  const keys = new Set<string>();
  const configs = Array.isArray(record.workspaceConfigs) ? record.workspaceConfigs : [];
  for (const candidate of configs) {
    const config = objectValue(candidate);
    if (typeof config?.workspaceKey === "string") keys.add(config.workspaceKey);
  }
  const paths = [...(Array.isArray(record.directories) ? record.directories : []),
    ...(Array.isArray(record.documents) ? record.documents.map((candidate) => objectValue(candidate)?.path) : []),
    ...(Array.isArray(record.history) ? record.history.map((candidate) => objectValue(candidate)?.path) : [])];
  for (const candidate of paths) {
    if (typeof candidate !== "string") continue;
    const match = /^workspaces\/([^/]+)(?:\/|$)/.exec(candidate);
    if (match?.[1]) keys.add(match[1]);
  }
  return [...keys].sort((left, right) => left.localeCompare(right));
}

function itemLabel(item: MemoryArchiveImportPreviewItem) {
  if (item.status === "create") return "New note";
  if (item.status === "update") return "Replacement";
  return "Already current";
}

export function MemoryVaultArchiveImport({ workspaces, serverSelection, onBack, onComplete }: MemoryVaultArchiveImportProps) {
  const fileInput = useRef<HTMLInputElement>(null);
  const [archive, setArchive] = useState<unknown>(null);
  const [filename, setFilename] = useState("");
  const [mappings, setMappings] = useState<MemoryArchiveWorkspaceMapping[]>([]);
  const [preview, setPreview] = useState<MemoryArchiveImportPreview | null>(null);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [expanded, setExpanded] = useState<string | null>(null);
  const [importWorkspaceConfigs, setImportWorkspaceConfigs] = useState(false);
  const [importHistory, setImportHistory] = useState(false);
  const [result, setResult] = useState<MemoryArchiveImportResult | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const archiveUrl = serverSelection ? `/api/memory-vault/archive-import?server=${encodeURIComponent(serverSelection)}` : "/api/memory-vault/archive-import";
  const displayPath = (path: string) => serverSelection ? memoryVaultPathLabel(path, workspaces) : path;
  const selectedItems = useMemo(() => preview?.items.filter((item) => selected.has(item.targetPath) && item.status !== "unchanged") ?? [], [preview, selected]);

  const requestPreview = async (nextArchive = archive, nextMappings = mappings) => {
    if (!nextArchive) return;
    setBusy(true); setError(null); setResult(null);
    try {
      const response = await fetch(archiveUrl, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action: "previewArchive", archive: nextArchive, workspaceMappings: nextMappings }) });
      const payload = await response.json() as ArchivePayload;
      if (!response.ok || !payload.planId || !payload.items || !payload.counts) throw new Error(payload.error ?? "The archive could not be previewed.");
      const nextPreview = payload as MemoryArchiveImportPreview;
      setPreview(nextPreview);
      setSelected(new Set(nextPreview.items.filter((item) => item.status === "create").map((item) => item.targetPath)));
      setExpanded(nextPreview.items.find((item) => item.status === "update")?.targetPath ?? null);
      setImportWorkspaceConfigs(false);
      setImportHistory(false);
    } catch (reason) { setError(reason instanceof Error ? reason.message : "The archive could not be previewed."); }
    finally { setBusy(false); }
  };

  const chooseArchive = async (file: File | undefined) => {
    if (!file) return;
    setError(null); setPreview(null); setResult(null);
    if (file.size > MAX_MEMORY_ARCHIVE_IMPORT_BYTES) { setError("The selected archive exceeds the 12.5 MB restore limit."); return; }
    setBusy(true);
    try {
      const parsed = JSON.parse(await file.text()) as unknown;
      const sourceKeys = sourceWorkspaceKeys(parsed);
      const nextMappings = sourceKeys.map((sourceWorkspaceKey) => ({ sourceWorkspaceKey, targetWorkspaceKey: sourceWorkspaceKey }));
      setArchive(parsed); setFilename(file.name); setMappings(nextMappings);
      await requestPreview(parsed, nextMappings);
    } catch (reason) { setError(reason instanceof Error ? reason.message : "The selected archive is not valid JSON."); }
    finally { setBusy(false); if (fileInput.current) fileInput.current.value = ""; }
  };

  const applyArchive = async () => {
    if (!archive || !preview) return;
    setBusy(true); setError(null);
    try {
      const response = await fetch(archiveUrl, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action: "applyArchive", archive, workspaceMappings: mappings, planId: preview.planId, selectedPaths: selectedItems.map((item) => item.targetPath), importWorkspaceConfigs, importHistory }) });
      const payload = await response.json() as ArchivePayload;
      if (!response.ok || payload.imported === undefined) throw new Error(payload.error ?? "The archive could not be restored.");
      setResult(payload as MemoryArchiveImportResult);
      await onComplete();
    } catch (reason) { setError(reason instanceof Error ? reason.message : "The archive could not be restored."); }
    finally { setBusy(false); }
  };

  const updateMapping = (sourceWorkspaceKey: string, targetWorkspaceKey: string) => {
    setMappings((current) => current.map((mapping) => mapping.sourceWorkspaceKey === sourceWorkspaceKey ? { ...mapping, targetWorkspaceKey } : mapping));
    setPreview(null); setSelected(new Set()); setResult(null);
  };

  return <section className="memory-archive-import" aria-labelledby="memory-archive-import-title" aria-busy={busy}>
    <header className="memory-import-header"><button type="button" onClick={onBack} aria-label="Back to Memory Vault"><ArrowLeft size={16} /></button><div><span>Portable migration</span><h3 id="memory-archive-import-title">Restore Memory Vault</h3><code>{filename || "fusion.memory-vault · version 1"}</code></div></header>
    <div className="memory-import-progress" aria-label="Archive restore progress"><span className={archive ? "complete" : "active"}><em>1</em> Choose</span><ChevronRight size={13} /><span className={archive && !result ? "active" : archive ? "complete" : ""}><em>2</em> Review</span><ChevronRight size={13} /><span className={result ? "active" : ""}><em>3</em> Result</span></div>
    {!archive && !result && <div className="memory-import-source"><div><ArchiveRestore size={29} /><strong>Restore a portable Fusion vault</strong><span>Choose a `fusion.memory-vault` JSON archive. Fusion verifies every note and revision before showing a dry-run plan.</span></div><div className="memory-import-source-actions"><button type="button" onClick={() => fileInput.current?.click()} disabled={busy}><FileJson size={16} /> Choose Fusion archive</button></div><p><ShieldCheck size={13} /> Nothing changes until you review workspace destinations, note collisions, settings, and optional history.</p></div>}
    {Boolean(archive) && !result && <div className="memory-archive-review">
      <section className="memory-archive-mapping" aria-labelledby="archive-workspace-mapping-title"><header><div><span>Workspace mapping</span><strong id="archive-workspace-mapping-title">Choose where project memories belong</strong></div><button type="button" onClick={() => void requestPreview()} disabled={busy}><RefreshCw className={busy ? "spin" : ""} size={14} /> Preview plan</button></header>{mappings.length === 0 ? <p>This archive contains only Shared and Handoffs memories.</p> : <div>{mappings.map((mapping, index) => <label key={mapping.sourceWorkspaceKey}><span><strong>{serverSelection ? "Archive workspace " + (index + 1) : mapping.sourceWorkspaceKey}</strong><small>Source workspace</small></span><ChevronRight size={13} /><select aria-label={serverSelection ? "Destination for archive workspace " + (index + 1) : "Destination for " + mapping.sourceWorkspaceKey} value={mapping.targetWorkspaceKey} onChange={(event) => updateMapping(mapping.sourceWorkspaceKey, event.target.value)}><option value={mapping.sourceWorkspaceKey}>{serverSelection ? "Preserve archive workspace" : "Preserve as " + mapping.sourceWorkspaceKey}</option>{workspaces.filter((workspace) => workspace.key !== mapping.sourceWorkspaceKey).map((workspace) => <option key={workspace.key} value={workspace.key}>{workspace.label}{workspace.connected ? "" : " · archived"}</option>)}</select></label>)}</div>}</section>
      {preview ? <><div className="memory-import-counts" aria-label="Archive restore summary"><span className="create"><strong>{preview.counts.create}</strong> new</span><span className="update"><strong>{preview.counts.update}</strong> replace</span><span><strong>{preview.counts.unchanged}</strong> current</span><span><strong>{preview.directories}</strong> folders</span></div><div className="memory-archive-options"><label><input type="checkbox" checked={importWorkspaceConfigs} onChange={(event) => setImportWorkspaceConfigs(event.target.checked)} /><span><strong>Restore agent context settings</strong><small>{preview.workspaceConfigs} workspace configuration{preview.workspaceConfigs === 1 ? "" : "s"}: pins, Shared inclusion, and default write folders</small></span></label><label className={!preview.historyAvailable ? "disabled" : ""}><input type="checkbox" checked={importHistory} disabled={!preview.historyAvailable} onChange={(event) => setImportHistory(event.target.checked)} /><span><strong>Restore version history</strong><small>{preview.historyAvailable ? `${preview.revisions} previous revision${preview.revisions === 1 ? "" : "s"}; removed text can reappear` : "No version history is present in this archive"}</small></span><History size={15} /></label></div><div className="memory-import-list" role="list" aria-label="Archive note review">{preview.items.map((item) => { const selectable = item.status !== "unchanged"; const checked = selected.has(item.targetPath); const open = expanded === item.targetPath; return <div className={`memory-import-item ${item.status} ${checked ? "selected" : ""}`} role="listitem" key={item.targetPath}><div className="memory-import-item-row"><button type="button" className="memory-import-check" disabled={!selectable} aria-pressed={checked} aria-label={`${checked ? "Exclude" : "Include"} ${displayPath(item.targetPath)}`} onClick={() => setSelected((current) => { const next = new Set(current); if (next.has(item.targetPath)) next.delete(item.targetPath); else next.add(item.targetPath); return next; })}>{checked ? <Check size={13} /> : selectable ? <span /> : <CheckCircle2 size={14} />}</button><button type="button" className="memory-import-item-main" onClick={() => setExpanded(open ? null : item.targetPath)} aria-expanded={open}><FileText size={14} /><span><strong>{displayPath(item.targetPath)}</strong><small>{item.sourcePath === item.targetPath ? "Same archive path" : `From ${displayPath(item.sourcePath)}`}</small></span><em>{itemLabel(item)}</em><ChevronRight size={13} /></button></div>{open && <div className="memory-import-diff">{item.status === "update" ? <><section><span>Current Memory note</span><pre>{item.currentExcerpt}</pre></section><section><span>Archive note</span><pre>{item.incomingExcerpt}</pre></section></> : <section><span>Archive note</span><pre>{item.incomingExcerpt}</pre></section>}</div>}</div>; })}</div><footer className="memory-archive-apply"><span>{selectedItems.length} reviewed note{selectedItems.length === 1 ? "" : "s"} selected. Replacements start unchecked.</span><button type="button" onClick={() => void applyArchive()} disabled={busy || (selectedItems.length === 0 && preview.directories === 0 && (!importWorkspaceConfigs || preview.workspaceConfigs === 0))}>{busy ? <LoaderCircle className="spin" size={14} /> : <ArchiveRestore size={14} />} Restore reviewed archive</button></footer></> : <div className="memory-archive-preview-needed"><AlertTriangle size={17} /><span>Workspace mapping changed. Preview the restore plan again before applying it.</span></div>}
    </div>}
    {result && <div className="memory-import-result"><div><CheckCircle2 size={30} /><strong>Memory Vault restored</strong><span>{result.created} created · {result.updated} replaced · {result.revisions} revisions restored</span></div><div className="memory-archive-result-evidence"><span><strong>{result.directories}</strong> folders prepared</span><span><strong>{result.workspaceConfigs}</strong> workspace settings restored</span><span><strong>{result.skipped}</strong> unchanged or unselected</span></div><footer><button type="button" onClick={() => { setArchive(null); setFilename(""); setMappings([]); setPreview(null); setResult(null); setSelected(new Set()); }}>Restore another archive</button><button type="button" className="primary" onClick={onBack}>Return to vault</button></footer></div>}
    {error && <div className="memory-import-error" role="alert"><AlertTriangle size={15} /><span>{error}</span></div>}
    <input ref={fileInput} className="memory-import-input" type="file" accept=".json,application/json" onChange={(event) => void chooseArchive(event.target.files?.[0])} />
  </section>;
}
