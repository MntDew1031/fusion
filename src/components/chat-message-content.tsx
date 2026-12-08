"use client";

import {
  BrainCircuit,
  Check,
  ChevronRight,
  Copy,
  FilePenLine,
  FileText,
  Globe2,
  MemoryStick,
  Paperclip,
  Play,
  Terminal,
  TriangleAlert,
} from "lucide-react";
import { useMemo, useState } from "react";
import ReactMarkdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import { LineWindowControls } from "@/components/line-window-controls";
import {
  type ArtifactCitationKind,
  type ArtifactCitationSegment,
  type ChatCitationSegment,
  parseChatCitations,
  parseChatContent,
  syntaxTokens,
} from "@/lib/chat-content";
import {
  extractModelPresentation,
  type ModelProtocolRequest,
} from "@/lib/chat-message-safety";
import { projectLineWindow, splitTextLines } from "@/lib/line-window";

export interface ChatMessageContentProps {
  readonly text: string;
  readonly canRunShell: boolean;
  readonly onRunShell: (command: string) => void;
  readonly onOpenMemoryCitation?: (path: string) => void;
  readonly onOpenArtifactCitation?: (citation: ArtifactCitationSegment) => void;
  readonly onProposeFileEdit?: (proposal: AssistantCodeFileProposal) => void;
  readonly hideModelReasoning?: boolean;
}

export interface AssistantCodeFileProposal {
  readonly path: string;
  readonly language: string;
  readonly content: string;
  readonly sourceMessageId?: string;
  readonly sourcePartIndex?: number;
}

export interface ModelReasoningDisclosureProps {
  readonly text: string;
  readonly streaming?: boolean;
}

const RUNNABLE_SHELL_LANGUAGES = new Set(["bash", "shell", "sh", "zsh", "console"]);
const MEMORY_CITATION_PREFIX = "#fusion-memory-citation-";
const ARTIFACT_CITATION_PREFIX = "#fusion-artifact-citation-";

function ArtifactCitationIcon({ kind }: { kind: ArtifactCitationKind }) {
  if (kind === "terminal") return <Terminal size={12} />;
  if (kind === "web") return <Globe2 size={12} />;
  if (kind === "artifact") return <Paperclip size={12} />;
  return <FileText size={12} />;
}

function citationLabel(citation: ArtifactCitationSegment) {
  const prefix: Record<ArtifactCitationKind, string> = {
    file: "File",
    symbol: "Symbol",
    terminal: "Terminal",
    web: "Web",
    artifact: "Artifact",
  };
  return `${prefix[citation.citationKind]} · ${citation.target}`;
}

function markdownCitationSource(text: string) {
  const citations = new Map<string, Exclude<ChatCitationSegment, { kind: "text" }>>();
  let memoryIndex = 0;
  let artifactIndex = 0;
  const source = parseChatCitations(text).map((citation) => {
    if (citation.kind === "text") return citation.content;
    if (citation.kind === "memory-citation") {
      const href = `${MEMORY_CITATION_PREFIX}${memoryIndex++}`;
      citations.set(href, citation);
      return `[${citation.path}](${href})`;
    }
    const href = `${ARTIFACT_CITATION_PREFIX}${artifactIndex++}`;
    citations.set(href, citation);
    return `[${citationLabel(citation)}](${href})`;
  }).join("");
  return { citations, source };
}

function safeLinkHref(href: string | undefined) {
  if (!href) return null;
  if (href.startsWith("#") || href.startsWith("/") || href.startsWith("./") || href.startsWith("../")) return href;
  try {
    const url = new URL(href);
    return ["http:", "https:", "mailto:"].includes(url.protocol) ? href : null;
  } catch {
    return null;
  }
}

