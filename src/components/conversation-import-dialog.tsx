"use client";

import { FileJson2, Import, LoaderCircle, MessageSquareText, Paperclip, ShieldCheck, X } from "lucide-react";
import { useRef, useState } from "react";
import type { ConversationImportPreview } from "@/lib/conversation-import";

type ImportedThread = { id: string; title: string; updatedAt: number };
type Stage = "choose" | "review" | "working" | "complete";

function createThreadId() {
  return `fusion-${globalThis.crypto.randomUUID()}`;
}

export function ConversationImportDialog({
  onClose,
  onImported,
}: {
  onClose: () => void;
  onImported: (thread: ImportedThread) => void;
}) {
  const inputRef = useRef<HTMLInputElement>(null);
  const [stage, setStage] = useState<Stage>("choose");
  const [archive, setArchive] = useState<unknown>(null);
  const [fileName, setFileName] = useState("");
  const [preview, setPreview] = useState<ConversationImportPreview | null>(null);
  const [imported, setImported] = useState<{ thread: ImportedThread; importedMessages: number } | null>(null);
  const [error, setError] = useState<string | null>(null);

  const choose = async (file: File | undefined) => {
    if (!file) return;
    setError(null);
    setStage("working");
    try {
      if (file.size > 512_000) throw new Error("Choose a conversation export smaller than 512 KB.");
      const nextArchive = JSON.parse(await file.text()) as unknown;
      const response = await fetch("/api/chat/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "preview", archive: nextArchive }),
      });
      const payload = await response.json() as { preview?: ConversationImportPreview; error?: string };
      if (!response.ok || !payload.preview) throw new Error(payload.error ?? "Fusion could not review that export.");
      setArchive(nextArchive);
      setFileName(file.name);
      setPreview(payload.preview);
      setStage("review");
    } catch (nextError) {
      setStage("choose");
      setError(nextError instanceof Error ? nextError.message : "Fusion could not read that export.");
    } finally {
      if (inputRef.current) inputRef.current.value = "";
    }
  };

  const apply = async () => {
    if (!preview || !archive) return;
    setStage("working");
    setError(null);
    try {
      const response = await fetch("/api/chat/import", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action: "apply",
          archive,
          expectedFingerprint: preview.fingerprint,
          destinationThreadId: createThreadId(),
        }),
      });
      const payload = await response.json() as { thread?: ImportedThread; importedMessages?: number; error?: string };
      if (!response.ok || !payload.thread) throw new Error(payload.error ?? "Fusion could not import that conversation.");
      setImported({ thread: payload.thread, importedMessages: payload.importedMessages ?? preview.messageCount });
      setStage("complete");
    } catch (nextError) {
      setStage("review");
      setError(nextError instanceof Error ? nextError.message : "Fusion could not import that conversation.");
    }
  };

  return (
    <div className="settings-backdrop conversation-import-backdrop" onMouseDown={() => stage !== "working" && onClose()}>
      <section className="conversation-import-dialog" role="dialog" aria-modal="true" aria-labelledby="conversation-import-title" onMouseDown={(event) => event.stopPropagation()}>
        <header>
          <div><span className="settings-kicker">Portable conversation</span><h2 id="conversation-import-title">Import a saved chat</h2><p>Review a Fusion JSON export before creating a new chat under this account.</p></div>
          <button type="button" onClick={onClose} disabled={stage === "working"} aria-label="Close conversation import"><X size={17} /></button>
        </header>

        <div className="conversation-import-body">
          {stage === "choose" && <div className="conversation-import-choose">
            <FileJson2 size={28} aria-hidden="true" />
            <strong>Choose a fusion.conversation v1 file</strong>
            <span>Fusion checks the schema and 512 KB boundary before showing any import action.</span>
            <button type="button" className="settings-save" onClick={() => inputRef.current?.click()}><Import size={15} /> Choose JSON export</button>
          </div>}

          {(stage === "review" || stage === "working") && preview && <>
            <div className="conversation-import-file"><FileJson2 size={18} /><span><strong>{fileName}</strong><small>{preview.title}</small></span><button type="button" disabled={stage === "working"} onClick={() => { setArchive(null); setPreview(null); setStage("choose"); }}>Change</button></div>
            <div className="conversation-import-stats">
              <div><MessageSquareText size={15} /><strong>{preview.messageCount}</strong><span>messages</span></div>
              <div><Paperclip size={15} /><strong>{preview.attachmentReferences}</strong><span>attachment references</span></div>
              <div><ShieldCheck size={15} /><strong>{preview.omittedToolOperations}</strong><span>tool operations omitted</span></div>
            </div>
            {preview.firstPrompt && <blockquote><span>First prompt</span>{preview.firstPrompt}</blockquote>}
            <div className="conversation-import-safety"><ShieldCheck size={16} /><p><strong>A separate chat will be created.</strong> Existing chats are never replaced. Internal IDs are regenerated; attachment content, credentials, tool payloads, and old ownership are not imported.</p></div>
          </>}

          {stage === "working" && <div className="conversation-import-working" role="status"><LoaderCircle className="spin" size={18} /><span>{preview ? "Creating the owned chat…" : "Checking the archive…"}</span></div>}
          {stage === "complete" && imported && <div className="conversation-import-complete" role="status"><ShieldCheck size={26} /><strong>Conversation imported</strong><span>{imported.importedMessages} messages are now saved as “{imported.thread.title}”.</span></div>}
          {error && <div className="conversation-import-error" role="alert">{error}</div>}
        </div>

        <footer>
          <span>{stage === "review" ? "Nothing is saved until you confirm." : stage === "complete" ? "The imported chat belongs only to this Fusion identity." : "JSON exports only"}</span>
          <button type="button" className="settings-cancel" onClick={onClose} disabled={stage === "working"}>{stage === "complete" ? "Close" : "Cancel"}</button>
          {stage === "review" && <button type="button" className="settings-save" onClick={() => void apply()}><Import size={15} /> Import as new chat</button>}
          {stage === "complete" && imported && <button type="button" className="settings-save" onClick={() => onImported(imported.thread)}>Open imported chat</button>}
        </footer>
        <input ref={inputRef} type="file" accept="application/json,.json" hidden onChange={(event) => void choose(event.target.files?.[0])} />
      </section>
    </div>
  );
}
