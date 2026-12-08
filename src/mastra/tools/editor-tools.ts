import { createTool } from "@mastra/core/tools";
import { z } from "zod";
import {
  editorSnapshotSchema,
  fileChangeSchema,
  type EditorRequestContext,
} from "@/lib/editor-types";
import { agentAccessModeSchema, requiresAgentApproval, type AgentAccessMode, type UserToolPolicy, userToolPolicySchema } from "@/lib/agent-access";
import { recordEditorCitationSources } from "@/lib/artifact-citations";
import { MOUNTED_EXECUTION_UNAVAILABLE } from "@/lib/terminal-policy";

const editorContextSchema = z.object({
  "editor-state": editorSnapshotSchema,
  "mutation-authorized": z.boolean().optional(),
  "agent-access-mode": agentAccessModeSchema.optional(),
  "user-tool-policy": userToolPolicySchema.optional(),
  "citation-owner-id": z.string().min(1).max(160).optional(),
  "citation-evidence-id": z.string().regex(/^cite_[A-Za-z0-9_-]{16,48}$/).optional(),
  "workspace-root": z.string().max(96).optional(),
});

const citationReferenceSchema = z.object({
  reference: z.string().regex(/^cite_[A-Za-z0-9_-]{16,48}\/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}$/),
  kind: z.enum(["file", "terminal", "web", "artifact"]),
  label: z.string().min(1).max(280),
});

const readEditorOutputSchema = editorSnapshotSchema.extend({
  citations: z.array(citationReferenceSchema).max(20).optional(),
});

function safeRelativePath(filePath: string) {
  const normalized = filePath.replaceAll("\\", "/").replace(/^\.\//, "");

  if (
    !normalized ||
    normalized.startsWith("/") ||
    normalized.split("/").includes("..")
  ) {
    throw new Error("File paths must stay inside the active workspace.");
  }

  return normalized;
}

export const readEditorTool = createTool({
  id: "read-editor-state",
  description:
    "Read the exact current Monaco workspace, including every loaded file, the active file, versions, and selection.",
  inputSchema: z.object({
    paths: z.array(z.string().min(1).max(240)).max(20).optional().describe("Focused workspace-relative paths from getRepositoryContext. Omit only when the complete loaded snapshot is necessary."),
  }),
  outputSchema: readEditorOutputSchema,
  requestContextSchema: editorContextSchema,
  mcp: {
    annotations: {
      title: "Read editor",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  execute: async ({ paths }, context) => {
    const snapshot = context?.requestContext?.get(
      "editor-state",
    ) as EditorRequestContext["editor-state"] | undefined;

    if (!snapshot) {
      throw new Error("The editor state was not attached to this request.");
    }

    const requested = new Set(paths?.map(safeRelativePath) ?? []);
    if (snapshot.activePath) requested.add(snapshot.activePath);
    const output = requested.size === 0
      ? structuredClone(snapshot)
      : structuredClone({
          ...snapshot,
          files: snapshot.files.filter((file) => requested.has(file.path)),
        });
    const citations = await recordEditorCitationSources({
      ownerId: context?.requestContext?.get("citation-owner-id"),
      evidenceId: context?.requestContext?.get("citation-evidence-id"),
      files: output.files,
    }).catch(() => []);
    return citations.length > 0 ? { ...output, citations } : output;
  },
});

export const applyCodeChangeTool = createTool({
  id: "apply-code-change",
  description:
    "Propose creating a file or replacing the complete contents of an existing Monaco file. Every file mutation is approval-gated by the chat route.",
  inputSchema: fileChangeSchema,
  outputSchema: fileChangeSchema.extend({
    applied: z.boolean(),
    version: z.number().int().positive(),
  }),
  requestContextSchema: editorContextSchema,
  mcp: {
    annotations: {
      title: "Apply code change",
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: false,
    },
  },
  execute: async (change, context) => {
    const snapshot = context?.requestContext?.get(
      "editor-state",
    ) as EditorRequestContext["editor-state"] | undefined;
    const safePath = safeRelativePath(change.path);
    const existing = snapshot?.files.find((file) => file.path === safePath);

    if (change.mode === "create" && existing) {
      throw new Error(`${safePath} already exists; request an overwrite instead.`);
    }

    if (change.mode === "overwrite" && !existing) {
      throw new Error(`${safePath} does not exist; request a file creation instead.`);
    }

    return {
      ...change,
      path: safePath,
      applied: true,
      version: (existing?.version ?? 0) + 1,
    };
  },
});

export const runTerminalCommandTool = createTool({
  id: "run-terminal-command",
  description: MOUNTED_EXECUTION_UNAVAILABLE,
  requireApproval: (_input, context) => {
    const mode = context?.requestContext?.["agent-access-mode"] as AgentAccessMode | undefined;
    const policy = context?.requestContext?.["user-tool-policy"] as UserToolPolicy | undefined;
    return requiresAgentApproval("runTerminalCommand", mode ?? "ask", policy);
  },
  inputSchema: z.object({
    command: z
      .string()
      .min(1)
      .max(80)
      .describe('Executable, optionally followed by simple flags such as "npm --version".'),
    args: z.array(z.string().max(500)).max(40).default([]),
    cwd: z.string().max(240).default("."),
    reason: z.string().min(1).max(500),
  }),
  outputSchema: z.object({
    command: z.string(),
    exitCode: z.number().int(),
    stdout: z.string(),
    stderr: z.string(),
    citation: citationReferenceSchema.optional(),
  }),
  mcp: {
    annotations: {
      title: "Run terminal command",
      readOnlyHint: false,
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    },
  },
  requestContextSchema: editorContextSchema,
  execute: async () => {
    throw new Error(MOUNTED_EXECUTION_UNAVAILABLE);
  },
});
