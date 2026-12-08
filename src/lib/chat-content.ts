export interface TextSegment {
  readonly kind: "text";
  readonly content: string;
}

export interface CodeSegment {
  readonly kind: "code";
  readonly language: string;
  readonly filepath?: string;
  readonly content: string;
}

export type ChatContentSegment = TextSegment | CodeSegment;

export interface SyntaxToken {
  readonly kind: "plain" | "comment" | "string" | "number" | "keyword";
  readonly content: string;
}

export type MemoryCitationSegment =
  | { readonly kind: "text"; readonly content: string }
  | { readonly kind: "memory-citation"; readonly path: string };

export type ArtifactCitationKind = "file" | "symbol" | "terminal" | "web" | "artifact";

export interface ArtifactCitationSegment {
  readonly kind: "artifact-citation";
  readonly citationKind: ArtifactCitationKind;
  readonly reference: string;
  readonly target: string;
}

export type ChatCitationSegment =
  | { readonly kind: "text"; readonly content: string }
  | { readonly kind: "memory-citation"; readonly path: string }
  | ArtifactCitationSegment;

const KEYWORD_PATTERN = /\b(?:async|await|break|case|catch|class|const|continue|default|delete|do|else|export|extends|false|finally|for|from|function|if|import|in|interface|let|new|null|of|return|switch|throw|true|try|type|typeof|undefined|while|yield|apiVersion|kind|metadata|spec|containers|image|name)\b/;
const TOKEN_PATTERN = /(\/\*[\s\S]*?\*\/|\/\/[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`|\b\d+(?:\.\d+)?\b|\b(?:async|await|break|case|catch|class|const|continue|default|delete|do|else|export|extends|false|finally|for|from|function|if|import|in|interface|let|new|null|of|return|switch|throw|true|try|type|typeof|undefined|while|yield|apiVersion|kind|metadata|spec|containers|image|name)\b)/g;

function normalizedLanguage(language: string): string {
  return language.trim().toLowerCase() || "text";
}

function safeCodeFilepath(value: string | undefined) {
  if (!value) return undefined;
  const unquoted = value.trim().replace(/^['"]|['"]$/g, "");
  const path = unquoted.replace(/^(?:file|path)=/i, "");
  const parts = path.split("/");
  if (!path || path.length > 240 || path.startsWith("/") || path.includes("\\") || parts.includes("") || parts.includes(".") || parts.includes("..")) return undefined;
  return /(?:^|\/)[^/]+\.[A-Za-z0-9_-]{1,12}$/.test(path) ? path : undefined;
}

function fenceMetadata(raw: string) {
  const [rawLanguage = "", ...rest] = raw.trim().split(/\s+/);
  return {
    language: normalizedLanguage(rawLanguage),
    filepath: safeCodeFilepath(rest.find((entry) => /^(?:file|path)=/i.test(entry)) ?? rest[0]),
  };
}

export function syntaxTokens(code: string): SyntaxToken[] {
  const tokens: SyntaxToken[] = [];
  let cursor = 0;

  for (const match of code.matchAll(TOKEN_PATTERN)) {
    const index = match.index ?? 0;
    if (index > cursor) tokens.push({ kind: "plain", content: code.slice(cursor, index) });
    const content = match[0];
    const kind: SyntaxToken["kind"] = content.startsWith("//") || content.startsWith("/*")
      ? "comment"
      : content.startsWith('"') || content.startsWith("'") || content.startsWith("`")
        ? "string"
        : /^\d/.test(content)
          ? "number"
          : KEYWORD_PATTERN.test(content)
            ? "keyword"
            : "plain";
    tokens.push({ kind, content });
    cursor = index + content.length;
  }

  if (cursor < code.length) tokens.push({ kind: "plain", content: code.slice(cursor) });
  return tokens;
}

