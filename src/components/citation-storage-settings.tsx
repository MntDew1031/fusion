"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import {
  ArchiveX,
  CalendarClock,
  Database,
  FileSearch,
  LoaderCircle,
  RefreshCw,
  ShieldCheck,
  Trash2,
} from "lucide-react";
import { useCallback, useEffect, useMemo, useState } from "react";
import type { CitationRetentionDays, CitationStorageStatus } from "@/lib/artifact-citations";

type StorageResponse = {
  storage?: CitationStorageStatus;
  removedRecords?: number;
  removedBytes?: number;
  error?: string;
};

function formatBytes(bytes: number) {
  if (bytes < 1_024) return `${bytes} B`;
  if (bytes < 1_048_576) return `${(bytes / 1_024).toFixed(1)} KB`;
  return `${(bytes / 1_048_576).toFixed(1)} MB`;
}

function formatDate(value: string | null) {
  if (!value) return "No evidence yet";
  return new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(new Date(value));
}

async function citationStorageRequest(method: "GET" | "PATCH" | "DELETE", body?: unknown) {
  const response = await fetch("/api/citations/storage", {
    method,
    headers: body ? { "Content-Type": "application/json" } : undefined,
    body: body ? JSON.stringify(body) : undefined,
    cache: "no-store",
  });
  const payload = await response.json() as StorageResponse;
  if (!response.ok || !payload.storage) throw new Error(payload.error ?? "Citation storage is unavailable.");
  return payload;
}

