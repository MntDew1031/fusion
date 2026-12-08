import { z } from "zod";
import { workspaceRootSchema } from "@/lib/workspace-root";

const sha256Schema = z.string().regex(/^[a-f0-9]{64}$/);

export const codeApplyPathSchema = z.string().trim().min(1).max(240).refine((value) => {
  if (value.includes("\\") || value.startsWith("/") || value.endsWith("/")) return false;
  const segments = value.split("/");
  return segments.every((segment) => segment !== "" && segment !== "." && segment !== "..");
}, "Code Apply paths must be canonical and stay inside the active workspace.");

export const codeApplyReceiptRequestSchema = z.object({
  executionId: z.string().uuid(),
  threadId: z.string().min(1).max(160),
  sourceMessageId: z.string().min(1).max(200),
  sourcePartIndex: z.number().int().nonnegative().max(1_000),
  workspaceMode: z.enum(["browser", "server"]),
  workspaceConnectionId: z.string().trim().min(1).max(80).optional(),
  workspaceRoot: workspaceRootSchema.default("."),
  path: codeApplyPathSchema,
  language: z.string().trim().min(1).max(40),
  mode: z.enum(["create", "overwrite"]),
  baseVersion: z.number().int().nonnegative(),
  beforeContent: z.string().max(250_000),
  proposedContent: z.string().max(250_000),
  policyDecision: z.enum(["approved", "rejected"]),
  outcome: z.enum(["rejected", "reviewed", "applied", "conflict", "failed"]),
  checkpointId: z.string().min(1).max(160).nullable().default(null),
  detail: z.string().trim().max(300).nullable().default(null),
}).superRefine((value, context) => {
  const rejected = value.policyDecision === "rejected";
  if (rejected !== (value.outcome === "rejected")) {
    context.addIssue({ code: "custom", path: ["outcome"], message: "Rejected decisions must produce a rejected outcome, and approved decisions cannot." });
  }
  if (value.mode === "create" && (value.baseVersion !== 0 || value.beforeContent !== "")) {
    context.addIssue({ code: "custom", path: ["baseVersion"], message: "File creation must start from an empty version-zero base." });
  }
  const mounted = value.workspaceMode === "server" && (!value.workspaceConnectionId || value.workspaceConnectionId === "mounted");
  const needsCheckpoint = value.outcome === "applied" || (!mounted && (value.outcome === "conflict" || value.outcome === "failed"));
  if (needsCheckpoint && !value.checkpointId) {
    context.addIssue({ code: "custom", path: ["checkpointId"], message: "Mutation attempts require a recoverable checkpoint identity." });
  }
});

export const codeApplyReceiptEventSchema = z.object({
  executionId: z.string().uuid(),
  threadId: z.string().min(1).max(160),
  sourceMessageId: z.string().min(1).max(200),
  sourcePartIndex: z.number().int().nonnegative().max(1_000),
  workspaceKey: z.string().trim().min(1).max(120),
  path: codeApplyPathSchema,
  language: z.string().trim().min(1).max(40),
  mode: z.enum(["create", "overwrite"]),
  baseVersion: z.number().int().nonnegative(),
  baseContentHash: sha256Schema,
  proposedContentHash: sha256Schema,
  additions: z.number().int().nonnegative(),
  removals: z.number().int().nonnegative(),
  policyDecision: z.enum(["approved", "rejected"]),
  outcome: z.enum(["rejected", "reviewed", "applied", "conflict", "failed"]),
  checkpointId: z.string().min(1).max(160).nullable(),
  detail: z.string().trim().max(300).nullable(),
});

export const codeApplyReceiptResultSchema = codeApplyReceiptEventSchema.extend({
  workflowRunId: z.string().min(1),
  recordedAt: z.string().datetime(),
});

export type CodeApplyReceiptRequest = z.infer<typeof codeApplyReceiptRequestSchema>;
export type CodeApplyReceiptEvent = z.infer<typeof codeApplyReceiptEventSchema>;
export type CodeApplyReceiptResult = z.infer<typeof codeApplyReceiptResultSchema>;
