import {
  isFileUIPart,
  isTextUIPart,
  type UIMessage,
} from "ai";
import type { ChatAttachmentKind } from "@/lib/chat-attachment-types";
import type { EditorFile, FileChange } from "@/lib/editor-types";
import type { GitChange } from "@/lib/git-status";

export type FusionAttachmentData = {
  name: string;
  mediaType: string;
  kind: ChatAttachmentKind;
  bytes: number;
};

export type ExplorerRow = {
  kind: "directory" | "file";
  path: string;
  name: string;
  depth: number;
};

export type WorkspaceTreeSelection = Pick<ExplorerRow, "kind" | "path">;

export type BrowserWorkspaceSnapshot = {
  files: EditorFile[];
  folders: string[];
  expandedFolders: string[];
  selectedFolder: string;
  selectedTreeEntry: WorkspaceTreeSelection;
  activePath: string;
  openPaths: string[];
};

export function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

export function isFileChange(value: unknown): value is FileChange {
  return (
    isRecord(value) &&
    typeof value.path === "string" &&
    typeof value.language === "string" &&
    typeof value.content === "string" &&
    (value.mode === "create" || value.mode === "overwrite") &&
    typeof value.explanation === "string"
  );
}

export function languageForPath(filePath: string) {
  const extension = filePath.split(".").pop()?.toLowerCase();
  const languages: Record<string, string> = {
    css: "css",
    html: "html",
    js: "javascript",
    json: "json",
    jsx: "javascript",
    md: "markdown",
    py: "python",
    ts: "typescript",
    tsx: "typescript",
    yaml: "yaml",
    yml: "yaml",
  };
  return languages[extension ?? ""] ?? "plaintext";
}

export function shortToolName(type: string) {
  return type
    .replace(/^tool-/, "")
    .replace(/^workflow-/, "")
    .replace(/([a-z])([A-Z])/g, "$1 $2")
    .replaceAll("-", " ");
}

export function fileName(path: string) {
  return path.split("/").at(-1) ?? path;
}

