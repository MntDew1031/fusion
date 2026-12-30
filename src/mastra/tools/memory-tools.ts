import { createTool } from "@mastra/core/tools";
import { z } from "zod";
import { agentAccessModeSchema, requiresAgentApproval, userToolPolicySchema } from "@/lib/agent-access";
import { chatMemoryPathAllowed, chatMemoryPrivatePath, chatMemoryPublicPath } from "@/lib/chat-server-memory";
import {
  memoryVaultContextSchema,
  memoryVaultDestinationSchema,
  memoryVaultDocumentSchema,
  memoryVaultPathSchema,
  memoryVaultRelativeMarkdownPathSchema,
  resolveMemoryVaultWritePath,
} from "@/lib/memory-vault-types";
import {
  readMemoryDocument,
  searchMemoryDocuments,
  writeMemoryDocument,
  MemoryVaultConflictError,
} from "@/lib/memory-vault";

const memoryRequestContextSchema = z.object({
  "memory-owner-id": z.string().min(1).max(160),
  "web-code-workspace-enabled": z.boolean().optional(),
  "memory-vault": memoryVaultContextSchema,
  "agent-access-mode": agentAccessModeSchema.optional(),
  "user-tool-policy": userToolPolicySchema.optional(),
});

const inspectMemoryVaultArguments = z.discriminatedUnion("action", [
  z.object({ action: z.literal("search"), query: z.string().trim().min(2).max(160) }).strict(),
  z.object({ action: z.literal("read"), path: memoryVaultPathSchema }).strict(),
]);

// Local providers may only inspect top-level JSON Schema properties. Keep all
// choices visible there, then enforce the action-specific contract at runtime.
const inspectMemoryVaultInputSchema = z.object({
  action: z.enum(["search", "read"]),
  query: z.string().nullish().describe("Search text, 2 to 160 characters after trimming; search only."),
  path: z.string().nullish().describe("Exact Memory Vault inventory path; read only."),
}).strict().transform((input, context) => {
  const result = inspectMemoryVaultArguments.safeParse({
    action: input.action,
    ...(input.query != null ? { query: input.query } : {}),
    ...(input.path != null ? { path: input.path } : {}),
  });
  if (result.success) return result.data;
  for (const issue of result.error.issues) context.addIssue({ ...issue });
  return z.NEVER;
});

export const inspectMemoryVaultTool = createTool({
  id: "inspect-memory-vault",
  description: "Search or read the signed-in user's portable Memory Vault. Search spans shared, workspace, and handoff memories; read uses an exact path from the vault inventory.",
  inputSchema: inspectMemoryVaultInputSchema,
  outputSchema: z.union([
    z.object({ action: z.literal("search"), matches: z.array(z.object({ path: memoryVaultPathSchema, excerpt: z.string(), updatedAt: z.number() })).max(20) }),
    z.object({ action: z.literal("read"), document: memoryVaultDocumentSchema }),
  ]),
  requestContextSchema: memoryRequestContextSchema,
  mcp: { annotations: { title: "Inspect Memory Vault", readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false } },
  execute: async (input, context) => {
    const ownerId = context?.requestContext?.get("memory-owner-id");
    if (!ownerId) throw new Error("The authenticated Memory Vault owner was not attached to this request.");
    const scope = context?.requestContext?.get("web-code-workspace-enabled") === false
      ? context.requestContext.get("memory-vault")
      : undefined;
    if (input.action === "read") {
      const path = scope ? chatMemoryPrivatePath(ownerId, scope, input.path) : input.path;
      if (!path) throw new Error("That note is outside this chat's server memory.");
      const document = await readMemoryDocument(ownerId, path).catch((error: unknown) => {
        if (scope) throw new Error("That memory note could not be read.");
        throw error;
      });
      return { action: "read" as const, document: scope ? { ...document, path: chatMemoryPublicPath(ownerId, document.path) } : document };
    }
    const matches = await searchMemoryDocuments(ownerId, input.query, 20, scope ? (path) => chatMemoryPathAllowed(path, scope.workspaceKey) : undefined)
      .catch((error: unknown) => {
        if (scope) throw new Error("This chat's server memory could not be searched.");
        throw error;
      });
    return { action: "search" as const, matches: scope ? matches.map((match) => ({ ...match, path: chatMemoryPublicPath(ownerId, match.path) })) : matches };
  },
});

export const writeMemoryVaultTool = createTool({
  id: "write-memory-vault",
  description: "Create or update a Markdown note in the signed-in user's portable Memory Vault. Use destination default unless the user explicitly names Workspace, Shared, or Handoffs. The default destination is selected beside the chat prompt and may be any permitted Memory Vault folder. Pass only a relative .md path such as preferences/food.md; Fusion resolves the protected vault folder. Read an existing note first and supply its expected hash. Never use this for workspace source code.",
  inputSchema: z.object({
    destination: memoryVaultDestinationSchema,
    relativePath: memoryVaultRelativeMarkdownPathSchema,
    content: z.string().max(100_000),
    mode: z.enum(["create", "overwrite"]),
    expectedHash: z.string().regex(/^[a-f0-9]{64}$/).optional(),
    explanation: z.string().trim().min(1).max(1_000),
  }),
  outputSchema: memoryVaultDocumentSchema.extend({ applied: z.literal(true), explanation: z.string() }),
  requestContextSchema: memoryRequestContextSchema,
  requireApproval: (_input, context) => requiresAgentApproval(
    "writeMemoryVault",
    (context?.requestContext?.["agent-access-mode"] as "ask" | "approve-edits" | "full-access" | undefined) ?? "ask",
    context?.requestContext?.["user-tool-policy"] as z.infer<typeof userToolPolicySchema> | undefined,
  ),
  mcp: { annotations: { title: "Write Memory Vault", readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false } },
  execute: async ({ explanation, ...input }, context) => {
    const ownerId = context?.requestContext?.get("memory-owner-id");
    if (!ownerId) throw new Error("The authenticated Memory Vault owner was not attached to this request.");
    const memoryVault = context?.requestContext?.get("memory-vault");
    const scoped = context?.requestContext?.get("web-code-workspace-enabled") === false;
    const path = resolveMemoryVaultWritePath(
      input.destination,
      input.relativePath,
      memoryVault.workspaceKey,
      memoryVault.defaultWriteFolder,
    );
    if (scoped && !chatMemoryPathAllowed(path, memoryVault.workspaceKey)) {
      throw new Error("That folder is outside this chat's server memory.");
    }
    const document = await writeMemoryDocument(ownerId, { ...input, path }).catch((error: unknown) => {
      if (scoped && !(error instanceof MemoryVaultConflictError)) throw new Error("The memory note could not be saved.");
      throw error;
    });
    return {
      ...document,
      path: scoped ? chatMemoryPublicPath(ownerId, document.path) : document.path,
      applied: true as const,
      explanation,
    };
  },
});