function MarkdownText({
  text,
  onOpenMemoryCitation,
  onOpenArtifactCitation,
}: {
  readonly text: string;
  readonly onOpenMemoryCitation?: (path: string) => void;
  readonly onOpenArtifactCitation?: (citation: ArtifactCitationSegment) => void;
}) {
  const { citations, source } = useMemo(() => markdownCitationSource(text), [text]);
  const components = useMemo<Components>(() => ({
    a: ({ href, children }) => {
      const citation = href ? citations.get(href) : undefined;
      if (citation?.kind === "memory-citation") return (
        <button
          type="button"
          className="memory-citation"
          onClick={() => onOpenMemoryCitation?.(citation.path)}
          disabled={!onOpenMemoryCitation}
          title={`Open ${citation.path} in Memory Vault`}
          aria-label={`Open memory citation ${citation.path}`}
        >
          <MemoryStick size={12} /><span>{citation.path}</span>
        </button>
      );
      if (citation?.kind === "artifact-citation") return (
        <button
          type="button"
          className={`artifact-citation ${citation.citationKind}`}
          onClick={() => onOpenArtifactCitation?.(citation)}
          disabled={!onOpenArtifactCitation}
          title={`Inspect ${citationLabel(citation)}`}
          aria-label={`Inspect ${citationLabel(citation)} citation`}
        >
          <ArtifactCitationIcon kind={citation.citationKind} /><span>{citationLabel(citation)}</span>
        </button>
      );
      const safeHref = safeLinkHref(href);
      if (!safeHref) return <span>{children}</span>;
      const external = /^https?:/i.test(safeHref);
      return <a href={safeHref} target={external ? "_blank" : undefined} rel={external ? "noopener noreferrer" : undefined}>{children}</a>;
    },
    table: ({ children }) => <div className="message-table-scroll" tabIndex={0}><table>{children}</table></div>,
  }), [citations, onOpenArtifactCitation, onOpenMemoryCitation]);

  return (
    <ReactMarkdown remarkPlugins={[remarkGfm]} components={components}>
      {source}
    </ReactMarkdown>
  );
}

export function ModelReasoningDisclosure({ text, streaming = false }: ModelReasoningDisclosureProps) {
  if (!text.trim()) return null;
  return (
    <details className={`model-reasoning${streaming ? " is-streaming" : ""}`}>
      <summary>
        <BrainCircuit size={15} aria-hidden="true" />
        <span>
          <strong>{streaming ? "Thinking…" : "Model reasoning"}</strong>
          <small>{streaming ? "Receiving model working notes" : "Model-provided working notes"}</small>
        </span>
        <ChevronRight className="model-reasoning-chevron" size={15} aria-hidden="true" />
      </summary>
      <div className="model-reasoning-content">
        <MarkdownText text={text} />
      </div>
    </details>
  );
}

function ModelProtocolNotice({ request }: { readonly request: ModelProtocolRequest }) {
  const toolLabel = request.toolName?.replaceAll("_", " ") ?? "tool";
  return (
    <div className="model-protocol-notice" role="status">
      <TriangleAlert size={15} aria-hidden="true" />
      <span>
        <strong>Tool request not executed</strong>
        <small>The model emitted {toolLabel} as text instead of a native tool call. Retry with tool calling enabled.</small>
      </span>
    </div>
  );
}

function CodeLines({ lines: sourceLines, firstLine }: { readonly lines: readonly string[]; readonly firstLine: number }) {
  const lines: Array<Array<ReturnType<typeof syntaxTokens>[number]>> = [[]];
  syntaxTokens(sourceLines.join("\n")).forEach((token) => {
    token.content.split("\n").forEach((part, partIndex) => {
      if (partIndex > 0) lines.push([]);
      if (part) lines.at(-1)?.push({ ...token, content: part });
    });
  });
  return lines.map((tokens, lineIndex) => (
    <span className="chat-code-line" key={`line-${lineIndex}`}>
      <span className="chat-code-line-number" aria-hidden="true">{firstLine + lineIndex}</span>
      <span className="chat-code-line-content">{tokens.length > 0 ? tokens.map((token, tokenIndex) => (
        <span className={`syntax-${token.kind}`} key={`${token.kind}-${tokenIndex}`}>{token.content}</span>
      )) : " "}</span>
    </span>
  ));
}