export function CitationStorageSettings() {
  const [storage, setStorage] = useState<CitationStorageStatus | null>(null);
  const [loading, setLoading] = useState(true);
  const [busyAction, setBusyAction] = useState<string | null>(null);
  const [deleteArmed, setDeleteArmed] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [feedback, setFeedback] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      const result = await citationStorageRequest("GET");
      setStorage(result.storage!);
      setError(null);
    } catch (requestError) {
      setError(requestError instanceof Error ? requestError.message : "Citation storage is unavailable.");
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    let active = true;
    void citationStorageRequest("GET")
      .then((result) => {
        if (!active) return;
        setStorage(result.storage!);
        setError(null);
      })
      .catch((requestError: unknown) => {
        if (!active) return;
        setError(requestError instanceof Error ? requestError.message : "Citation storage is unavailable.");
      })
      .finally(() => { if (active) setLoading(false); });
    return () => { active = false; };
  }, []);

  const usagePercent = useMemo(() => {
    if (!storage || storage.maxBytes === 0) return 0;
    return Math.min(100, (storage.usedBytes / storage.maxBytes) * 100);
  }, [storage]);

  const changeRetention = async (retentionDays: CitationRetentionDays) => {
    setBusyAction(`retention-${retentionDays}`);
    setError(null);
    setFeedback(null);
    try {
      const result = await citationStorageRequest("PATCH", { retentionDays });
      setStorage(result.storage!);
      setFeedback(result.removedRecords
        ? `Retention updated. ${result.removedRecords} expired ${result.removedRecords === 1 ? "record was" : "records were"} removed.`
        : `Evidence will now be retained for ${retentionDays} days.`);
    } catch (requestError) {
      setError(requestError instanceof Error ? requestError.message : "Retention could not be updated.");
    } finally {
      setBusyAction(null);
    }
  };

  const cleanup = async (scope: "expired" | "all") => {
    if (scope === "all" && !deleteArmed) {
      setDeleteArmed(true);
      setFeedback(null);
      return;
    }
    setBusyAction(scope);
    setError(null);
    setFeedback(null);
    try {
      const result = await citationStorageRequest("DELETE", scope === "all"
        ? { scope, confirmation: "DELETE CITATION EVIDENCE" }
        : { scope });
      setStorage(result.storage!);
      setDeleteArmed(false);
      setFeedback(result.removedRecords
        ? `Removed ${result.removedRecords} ${result.removedRecords === 1 ? "record" : "records"} (${formatBytes(result.removedBytes ?? 0)}).`
        : "There was no citation evidence eligible for cleanup.");
    } catch (requestError) {
      setError(requestError instanceof Error ? requestError.message : "Citation evidence could not be removed.");
    } finally {
      setBusyAction(null);
    }
  };

  return (
    <SettingsPageFrame className="citation-storage-settings">
        <header className="settings-header">
          <div><span className="settings-kicker">Source evidence</span><h2 id="citation-storage-title">Citation storage</h2><p>Encrypted snapshots behind file, terminal, web, and artifact citations.</p></div>
        </header>

        <div className="citation-storage-body">
          {loading ? (
            <div className="citation-storage-state"><LoaderCircle className="spin" size={20} /><strong>Reading your evidence catalog</strong><span>Only records owned by this Fusion identity are included.</span></div>
          ) : error && !storage ? (
            <div className="citation-storage-state error" role="alert"><ArchiveX size={20} /><strong>Citation storage is unavailable</strong><span>{error}</span><button onClick={() => { setLoading(true); void load(); }}><RefreshCw size={14} /> Try again</button></div>
          ) : storage ? (
            <>
              <section className="citation-storage-overview" aria-label="Citation evidence usage">
                <div className="citation-storage-meter-heading"><span><Database size={16} /><strong>{formatBytes(storage.usedBytes)}</strong> of {formatBytes(storage.maxBytes)} evidence</span><em>{usagePercent.toFixed(usagePercent < 1 ? 1 : 0)}%</em></div>
                <div className="citation-storage-meter" role="progressbar" aria-label="Citation evidence storage used" aria-valuemin={0} aria-valuemax={storage.maxBytes} aria-valuenow={storage.usedBytes}><i style={{ width: `${usagePercent}%` }} /></div>
                <div className="citation-storage-facts">
                  <span><strong>{storage.recordCount}</strong><small>reply records</small></span>
                  <span><strong>{storage.sourceCount}</strong><small>source snapshots</small></span>
                  <span><strong>{storage.maxRecords}</strong><small>record ceiling</small></span>
                </div>
              </section>

              <section className="citation-storage-section" aria-labelledby="citation-retention-title">
                <div className="citation-storage-heading"><CalendarClock size={17} /><div><h3 id="citation-retention-title">Evidence retention</h3><p>Expired evidence is removed automatically. The chat remains, but its old citation links will no longer open.</p></div></div>
                <div className="citation-retention-options" role="radiogroup" aria-label="Citation evidence retention period">
                  {storage.allowedRetentionDays.map((days) => (
                    <button key={days} type="button" role="radio" aria-checked={storage.retentionDays === days} className={storage.retentionDays === days ? "active" : ""} disabled={busyAction !== null} onClick={() => void changeRetention(days)}>
                      {busyAction === `retention-${days}` ? <LoaderCircle className="spin" size={14} /> : null}<strong>{days} days</strong><span>{days === 7 ? "Minimum footprint" : days === 30 ? "Balanced default" : "Long-running projects"}</span>
                    </button>
                  ))}
                </div>
                <p className="citation-storage-date">Oldest retained evidence: <strong>{formatDate(storage.oldestAt)}</strong></p>
              </section>

              <section className="citation-storage-section" aria-labelledby="citation-cleanup-title">
                <div className="citation-storage-heading"><ShieldCheck size={17} /><div><h3 id="citation-cleanup-title">Cleanup</h3><p>Cleanup is limited to this signed-in identity. Other users and deployment defaults are unaffected.</p></div></div>
                <div className="citation-cleanup-actions">
                  <button type="button" disabled={busyAction !== null} onClick={() => void cleanup("expired")}><ArchiveX size={15} />{busyAction === "expired" ? "Cleaning…" : "Remove expired evidence"}</button>
                  <button type="button" className={deleteArmed ? "danger armed" : "danger"} disabled={busyAction !== null} onClick={() => void cleanup("all")}><Trash2 size={15} />{busyAction === "all" ? "Deleting…" : deleteArmed ? "Confirm delete all" : "Delete all evidence"}</button>
                </div>
                {deleteArmed && <div className="citation-delete-warning" role="alert"><strong>This cannot be undone.</strong><span>Every citation snapshot owned by this account will be deleted. Click Confirm delete all to continue.</span><button type="button" onClick={() => setDeleteArmed(false)}>Cancel</button></div>}
              </section>
            </>
          ) : null}
          {error && storage && <p className="citation-storage-feedback error" role="alert">{error}</p>}
          {feedback && <p className="citation-storage-feedback" role="status"><FileSearch size={14} />{feedback}</p>}
        </div>
      </SettingsPageFrame>
  );
}