export function normalizedWorkspacePath(input: string) {
  return input.trim().replaceAll("\\", "/").replace(/^\.\//, "").replace(/\/+$/, "");
}

export function parentDirectory(input: string) {
  const normalized = normalizedWorkspacePath(input);
  const index = normalized.lastIndexOf("/");
  return index < 0 ? "" : normalized.slice(0, index);
}

export function directoryAncestors(input: string) {
  const parts = normalizedWorkspacePath(input).split("/").filter(Boolean);
  const directories: string[] = [];
  for (let index = 1; index < parts.length; index += 1) {
    directories.push(parts.slice(0, index).join("/"));
  }
  return directories;
}

export function buildExplorerRows(
  files: EditorFile[],
  directories: string[],
  expandedDirectories: string[],
) {
  const allDirectories = new Set<string>();
  for (const directory of directories) {
    const normalized = normalizedWorkspacePath(directory);
    if (!normalized) continue;
    allDirectories.add(normalized);
    directoryAncestors(`${normalized}/placeholder`).forEach((ancestor) => allDirectories.add(ancestor));
  }
  for (const file of files) {
    directoryAncestors(file.path).forEach((directory) => allDirectories.add(directory));
  }

  const expanded = new Set(expandedDirectories);
  const rows: ExplorerRow[] = [];
  const appendDirectory = (directory: string, depth: number) => {
    rows.push({ kind: "directory", path: directory, name: fileName(directory), depth });
    if (!expanded.has(directory)) return;
    const childDirectories = [...allDirectories]
      .filter((candidate) => parentDirectory(candidate) === directory)
      .sort((left, right) => left.localeCompare(right));
    childDirectories.forEach((child) => appendDirectory(child, depth + 1));
    files
      .filter((file) => parentDirectory(file.path) === directory)
      .sort((left, right) => left.path.localeCompare(right.path))
      .forEach((file) => rows.push({ kind: "file", path: file.path, name: fileName(file.path), depth: depth + 1 }));
  };

  [...allDirectories]
    .filter((directory) => parentDirectory(directory) === "")
    .sort((left, right) => left.localeCompare(right))
    .forEach((directory) => appendDirectory(directory, 0));
  files
    .filter((file) => parentDirectory(file.path) === "")
    .sort((left, right) => left.path.localeCompare(right.path))
    .forEach((file) => rows.push({ kind: "file", path: file.path, name: fileName(file.path), depth: 0 }));
  return rows;
}

export function messageText(message: UIMessage) {
  return message.parts
    .filter(isTextUIPart)
    .map((part) => part.text)
    .filter((text) => !text.startsWith("[Fusion attachment:"))
    .join("\n")
    .trim();
}

export function fusionAttachmentData(part: UIMessage["parts"][number]): FusionAttachmentData | null {
  if (part.type !== "data-fusion-attachment" || !("data" in part) || !part.data || typeof part.data !== "object") return null;
  const data = part.data as Partial<FusionAttachmentData>;
  if (
    typeof data.name !== "string" ||
    typeof data.mediaType !== "string" ||
    typeof data.bytes !== "number" ||
    (data.kind !== "text" && data.kind !== "image")
  ) return null;
  return data as FusionAttachmentData;
}

export function dataUrlBytes(url: string) {
  const base64 = url.split(",", 2)[1] ?? "";
  return Math.max(0, Math.floor((base64.length * 3) / 4) - (base64.endsWith("==") ? 2 : base64.endsWith("=") ? 1 : 0));
}

export function compactHistoricalAttachments<Message extends UIMessage>(messages: Message[]): Message[] {
  return messages.map((message, index) => {
    if (index === messages.length - 1 && message.role === "user") return message;
    const parts: UIMessage["parts"] = [];
    for (const part of message.parts) {
      if (isFileUIPart(part)) {
        parts.push({ type: "text", text: `[Previously attached: ${part.filename ?? "file"} · ${part.mediaType}]` });
        continue;
      }
      const data = fusionAttachmentData(part);
      if (data) {
        parts.push({ type: "text", text: `[Previously attached: ${data.name} · ${data.mediaType}]` });
        continue;
      }
      if (isTextUIPart(part) && part.text.startsWith("[Fusion attachment:")) continue;
      parts.push(part);
    }
    return { ...message, parts };
  });
}

export function shortSessionTitle(value: string) {
  const normalized = value.replace(/\s+/g, " ").trim();
  if (!normalized) return "Untitled session";
  return normalized.length > 46 ? `${normalized.slice(0, 43)}…` : normalized;
}

export function createThreadId() {
  const randomPart = globalThis.crypto?.randomUUID?.() ??
    `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`;
  return `fusion-${randomPart}`;
}

export function cloneFiles(files: EditorFile[]) {
  return files.map((file) => ({ ...file }));
}

export function buildPreviewDocument(files: EditorFile[], activePath: string) {
  const htmlFile = files.find((file) => file.path === "index.html") ??
    files.find((file) => file.path === "public/index.html") ??
    files.find((file) => file.path === activePath && file.language === "html") ??
    files.find((file) => file.language === "html");
  if (!htmlFile) return { available: false, document: "" };

  const styles = files
    .filter((file) => file.language === "css")
    .map((file) => `/* ${file.path} */\n${file.content}`)
    .join("\n\n");
  const scripts = files
    .filter((file) => file.language === "javascript")
    .map((file) => `// ${file.path}\n${file.content}`)
    .join("\n\n");

  let document = htmlFile.content;
  const styleTag = styles ? `<style data-fusion-preview>\n${styles}\n</style>` : "";
  const scriptTag = scripts ? `<script data-fusion-preview>\n${scripts}\n<\/script>` : "";
  document = /<\/head>/i.test(document)
    ? document.replace(/<\/head>/i, `${styleTag}</head>`)
    : `${styleTag}${document}`;
  document = /<\/body>/i.test(document)
    ? document.replace(/<\/body>/i, `${scriptTag}</body>`)
    : `${document}${scriptTag}`;
  return { available: true, document };
}

export function gitStatusLabel(change: GitChange) {
  if (change.untracked) return "U";
  if (change.staged && change.unstaged) return `${change.staged}${change.unstaged}`;
  return change.staged ?? change.unstaged ?? "M";
}

export function gitChangePaths(change: GitChange) {
  return change.originalPath ? [change.path, change.originalPath] : [change.path];
}