export function parseChatContent(text: string): ChatContentSegment[] {
  const segments: ChatContentSegment[] = [];
  const fencePattern = /```([^\n`]*)\n?([\s\S]*?)```/g;
  let cursor = 0;

  for (const match of text.matchAll(fencePattern)) {
    const index = match.index ?? 0;
    if (index > cursor) segments.push({ kind: "text", content: text.slice(cursor, index) });
    const metadata = fenceMetadata(match[1] ?? "");
    segments.push({
      kind: "code",
      language: metadata.language,
      filepath: metadata.filepath,
      content: (match[2] ?? "").replace(/\n$/, ""),
    });
    cursor = index + match[0].length;
  }

  if (cursor < text.length) segments.push({ kind: "text", content: text.slice(cursor) });
  return segments.length > 0 ? segments : [{ kind: "text", content: text }];
}

export function parseMemoryCitations(text: string): MemoryCitationSegment[] {
  const segments: MemoryCitationSegment[] = [];
  const citationPattern = /\[Memory:\s*((?:shared|handoffs|workspaces\/[^/\]]+)\/[^\]]+\.(?:md|txt|json|ya?ml))\]/gi;
  let cursor = 0;

  for (const match of text.matchAll(citationPattern)) {
    const index = match.index ?? 0;
    const path = match[1]?.trim();
    const parts = path?.split("/") ?? [];
    if (!path || path.length > 240 || path.includes("\\") || parts.includes("") || parts.includes(".") || parts.includes("..")) continue;
    if (index > cursor) segments.push({ kind: "text", content: text.slice(cursor, index) });
    segments.push({ kind: "memory-citation", path });
    cursor = index + match[0].length;
  }

  if (cursor < text.length) segments.push({ kind: "text", content: text.slice(cursor) });
  return segments.length > 0 ? segments : [{ kind: "text", content: text }];
}

function safeMemoryPath(value: string) {
  const path = value.trim();
  const parts = path.split("/");
  if (!path || path.length > 240 || path.includes("\\") || parts.includes("") || parts.includes(".") || parts.includes("..")) return null;
  return /^(?:shared|handoffs|workspaces\/[^/]+)\/.+\.(?:md|txt|json|ya?ml)$/i.test(path) ? path : null;
}

function artifactCitation(value: string): ArtifactCitationSegment | null {
  const match = /^(File|Symbol|Terminal|Web|Artifact):\s*(cite_[A-Za-z0-9_-]{16,48}\/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48})\|([^\]\r\n]{1,280})$/i.exec(value);
  if (!match) return null;
  const citationKind = match[1].toLowerCase() as ArtifactCitationKind;
  const reference = match[2];
  const target = match[3].trim();
  const sourceKind = reference.split("/")[1]?.split("_")[0];
  const expectedSourceKind: Record<ArtifactCitationKind, string> = {
    file: "file",
    symbol: "file",
    terminal: "terminal",
    web: "web",
    artifact: "artifact",
  };
  if (!target || sourceKind !== expectedSourceKind[citationKind]) return null;
  if ((citationKind === "file" || citationKind === "symbol")) {
    const [path, location = ""] = target.split("#", 2);
    if (!safeRelativePath(path) || (citationKind === "file" && location && !/^L\d+(?:-L?\d+)?$/.test(location)) || (citationKind === "symbol" && !/^[A-Za-z_$][\w$]*$/.test(location))) return null;
  }
  return { kind: "artifact-citation", citationKind, reference, target };
}

function safeRelativePath(value: string) {
  const path = value.trim();
  const parts = path.split("/");
  return Boolean(path) && path.length <= 240 && !path.includes("\\") && !path.startsWith("/") && !parts.includes("") && !parts.includes(".") && !parts.includes("..");
}

export function parseChatCitations(text: string): ChatCitationSegment[] {
  const segments: ChatCitationSegment[] = [];
  const citationPattern = /\[(Memory|File|Symbol|Terminal|Web|Artifact):\s*([^\]]+)\]/gi;
  let cursor = 0;

  for (const match of text.matchAll(citationPattern)) {
    const index = match.index ?? 0;
    const rawKind = match[1]?.toLowerCase();
    const rawValue = match[2] ?? "";
    const memoryPath = rawKind === "memory" ? safeMemoryPath(rawValue) : null;
    const artifact = rawKind === "memory" ? null : artifactCitation(`${match[1]}: ${rawValue}`);
    if (!memoryPath && !artifact) continue;
    if (index > cursor) segments.push({ kind: "text", content: text.slice(cursor, index) });
    segments.push(memoryPath ? { kind: "memory-citation", path: memoryPath } : artifact!);
    cursor = index + match[0].length;
  }

  if (cursor < text.length) segments.push({ kind: "text", content: text.slice(cursor) });
  return segments.length > 0 ? segments : [{ kind: "text", content: text }];
}
