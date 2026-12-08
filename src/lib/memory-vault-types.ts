import { z } from "zod";

export const MAX_MEMORY_VAULT_PINS = 16;

export const memoryWorkspaceKeySchema = z.string().trim().min(1).max(80).regex(/^[a-zA-Z0-9_-]+$/);
export const memoryWorkspaceLabelSchema = z.string().trim().min(1).max(80)
  .refine((label) => !/[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}/i.test(label)
    && !/^(?:server-(?:ssh-|mounted(?:-|$))|browser-browser$)/i.test(label)
    && !/(?:workspaces\/|[\u0000-\u001f\u007f])/i.test(label));
export const memoryServerSelectionSchema = z.string().regex(/^(?:all|[a-f0-9]{64})$/);

export const memoryVaultRelativeMarkdownPathSchema = z.string().trim().min(1).max(180).superRefine((value, context) => {
  const normalized = value.replaceAll("\\", "/").replace(/^\.\//, "");
  const parts = normalized.split("/");
  if (normalized !== value || normalized.startsWith("/") || parts.includes("..") || parts.includes("") || parts.some((part) => part === ".fusion") || ["shared", "handoffs", "workspaces"].includes(parts[0])) {
    context.addIssue({ code: "custom", message: "Use a relative path inside the selected memory folder." });
  }
  if (!/\.md$/i.test(normalized)) {
    context.addIssue({ code: "custom", message: "Agent-written memories must be Markdown files ending in .md." });
  }
});

export const memoryVaultDestinationSchema = z.enum(["default", "workspace", "shared", "handoffs"]);

export const memoryVaultWriteFolderPathSchema = z.string().trim().min(1).max(220).superRefine((value, context) => {
  const normalized = value.replaceAll("\\", "/").replace(/^\.\//, "").replace(/\/$/, "");
  const parts = normalized.split("/");
  const validRoot = parts[0] === "shared"
    || parts[0] === "handoffs"
    || (parts[0] === "workspaces" && parts.length >= 2 && memoryWorkspaceKeySchema.safeParse(parts[1]).success);
  if (normalized !== value || normalized.startsWith("/") || parts.includes("..") || parts.includes(".") || parts.includes("") || parts.some((part) => part === ".fusion") || !validRoot) {
    context.addIssue({ code: "custom", message: "The default memory folder must stay inside Shared, Handoffs, or a named workspace." });
  }
});

export const memoryVaultDirectoryPathSchema = z.string().trim().min(1).max(220).superRefine((value, context) => {
  const normalized = value.replaceAll("\\", "/").replace(/^\.\//, "").replace(/\/$/, "");
  const parts = normalized.split("/");
  const validRoot = (parts[0] === "shared" && parts.length >= 2)
    || (parts[0] === "handoffs" && parts.length >= 2)
    || (parts[0] === "workspaces" && parts.length >= 3);
  if (normalized !== value || normalized.startsWith("/") || parts.includes("..") || parts.includes(".") || parts.includes("") || parts.some((part) => part === ".fusion") || !validRoot) {
    context.addIssue({ code: "custom", message: "Memory folders must stay inside Shared, Handoffs, or a named workspace." });
  }
});

export const memoryVaultPathSchema = z.string().trim().min(1).max(240).superRefine((value, context) => {
  const normalized = value.replaceAll("\\", "/").replace(/^\.\//, "");
  const parts = normalized.split("/");
  const validRoot = parts[0] === "shared" || parts[0] === "handoffs" || (parts[0] === "workspaces" && parts.length >= 3);
  const validExtension = /\.(md|txt|json|ya?ml)$/i.test(normalized);
  if (normalized !== value || normalized.startsWith("/") || parts.some((part) => !part || part === ".." || part === "." || part.toLowerCase() === ".fusion" || /[:\u0000-\u001f\u007f\uD800-\uDFFF]/u.test(part)) || !validRoot) {
    context.addIssue({ code: "custom", message: "Memory paths must stay inside shared, handoffs, or workspaces/<workspace>." });
  }
  if (!validExtension) {
    context.addIssue({ code: "custom", message: "Memory files must use .md, .txt, .json, .yaml, or .yml." });
  }
});

export const memoryVaultConfigSchema = z.object({
  version: z.literal(1),
  includeShared: z.boolean(),
  selectedPaths: z.array(memoryVaultPathSchema).max(MAX_MEMORY_VAULT_PINS),
  defaultWriteFolder: memoryVaultWriteFolderPathSchema.optional(),
  serverSelection: memoryServerSelectionSchema.optional(),
  workspacePresentation: z.object({
    label: z.string().trim().min(1).max(80).optional(),
    archived: z.boolean().optional(),
  }).optional(),
});

export const memoryVaultFileSummarySchema = z.object({
  path: memoryVaultPathSchema,
  size: z.number().int().nonnegative(),
  updatedAt: z.number().int().nonnegative(),
  hash: z.string().regex(/^[a-f0-9]{64}$/),
});

export const memoryVaultDocumentSchema = memoryVaultFileSummarySchema.extend({
  content: z.string().max(100_000),
});

export const memoryVaultRevisionIdSchema = z.string().trim().min(1).max(80).regex(/^[0-9]+-[a-f0-9-]+$/);

export const memoryVaultRevisionReasonSchema = z.enum(["overwrite", "delete", "restore"]);

export const memoryVaultRevisionSummarySchema = z.object({
  id: memoryVaultRevisionIdSchema,
  path: memoryVaultPathSchema,
  createdAt: z.number().int().nonnegative(),
  reason: memoryVaultRevisionReasonSchema,
  size: z.number().int().nonnegative().max(100_000),
  hash: z.string().regex(/^[a-f0-9]{64}$/),
});

export const memoryVaultRevisionSchema = memoryVaultRevisionSummarySchema.extend({
  content: z.string().max(100_000),
});

export const memoryVaultContextSchema = z.object({
  workspaceKey: memoryWorkspaceKeySchema,
  defaultWriteFolder: memoryVaultWriteFolderPathSchema,
  inventory: z.array(memoryVaultFileSummarySchema).max(500),
  loaded: z.array(memoryVaultDocumentSchema).max(16),
  truncated: z.boolean(),
});

export type MemoryVaultConfig = z.infer<typeof memoryVaultConfigSchema>;
export type MemoryVaultFileSummary = z.infer<typeof memoryVaultFileSummarySchema>;
export type MemoryVaultDocument = z.infer<typeof memoryVaultDocumentSchema>;
export type MemoryVaultRevision = z.infer<typeof memoryVaultRevisionSchema>;
export type MemoryVaultRevisionReason = z.infer<typeof memoryVaultRevisionReasonSchema>;
export type MemoryVaultRevisionSummary = z.infer<typeof memoryVaultRevisionSummarySchema>;
export type MemoryVaultContext = z.infer<typeof memoryVaultContextSchema>;
export type MemoryVaultDirectoryPath = z.infer<typeof memoryVaultDirectoryPathSchema>;

export type MemoryWorkspaceSummary = {
  key: string;
  label: string;
  kind: "browser" | "mounted" | "ssh" | "archived";
  connected: boolean;
  archived?: boolean;
  memoryCount: number;
  serverId?: string;
  serverLabel?: string;
  branchLabel?: string;
};

export function memoryVaultPathLabel(path: string, workspaces: readonly Pick<MemoryWorkspaceSummary, "key" | "label">[]) {
  const [root, ...parts] = path.split("/");
  if (root === "shared") return ["Shared", ...parts].join(" / ");
  if (root === "handoffs") return ["Handoffs", ...parts].join(" / ");
  if (root === "workspaces") {
    const [key, ...subpath] = parts;
    const label = workspaces.find((workspace) => workspace.key === key)?.label
      ?? (key?.startsWith("server-ssh-") ? "Disconnected server" : "Workspace");
    return [label, ...subpath].join(" / ");
  }
  return path;
}

export const DEFAULT_MEMORY_VAULT_CONFIG: MemoryVaultConfig = {
  version: 1,
  includeShared: true,
  selectedPaths: [],
};

export function memoryWorkspaceKey(mode: "browser" | "server", connectionId?: string, workspaceRoot?: string) {
  const raw = mode === "browser"
    ? "browser"
    : `${connectionId || "mounted"}${workspaceRoot && workspaceRoot !== "." ? `-${workspaceRoot}` : ""}`;
  const safe = raw.replace(/[^a-zA-Z0-9_-]/g, "-").slice(0, 72);
  return memoryWorkspaceKeySchema.parse(`${mode}-${safe || "default"}`);
}

export function pathBelongsToWorkspace(filePath: string, workspaceKey: string) {
  return filePath.startsWith(`workspaces/${workspaceKey}/`);
}

export function memoryWorkspaceServerGroup(key: string) {
  if (key === "browser-browser" || key === "server-mounted" || key.startsWith("server-mounted-")) return "location/local";
  return /^server-ssh-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}(?=$|-)/i.exec(key)?.[0] ?? key;
}

export function canonicalMemoryServerWorkspaceKey(key: string) {
  const group = memoryWorkspaceServerGroup(key);
  return group === "location/local" ? "server-mounted" : group;
}

export function pathBelongsToMemoryServer(path: string, workspaceKey: string) {
  const key = /^workspaces\/([^/]+)(?:\/|$)/.exec(path)?.[1];
  return !!key && memoryWorkspaceServerGroup(key) === memoryWorkspaceServerGroup(workspaceKey);
}

export function resolveMemoryVaultWritePath(
  destination: z.infer<typeof memoryVaultDestinationSchema>,
  relativePath: string,
  workspaceKey: string,
  defaultWriteFolder?: string,
) {
  const safeRelativePath = memoryVaultRelativeMarkdownPathSchema.parse(relativePath);
  const workspaceFolder = `workspaces/${memoryWorkspaceKeySchema.parse(workspaceKey)}`;
  const prefix = destination === "default"
    ? memoryVaultWriteFolderPathSchema.parse(defaultWriteFolder ?? workspaceFolder)
    : destination === "workspace"
      ? workspaceFolder
      : destination;
  return memoryVaultPathSchema.parse(`${prefix}/${safeRelativePath}`);
}
