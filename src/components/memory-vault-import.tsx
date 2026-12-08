"use client";

import {
  AlertTriangle,
  ArrowLeft,
  Check,
  CheckCircle2,
  ChevronRight,
  FileText,
  Files,
  FolderOpen,
  LoaderCircle,
  RefreshCw,
  Upload,
  XCircle,
} from "lucide-react";
import { useMemo, useRef, useState } from "react";
import {
  MAX_MEMORY_IMPORT_ENTRIES,
  MAX_MEMORY_IMPORT_FILE_BYTES,
  type MemoryImportApplyResult,
  type MemoryImportEntry,
  type MemoryImportPreview,
  type MemoryImportPreviewItem,
} from "@/lib/memory-vault-import-types";

interface MemoryVaultImportProps {
  readonly destination: string;
  readonly describePath?: (path: string) => string;
  readonly serverSelection?: string;
  readonly onBack: () => void;
  readonly onComplete: () => Promise<void> | void;
}

type ImportPayload = Partial<MemoryImportPreview & MemoryImportApplyResult> & { error?: string };

function relativeSourcePath(file: File, stripRoot: string | null) {
  const supplied = file.webkitRelativePath || file.name;
  return stripRoot && supplied.startsWith(`${stripRoot}/`) ? supplied.slice(stripRoot.length + 1) : supplied;
}

function sourceRoot(files: File[]) {
  if (files.length === 0) return null;
  const roots = files.map((file) => file.webkitRelativePath.split("/")[0]).filter(Boolean);
  return roots.length === files.length && new Set(roots).size === 1 ? roots[0]! : null;
}

function statusCopy(item: MemoryImportPreviewItem) {
  if (item.status === "create") return "New note";
  if (item.status === "update") return "Changes found";
  if (item.status === "unchanged") return "Already current";
  return "Cannot import";
}

