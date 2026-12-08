"use client";

import { LoaderCircle, Upload, X } from "lucide-react";
import {
  forwardRef,
  useCallback,
  useEffect,
  useImperativeHandle,
  useState,
} from "react";
import type { EditorFile } from "@/lib/editor-types";

export interface WorkspaceUploadPreview {
  files: EditorFile[];
  folders: string[];
  conflicts: number;
  skipped: string[];
  sourceLabel: string;
}

export interface WorkspaceUploadDialogHostHandle {
  open(upload: WorkspaceUploadPreview): void;
  close(): void;
}

interface WorkspaceUploadDialogHostProps {
  targetLabel: string;
  onApply(upload: WorkspaceUploadPreview): Promise<string | null>;
}

export const WorkspaceUploadDialogHost = forwardRef<
  WorkspaceUploadDialogHostHandle,
  WorkspaceUploadDialogHostProps
>(function WorkspaceUploadDialogHost({ targetLabel, onApply }, ref) {
  const [upload, setUpload] = useState<WorkspaceUploadPreview | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const open = useCallback((nextUpload: WorkspaceUploadPreview) => {
    setUpload(nextUpload);
    setBusy(false);
    setError(null);
  }, []);

  const close = useCallback(() => {
    if (busy) return;
    setUpload(null);
    setError(null);
  }, [busy]);

  useImperativeHandle(ref, () => ({ open, close }), [close, open]);

  useEffect(() => {
    if (!upload) return;
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape" || busy) return;
      event.preventDefault();
      setUpload(null);
      setError(null);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [busy, upload]);

  if (!upload) return null;

  const apply = async () => {
    if (busy) return;
    setBusy(true);
    setError(null);
    try {
      const nextError = await onApply(upload);
      if (nextError) {
        setError(nextError);
        return;
      }
      setUpload(null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "The workspace upload could not be completed.");
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="settings-backdrop" onMouseDown={close}>
      <section
        className="workspace-upload-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby="workspace-upload-title"
        aria-busy={busy}
        onMouseDown={(event) => event.stopPropagation()}
      >
        <header className="settings-header">
          <div><span className="settings-kicker">Laptop import</span><h2 id="workspace-upload-title">Upload {upload.sourceLabel} to {targetLabel}</h2></div>
          <button type="button" onClick={close} disabled={busy} aria-label="Close upload preview"><X size={17} /></button>
        </header>
        <div className="workspace-upload-summary">
          <Upload size={24} />
          <div><strong>{upload.files.length} text {upload.files.length === 1 ? "file" : "files"} ready</strong><span>Paths and folders are preserved from your laptop.</span></div>
        </div>
        <div className="workspace-upload-facts">
          <span><strong>{upload.files.length}</strong> accepted</span>
          <span><strong>{upload.conflicts}</strong> {upload.conflicts === 1 ? "replacement" : "replacements"}</span>
          <span><strong>{upload.skipped.length}</strong> skipped</span>
        </div>
        {upload.conflicts > 0 && <p className="workspace-upload-warning">Existing files with matching paths will be replaced when you confirm.</p>}
        {upload.skipped.length > 0 && <details className="workspace-upload-skipped"><summary>Review skipped files</summary>{upload.skipped.slice(0, 12).map((item) => <code key={item}>{item}</code>)}</details>}
        {error && <p className="file-dialog-error" role="alert">{error}</p>}
        <footer className="settings-footer">
          <span>Text files only · 250 KB each · 80 files / 1.5 MB loaded workspace</span>
          <button type="button" className="settings-cancel" onClick={close} disabled={busy}>Cancel</button>
          <button type="button" className="settings-save" onClick={() => void apply()} disabled={busy}>{busy ? <LoaderCircle className="spin" size={14} /> : <Upload size={14} />} Upload workspace</button>
        </footer>
      </section>
    </div>
  );
});
