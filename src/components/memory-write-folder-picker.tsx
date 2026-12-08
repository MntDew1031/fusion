"use client";

import { Check, ChevronDown, Folder, LoaderCircle, MemoryStick, X } from "lucide-react";
import { useCallback, useEffect, useMemo, useState } from "react";
import {
  DEFAULT_MEMORY_VAULT_CONFIG,
  memoryVaultPathLabel,
  type MemoryVaultConfig,
  type MemoryWorkspaceSummary,
} from "@/lib/memory-vault-types";

type MemoryWriteFolderPayload = {
  directories?: string[];
  config?: MemoryVaultConfig;
  workspaces?: MemoryWorkspaceSummary[];
  error?: string;
};

export function MemoryWriteFolderPicker({ workspaceKey, workspaceLabel, onOpenVault }: {
  workspaceKey: string;
  workspaceLabel: string;
  onOpenVault: () => void;
}) {
  const [open, setOpen] = useState(false);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [directories, setDirectories] = useState<string[]>([]);
  const [workspaces, setWorkspaces] = useState<MemoryWorkspaceSummary[]>([]);
  const [config, setConfig] = useState<MemoryVaultConfig>(DEFAULT_MEMORY_VAULT_CONFIG);

  const load = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const response = await fetch(`/api/memory-vault?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store" });
      const payload = await response.json() as MemoryWriteFolderPayload;
      if (!response.ok) throw new Error(payload.error ?? "Memory folders could not be loaded.");
      setDirectories(payload.directories ?? []);
      setWorkspaces(payload.workspaces ?? []);
      setConfig(payload.config ?? DEFAULT_MEMORY_VAULT_CONFIG);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory folders could not be loaded.");
    } finally {
      setLoading(false);
    }
  }, [workspaceKey]);

  useEffect(() => {
    const controller = new AbortController();
    void fetch(`/api/memory-vault?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store", signal: controller.signal })
      .then(async (response) => {
        const payload = await response.json() as MemoryWriteFolderPayload;
        if (!response.ok) throw new Error(payload.error ?? "Memory folders could not be loaded.");
        setDirectories(payload.directories ?? []);
        setWorkspaces(payload.workspaces ?? []);
        setConfig(payload.config ?? DEFAULT_MEMORY_VAULT_CONFIG);
      })
      .catch((reason) => {
        if (reason instanceof DOMException && reason.name === "AbortError") return;
        setError(reason instanceof Error ? reason.message : "Memory folders could not be loaded.");
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [workspaceKey]);
  useEffect(() => {
    const reload = () => void load();
    window.addEventListener("fusion:memory-vault-updated", reload);
    return () => window.removeEventListener("fusion:memory-vault-updated", reload);
  }, [load]);

  const workspaceRoot = `workspaces/${workspaceKey}`;
  const selectedFolder = config.defaultWriteFolder ?? workspaceRoot;
  const options = useMemo(() => {
    const roots = ["shared", "handoffs", ...workspaces.map((workspace) => `workspaces/${workspace.key}`)];
    return [...new Set([...roots, ...directories])]
      .map((path) => ({ path, label: memoryVaultPathLabel(path, workspaces) }))
      .sort((left, right) => left.label.localeCompare(right.label));
  }, [directories, workspaces]);
  const selectedLabel = memoryVaultPathLabel(selectedFolder, workspaces);

  const choose = async (folderPath: string) => {
    if (folderPath === selectedFolder) { setOpen(false); return; }
    setSaving(true);
    setError(null);
    try {
      const response = await fetch("/api/memory-vault", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "configure", workspaceKey, config: { ...config, defaultWriteFolder: folderPath } }),
      });
      const payload = await response.json() as MemoryWriteFolderPayload;
      if (!response.ok || !payload.config) throw new Error(payload.error ?? "The agent memory folder could not be changed.");
      setConfig(payload.config);
      setOpen(false);
      window.dispatchEvent(new CustomEvent("fusion:memory-vault-updated"));
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "The agent memory folder could not be changed.");
    } finally {
      setSaving(false);
    }
  };

  return <div className="memory-write-picker" onKeyDown={(event) => { if (event.key === "Escape") setOpen(false); }}>
    {open && <button type="button" className="memory-write-picker-dismiss" aria-label="Close agent memory folder menu" onClick={() => setOpen(false)} />}
    <button
      type="button"
      className="memory-write-picker-trigger"
      data-action="select-agent-memory-folder"
      aria-haspopup="menu"
      aria-expanded={open}
      title={`Agent memory folder: ${selectedLabel}`}
      onClick={() => { setOpen((current) => !current); if (!open) void load(); }}
    >
      <MemoryStick size={13} />
      <span>{loading ? "Memory…" : selectedLabel}</span>
      <ChevronDown size={11} />
    </button>
    {open && <div className="memory-write-picker-menu" role="menu" aria-label={`Default agent memory folder for ${workspaceLabel}`}>
      <header><div><strong>Agent memory folder</strong><span>Default for {workspaceLabel}. Your prompt can override it.</span></div><button type="button" onClick={() => setOpen(false)} aria-label="Close agent memory folder menu"><X size={14} /></button></header>
      {error && <p role="alert">{error}</p>}
      <div className="memory-write-picker-options">
        {loading ? <span className="memory-write-picker-loading"><LoaderCircle className="spin" size={14} /> Loading folders…</span> : options.map((option) => <button
          type="button"
          role="menuitemradio"
          aria-checked={option.path === selectedFolder}
          className={option.path === selectedFolder ? "active" : ""}
          key={option.path}
          onClick={() => void choose(option.path)}
          disabled={saving}
        ><Folder size={14} /><span><strong>{option.label}</strong></span>{option.path === selectedFolder && <Check size={14} />}</button>)}
      </div>
      <footer><button type="button" onClick={() => { setOpen(false); onOpenVault(); }}><MemoryStick size={13} /> Manage Memory Vault</button></footer>
    </div>}
  </div>;
}