export function MemoryVaultImport({ destination, describePath = (path) => path, serverSelection, onBack, onComplete }: MemoryVaultImportProps) {
  const filesInput = useRef<HTMLInputElement>(null);
  const folderInput = useRef<HTMLInputElement>(null);
  const [entries, setEntries] = useState<MemoryImportEntry[]>([]);
  const [sourceLabel, setSourceLabel] = useState("Selected Markdown");
  const [preview, setPreview] = useState<MemoryImportPreview | null>(null);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [expanded, setExpanded] = useState<string | null>(null);
  const [result, setResult] = useState<MemoryImportApplyResult | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const importUrl = serverSelection ? `/api/memory-vault/import?server=${encodeURIComponent(serverSelection)}` : "/api/memory-vault/import";

  const entryByRelativePath = useMemo(() => new Map(entries.map((entry) => [entry.relativePath, entry])), [entries]);
  const selectedItems = useMemo(() => preview?.items.filter((item) => item.targetPath && selected.has(item.targetPath) && (item.status === "create" || item.status === "update")) ?? [], [preview, selected]);

  const chooseFolder = () => {
    folderInput.current?.setAttribute("webkitdirectory", "");
    folderInput.current?.click();
  };

  const readFiles = async (fileList: FileList | null) => {
    const files = Array.from(fileList ?? []);
    if (files.length === 0) return;
    if (files.length > MAX_MEMORY_IMPORT_ENTRIES) {
      setError(`Select at most ${MAX_MEMORY_IMPORT_ENTRIES} files per reviewed import.`);
      if (filesInput.current) filesInput.current.value = "";
      if (folderInput.current) folderInput.current.value = "";
      return;
    }
    setBusy(true);
    setError(null);
    setPreview(null);
    setResult(null);
    try {
      const root = sourceRoot(files);
      const nextEntries = await Promise.all(files.map(async (file): Promise<MemoryImportEntry> => {
        const shouldRead = /\.md$/i.test(file.name) && file.size <= MAX_MEMORY_IMPORT_FILE_BYTES;
        return {
          relativePath: relativeSourcePath(file, root),
          content: shouldRead ? await file.text() : "",
          sourceSize: file.size,
          sourceModifiedAt: file.lastModified,
        };
      }));
      setEntries(nextEntries);
      setSourceLabel(root || (files.length === 1 ? files[0]!.name : `${files.length} selected files`));
      await requestPreview(nextEntries, root || (files.length === 1 ? files[0]!.name : `${files.length} selected files`));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "The selected files could not be read.");
    } finally {
      setBusy(false);
      if (filesInput.current) filesInput.current.value = "";
      if (folderInput.current) folderInput.current.value = "";
    }
  };

  const requestPreview = async (nextEntries = entries, nextSourceLabel = sourceLabel) => {
    if (nextEntries.length === 0) return;
    setBusy(true);
    setError(null);
    setResult(null);
    try {
      const response = await fetch(importUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "previewImport", sourceLabel: nextSourceLabel, destination, entries: nextEntries }),
      });
      const payload = await response.json() as ImportPayload;
      if (!response.ok || !payload.items || !payload.counts || payload.totalBytes === undefined) throw new Error(payload.error ?? "The Memory import could not be previewed.");
      const nextPreview = payload as MemoryImportPreview;
      setPreview(nextPreview);
      setSelected(new Set(nextPreview.items.filter((item) => item.status === "create" && item.targetPath).map((item) => item.targetPath!)));
      setExpanded(nextPreview.items.find((item) => item.status === "update")?.targetPath ?? null);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "The Memory import could not be previewed.");
    } finally {
      setBusy(false);
    }
  };

  const toggleSelected = (item: MemoryImportPreviewItem) => {
    if (!item.targetPath || (item.status !== "create" && item.status !== "update")) return;
    setSelected((current) => {
      const next = new Set(current);
      if (next.has(item.targetPath!)) next.delete(item.targetPath!);
      else next.add(item.targetPath!);
      return next;
    });
  };

  const applyImport = async () => {
    if (!preview || selectedItems.length === 0) return;
    setBusy(true);
    setError(null);
    try {
      const applyEntries = selectedItems.map((item) => {
        const source = entryByRelativePath.get(item.relativePath);
        if (!source || !item.targetPath) throw new Error(`The source for ${item.relativePath} is no longer available.`);
        return { targetPath: item.targetPath, content: source.content, action: item.status, expectedHash: item.currentHash };
      });
      const response = await fetch(importUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "applyImport", sourceLabel: preview.sourceLabel, destination, entries: applyEntries }),
      });
      const payload = await response.json() as ImportPayload;
      if (!response.ok || !payload.results) throw new Error(payload.error ?? "The Memory import could not be applied.");
      setResult(payload as MemoryImportApplyResult);
      await onComplete();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "The Memory import could not be applied.");
    } finally {
      setBusy(false);
    }
  };

  return <section className="memory-import" aria-labelledby="memory-import-title" aria-busy={busy}>
    <header className="memory-import-header">
      <button type="button" onClick={onBack} aria-label="Back to Memory Vault"><ArrowLeft size={16} /></button>
      <div><span>Reviewed local sync</span><h3 id="memory-import-title">Import Markdown</h3><code>{describePath(destination)}</code></div>
    </header>
    <div className="memory-import-progress" aria-label="Import progress">
      <span className={preview ? "complete" : "active"}><em>1</em> Choose</span><ChevronRight size={13} />
      <span className={preview && !result ? "active" : preview ? "complete" : ""}><em>2</em> Review</span><ChevronRight size={13} />
      <span className={result ? "active" : ""}><em>3</em> Result</span>
    </div>

    {!preview && !result && <div className="memory-import-source">
      <div><Upload size={28} /><strong>Bring a local memory folder into Fusion</strong><span>Fusion reads only the files you choose. Markdown up to 100 KB is mapped beneath the selected destination, then shown for review before anything is written.</span></div>
      <div className="memory-import-source-actions">
        <button type="button" onClick={() => filesInput.current?.click()} disabled={busy}><Files size={16} /> Choose Markdown files</button>
        <button type="button" onClick={chooseFolder} disabled={busy}><FolderOpen size={16} /> Choose a folder</button>
      </div>
      <p><Check size={13} /> Existing notes are never replaced silently. Imported notes are not pinned into agent context automatically.</p>
    </div>}

    {preview && !result && <div className="memory-import-review">
      <header>
        <div><label htmlFor="memory-import-source-label">Source label</label><input id="memory-import-source-label" value={sourceLabel} maxLength={80} onChange={(event) => setSourceLabel(event.target.value)} /></div>
        <button type="button" onClick={() => void requestPreview()} disabled={busy || !sourceLabel.trim()}><RefreshCw className={busy ? "spin" : ""} size={14} /> Preview again</button>
      </header>
      <div className="memory-import-counts" aria-label="Import summary">
        <span className="create"><strong>{preview.counts.create}</strong> new</span>
        <span className="update"><strong>{preview.counts.update}</strong> changed</span>
        <span><strong>{preview.counts.unchanged}</strong> current</span>
        <span className={preview.counts.rejected ? "rejected" : ""}><strong>{preview.counts.rejected}</strong> rejected</span>
      </div>
      <div className="memory-import-list" role="list" aria-label="Memory import review">
        {preview.items.map((item) => {
          const selectable = Boolean(item.targetPath && (item.status === "create" || item.status === "update"));
          const checked = Boolean(item.targetPath && selected.has(item.targetPath));
          const expansionKey = item.targetPath ?? `rejected:${item.relativePath}`;
          const open = expanded === expansionKey;
          return <div className={`memory-import-item ${item.status} ${checked ? "selected" : ""}`} role="listitem" key={`${item.relativePath}:${item.status}`}>
            <div className="memory-import-item-row">
              <button type="button" className="memory-import-check" disabled={!selectable} aria-pressed={checked} aria-label={`${checked ? "Exclude" : "Include"} ${item.relativePath}`} onClick={() => toggleSelected(item)}>{checked ? <Check size={13} /> : selectable ? <span /> : item.status === "unchanged" ? <CheckCircle2 size={14} /> : <XCircle size={14} />}</button>
              <button type="button" className="memory-import-item-main" onClick={() => setExpanded(open ? null : expansionKey)} aria-expanded={open}>
                <FileText size={14} /><span><strong>{item.relativePath}</strong><small>{item.reason ?? (item.targetPath && describePath(item.targetPath))}</small></span><em>{statusCopy(item)}</em><ChevronRight size={13} />
              </button>
            </div>
            {open && <div className="memory-import-diff">
              {item.status === "update" ? <><section><span>Current Memory note</span><pre>{item.currentExcerpt}</pre></section><section><span>Incoming Markdown</span><pre>{item.incomingExcerpt}</pre></section></> : <section><span>{item.status === "rejected" ? "Why it was rejected" : "Incoming Markdown"}</span><pre>{item.reason ?? item.incomingExcerpt ?? "No content preview."}</pre></section>}
            </div>}
          </div>;
        })}
      </div>
      <footer><span>{selectedItems.length} reviewed {selectedItems.length === 1 ? "change" : "changes"} selected. Changed notes start unselected so you must opt in.</span><button type="button" onClick={() => void applyImport()} disabled={busy || selectedItems.length === 0}>{busy ? <LoaderCircle className="spin" size={14} /> : <Upload size={14} />} Apply selected</button></footer>
    </div>}

    {result && <div className="memory-import-result">
      <div>{result.results.every((item) => item.status === "created" || item.status === "updated") ? <CheckCircle2 size={30} /> : <AlertTriangle size={30} />}<strong>Import finished</strong><span>{result.results.filter((item) => item.status === "created" || item.status === "updated").length} notes written · {result.results.filter((item) => item.status === "conflict" || item.status === "failed").length} need attention</span></div>
      <div role="list">{result.results.map((item) => <div role="listitem" className={item.status} key={item.targetPath}>{item.status === "created" || item.status === "updated" ? <CheckCircle2 size={14} /> : <AlertTriangle size={14} />}<span><strong>{describePath(item.targetPath)}</strong><small>{item.error ?? (item.status === "created" ? "Created" : "Updated with the previous version preserved")}</small></span></div>)}</div>
      <footer><button type="button" onClick={() => { if (result.results.some((item) => item.status === "conflict" || item.status === "failed")) { setResult(null); void requestPreview(entries, sourceLabel); return; } setPreview(null); setResult(null); setEntries([]); setSelected(new Set()); }}>{result.results.some((item) => item.status === "conflict" || item.status === "failed") ? "Review latest state" : "Import another folder"}</button><button type="button" className="primary" onClick={onBack}>Return to vault</button></footer>
    </div>}

    {error && <div className="memory-import-error" role="alert"><AlertTriangle size={15} /> <span>{error}</span></div>}
    <input ref={filesInput} className="memory-import-input" type="file" accept=".md,text/markdown" multiple onChange={(event) => void readFiles(event.target.files)} />
    <input ref={folderInput} className="memory-import-input" type="file" multiple onChange={(event) => void readFiles(event.target.files)} />
  </section>;
}
