import type { FileUIPart } from "ai";

export const CHAT_ATTACHMENT_LIMITS = {
  maxFiles: 12,
  maxImages: 3,
  maxTotalBytes: 1_250_000,
  maxTextBytes: 160_000,
  maxImageBytes: 800_000,
} as const;

export type ChatAttachmentKind = "text" | "image";

export type ChatAttachmentSummary = {
  name: string;
  mediaType: string;
  kind: ChatAttachmentKind;
  bytes: number;
};

export interface PendingComposerAttachment {
  readonly id: string;
  readonly part: FileUIPart;
  readonly bytes: number;
  readonly kind: ChatAttachmentKind;
}

const TEXT_EXTENSIONS = new Set([
  "c", "cc", "conf", "cpp", "cs", "css", "csv", "dockerfile", "env", "go",
  "graphql", "h", "hpp", "html", "ini", "java", "js", "json", "jsx", "kt",
  "kts", "less", "lock", "lua", "md", "mdx", "mjs", "mts", "php", "properties",
  "py", "rb", "rs", "sass", "scss", "sh", "sql", "svelte", "swift", "tf", "toml",
  "ts", "tsx", "txt", "vue", "xml", "yaml", "yml", "zsh",
]);

const TEXT_MEDIA_TYPES = new Set([
  "application/graphql",
  "application/javascript",
  "application/json",
  "application/ld+json",
  "application/sql",
  "application/toml",
  "application/typescript",
  "application/x-httpd-php",
  "application/x-javascript",
  "application/x-sh",
  "application/x-yaml",
  "application/xml",
  "application/yaml",
]);

export const CHAT_ATTACHMENT_ACCEPT = [
  "image/png",
  "image/jpeg",
  "image/webp",
  "image/gif",
  "text/*",
  ...[...TEXT_EXTENSIONS].map((extension) => `.${extension}`),
].join(",");

export function normalizeChatAttachmentName(value: string) {
  return value.replaceAll("\\", "/").replace(/^\.\//, "").trim();
}

export function chatAttachmentExtension(filename: string) {
  const leaf = normalizeChatAttachmentName(filename).split("/").at(-1) ?? "";
  if (leaf.toLowerCase() === "dockerfile") return "dockerfile";
  const dot = leaf.lastIndexOf(".");
  return dot >= 0 ? leaf.slice(dot + 1).toLowerCase() : "";
}

export function classifyChatAttachment(filename: string, mediaType: string): ChatAttachmentKind | null {
  const normalizedMediaType = mediaType.split(";", 1)[0].trim().toLowerCase();
  if (["image/png", "image/jpeg", "image/webp", "image/gif"].includes(normalizedMediaType)) {
    return "image";
  }
  if (
    normalizedMediaType.startsWith("text/") ||
    TEXT_MEDIA_TYPES.has(normalizedMediaType) ||
    TEXT_EXTENSIONS.has(chatAttachmentExtension(filename))
  ) {
    return "text";
  }
  return null;
}

export function inferChatAttachmentMediaType(filename: string, mediaType: string) {
  const provided = mediaType.split(";", 1)[0].trim().toLowerCase();
  if (provided) return provided;
  const extension = chatAttachmentExtension(filename);
  const inferred = {
    gif: "image/gif",
    jpeg: "image/jpeg",
    jpg: "image/jpeg",
    json: "application/json",
    md: "text/markdown",
    png: "image/png",
    svg: "text/plain",
    ts: "text/typescript",
    tsx: "text/typescript",
    webp: "image/webp",
    yaml: "application/yaml",
    yml: "application/yaml",
  }[extension];
  return inferred ?? "text/plain";
}

export function formatAttachmentBytes(bytes: number) {
  if (bytes < 1_000) return `${bytes} B`;
  if (bytes < 1_000_000) return `${Math.round(bytes / 1_000)} KB`;
  return `${(bytes / 1_000_000).toFixed(1)} MB`;
}

export function readChatAttachmentDataUrl(file: File, mediaType: string) {
  return new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(new Error(`Fusion could not read “${file.name}”.`));
    reader.onload = () => resolve(String(reader.result));
    reader.readAsDataURL(file.type === mediaType ? file : new Blob([file], { type: mediaType }));
  });
}