function ChatCodeBlock({
  language,
  filepath,
  content,
  runnable,
  applicable,
  copied,
  onCopy,
  onRun,
  onApply,
}: {
  readonly language: string;
  readonly filepath?: string;
  readonly content: string;
  readonly runnable: boolean;
  readonly applicable: boolean;
  readonly copied: boolean;
  readonly onCopy: () => void;
  readonly onRun: () => void;
  readonly onApply: () => void;
}) {
  const [requestedPage, setRequestedPage] = useState(0);
  const lines = useMemo(() => splitTextLines(content), [content]);
  const projection = projectLineWindow(lines, requestedPage);
  const lineRange = projection.pageCount > 1
    ? `, showing lines ${projection.startIndex + 1} through ${projection.endIndex} of ${projection.totalItems}`
    : "";

  return (
    <section className="chat-code-block" aria-label={`${language} code block${lineRange}`}>
      <header>
        <span><i aria-hidden="true" /><b>{language}</b>{filepath && <code title={filepath}>{filepath}</code>}</span>
        <div>
          <button type="button" onClick={onCopy} aria-label={`Copy all ${language} code`}>
            {copied ? <Check size={13} /> : <Copy size={13} />}
            <span>{copied ? "Copied" : "Copy"}</span>
          </button>
          {runnable && (
            <button type="button" className="run-code" onClick={onRun} aria-label="Run the complete shell code in the direct terminal">
              <Play size={13} /><span>Run</span>
            </button>
          )}
          {applicable && filepath && (
            <button type="button" className="apply-code" onClick={onApply} aria-label={`Review the complete ${filepath} source before applying it to the workspace`}>
              <FilePenLine size={13} /><span>Apply</span>
            </button>
          )}
        </div>
      </header>
      <pre tabIndex={0} aria-label={`${language} source${lineRange}`}><code data-language={language}><CodeLines lines={projection.items} firstLine={projection.startIndex + 1} /></code></pre>
      <LineWindowControls
        projection={projection}
        label={`${language} code`}
        onPrevious={() => setRequestedPage(Math.max(0, projection.pageIndex - 1))}
        onNext={() => setRequestedPage(Math.min(projection.pageCount - 1, projection.pageIndex + 1))}
      />
    </section>
  );
}

export function ChatMessageContent({ text, canRunShell, onRunShell, onOpenMemoryCitation, onOpenArtifactCitation, onProposeFileEdit, hideModelReasoning = false }: ChatMessageContentProps) {
  const [copiedBlock, setCopiedBlock] = useState<number | null>(null);
  const presentation = hideModelReasoning
    ? extractModelPresentation(text)
    : { visibleText: text, reasoningText: "", reasoningState: "done" as const, protocolRequests: [] };
  const segments = parseChatContent(presentation.visibleText);

  const copyCode = async (content: string, index: number) => {
    await navigator.clipboard.writeText(content);
    setCopiedBlock(index);
    window.setTimeout(() => setCopiedBlock((current) => current === index ? null : current), 1_500);
  };

  return (
    <div className="message-content">
      {presentation.reasoningText && (
        <ModelReasoningDisclosure text={presentation.reasoningText} streaming={presentation.reasoningState === "streaming"} />
      )}
      {segments.map((segment, index) => {
        if (segment.kind === "text") {
          if (!segment.content.trim()) return null;
          return (
            <div className="message-text message-markdown" key={`text-${index}`}>
              <MarkdownText
                text={segment.content}
                onOpenMemoryCitation={onOpenMemoryCitation}
                onOpenArtifactCitation={onOpenArtifactCitation}
              />
            </div>
          );
        }

        const runnable = canRunShell && RUNNABLE_SHELL_LANGUAGES.has(segment.language) && Boolean(segment.content.trim());
        const applicable = Boolean(onProposeFileEdit && segment.filepath && segment.content.trim());
        return <ChatCodeBlock
          key={`code-${index}`}
          language={segment.language}
          filepath={segment.filepath}
          content={segment.content}
          runnable={runnable}
          applicable={applicable}
          copied={copiedBlock === index}
          onCopy={() => void copyCode(segment.content, index)}
          onRun={() => onRunShell(segment.content.trim())}
          onApply={() => segment.filepath && onProposeFileEdit?.({ path: segment.filepath, language: segment.language, content: segment.content })}
        />;
      })}
      {presentation.protocolRequests.map((request, index) => <ModelProtocolNotice request={request} key={`${request.toolName ?? "tool"}-${index}`} />)}
    </div>
  );
}
