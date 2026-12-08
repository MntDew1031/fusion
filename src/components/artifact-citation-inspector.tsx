"use client";

import { Check, Copy, ExternalLink, FileText, LoaderCircle, Terminal, X } from "lucide-react";
import { useEffect, useMemo, useState } from "react";
import type { ArtifactCitationSegment } from "@/lib/chat-content";

type CitationPayload = {
  kind: "file" | "symbol" | "terminal" | "web" | "artifact";
  label: string;
  path?: string;
  language?: string;
  content?: string;
  lineStart?: number;
  lineEnd?: number;
  lineCount?: number;
  bytes?: number;
  truncated?: boolean;
  command?: string;
  cwd?: string;
  exitCode?: number;
  stdout?: string;
  stderr?: string;
  url?: string;
  name?: string;
  mediaType?: string;
  artifactKind?: "text" | "image";
};

function sourceHeading(kind: CitationPayload["kind"]) {
  return {
    file: "File evidence",
    symbol: "Symbol evidence",
    terminal: "Terminal evidence",
    web: "User-supplied web source",
    artifact: "Attached artifact",
  }[kind];
}

function formatBytes(bytes: number | undefined) {
  if (bytes === undefined) return "";
  if (bytes < 1_000) return `${bytes} B`;
  if (bytes < 1_000_000) return `${Math.round(bytes / 1_000)} KB`;
  return `${(bytes / 1_000_000).toFixed(1)} MB`;
}

export function ArtifactCitationInspector({
  citation,
  onClose,
  canOpenFile,
  onOpenFile,
}: {
  citation: ArtifactCitationSegment;
  onClose: () => void;
  canOpenFile: (path: string) => boolean;
  onOpenFile?: (path: string, line: number) => void;
}) {
  const [payload, setPayload] = useState<CitationPayload | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const requestUrl = useMemo(() => {
    const query = new URLSearchParams({
      ref: citation.reference,
      kind: citation.citationKind,
      target: citation.target,
    });
    return `/api/citations?${query.toString()}`;
  }, [citation]);

  useEffect(() => {
    const controller = new AbortController();
    fetch(requestUrl, { cache: "no-store", signal: controller.signal })
      .then(async (response) => {
        const body = await response.json().catch(() => ({})) as { citation?: CitationPayload; error?: string };
        if (!response.ok || !body.citation) throw new Error(body.error ?? "Citation evidence is unavailable.");
        setPayload(body.citation);
      })
      .catch((reason) => {
        if (!controller.signal.aborted) setError(reason instanceof Error ? reason.message : "Citation evidence is unavailable.");
      });
    return () => controller.abort();
  }, [requestUrl]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const copySource = async () => {
    if (!payload) return;
    const source = payload.content ?? [payload.command, payload.stdout, payload.stderr].filter(Boolean).join("\n\n");
    if (!source) return;
    await navigator.clipboard.writeText(source);
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1_500);
  };

  const sourceBody = payload?.content ?? [payload?.stdout, payload?.stderr].filter(Boolean).join("\n");
  const fileLoaded = payload?.path ? canOpenFile(payload.path) : false;

  return (
    <div className="citation-inspector-overlay" role="presentation" onMouseDown={onClose}>
      <section className="citation-inspector" role="dialog" aria-modal="true" aria-labelledby="citation-inspector-title" onMouseDown={(event) => event.stopPropagation()}>
        <header>
          <div>
            <span className="settings-kicker">Source provenance</span>
            <h2 id="citation-inspector-title">{payload ? sourceHeading(payload.kind) : "Loading citation"}</h2>
            <p>{payload?.label ?? citation.target}</p>
          </div>
          <button type="button" className="citation-inspector-close" onClick={onClose} aria-label="Close citation inspector"><X size={18} /></button>
        </header>

        <div className="citation-inspector-body">
          {!payload && !error && <div className="citation-inspector-loading" role="status"><LoaderCircle className="spin" size={18} /> Loading the exact source snapshot…</div>}
          {error && <div className="citation-inspector-error" role="alert">{error}</div>}
          {payload && (
            <>
              {(payload.kind === "file" || payload.kind === "symbol") && (
                <section className="citation-source-card">
                  <header><FileText size={15} /><span>{payload.path}</span><small>{payload.language} · {payload.lineCount} lines · {formatBytes(payload.bytes)}</small></header>
                  {payload.truncated && <p className="citation-inspector-note">Fusion preserved a bounded source snapshot; the original file was larger.</p>}
                  <pre tabIndex={0}><code>{payload.content}</code></pre>
                  <footer>
                    <span>{payload.lineStart ? `Focused at line ${payload.lineStart}${payload.lineEnd && payload.lineEnd !== payload.lineStart ? `–${payload.lineEnd}` : ""}` : "Exact file snapshot"}</span>
                    {onOpenFile && <button type="button" className="button-secondary" disabled={!payload.path || !fileLoaded} title={fileLoaded ? "Open the cited file in the current workspace" : "This cited file is not loaded in the current workspace"} onClick={() => payload.path && onOpenFile(payload.path, payload.lineStart ?? 1)}>Open in workspace</button>}
                    {!onOpenFile && payload.path && <p className="companion-workspace-notice">Open the cited file in Fusion for Mac.</p>}
                  </footer>
                </section>
              )}
              {payload.kind === "terminal" && (
                <section className="citation-source-card terminal-source">
                  <header><Terminal size={15} /><span>{payload.command}</span><small>{payload.exitCode === 0 ? "exit 0" : `exit ${payload.exitCode}`}</small></header>
                  <p className="citation-command-cwd">cwd: {payload.cwd}</p>
                  {payload.truncated && <p className="citation-inspector-note">Fusion preserved a bounded terminal transcript.</p>}
                  <pre tabIndex={0}><code>{sourceBody || "(The command produced no output.)"}</code></pre>
                </section>
              )}
              {payload.kind === "web" && (
                <section className="citation-source-card citation-web-source">
                  <p>This URL was supplied in the user’s request. Fusion did not fetch it just by citing it.</p>
                  <a href={payload.url} target="_blank" rel="noreferrer noopener"><ExternalLink size={15} /> Open source URL</a>
                </section>
              )}
              {payload.kind === "artifact" && (
                <section className="citation-source-card citation-artifact-source">
                  <p><strong>{payload.name}</strong></p>
                  <dl><div><dt>Type</dt><dd>{payload.mediaType}</dd></div><div><dt>Size</dt><dd>{formatBytes(payload.bytes)}</dd></div><div><dt>Kind</dt><dd>{payload.artifactKind}</dd></div></dl>
                  <p>Attachment contents stay private to the chat context and are not reproduced in citation evidence.</p>
                </section>
              )}
            </>
          )}
        </div>

        <footer className="citation-inspector-actions">
          <span>Identity-scoped, encrypted evidence</span>
          <div>
            {payload && (payload.content || payload.command || payload.stdout || payload.stderr) && <button type="button" className="button-secondary" onClick={() => void copySource()}>{copied ? <Check size={14} /> : <Copy size={14} />}{copied ? "Copied" : "Copy source"}</button>}
            <button type="button" className="button-primary" onClick={onClose}>Done</button>
          </div>
        </footer>
      </section>
    </div>
  );
}
