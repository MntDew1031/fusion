import { z } from "zod";
import { hasValidUnicode } from "./native-file-proposal-schema";

export const NATIVE_WORKSPACE_TOOL_NAMES = ["listDirectory", "readFile", "readFileRange", "searchFiles", "createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"] as const;
export const NATIVE_WORKSPACE_APPROVAL_TOOL_NAMES = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"] as const;
export const NATIVE_WORKSPACE_OUTSIDE_EDIT_TOOL_NAMES = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath"] as const;
export const NATIVE_WORKSPACE_TEXT_BYTES = 262_144;
export const NATIVE_WORKSPACE_FRAGMENT_BYTES = 16_384;
export const NATIVE_WORKSPACE_RESULT_BYTES = 2_097_152;
export const NATIVE_WORKSPACE_READ_CONTEXT_BYTES = 1_048_576;
export const NATIVE_WORKSPACE_RESULTS_PER_TURN_BYTES = 8_388_608;
export const NATIVE_WORKSPACE_FAILURE_BYTES = 4096;
// A real coding task is read-many, edit-some, run tests, read the failures,
// fix, re-run. 24 cut that off mid-task. The per-result byte budgets below,
// not this count, remain the guard against unbounded context growth.
// ponytail: one flat count for chat and Local Worker; split per profile only
// if the two workloads actually need different ceilings.
export const NATIVE_WORKSPACE_MAX_CALLS = 96;
export const nativeWorkspaceIDSchema = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
export const nativeWorkspaceToolNameSchema = z.enum(NATIVE_WORKSPACE_TOOL_NAMES);
export type NativeWorkspaceToolName = z.infer<typeof nativeWorkspaceToolNameSchema>;
const pathSchema = z.string().min(1).max(1024).refine((value) => hasValidUnicode(value)
  && Buffer.byteLength(value, "utf8") <= 1024 && !/[\\\p{Cc}\p{Cf}]/u.test(value)
  && !value.startsWith("/") && value.split("/").every((part) => part !== "" && part !== "." && part !== ".."), "Use a project-relative path without traversal.");
const outsidePathSchema = z.string().min(1).max(1024).refine((value) => hasValidUnicode(value)
  && Buffer.byteLength(value, "utf8") <= 1024 && !/[\\\p{Cc}\p{Cf}]/u.test(value)
  && value.startsWith("/") && value.slice(1).split("/").every((part) => part !== "" && part !== "." && part !== ".."), "Use a clean absolute path.");
const fullAccessPathSchema = z.union([pathSchema, outsidePathSchema]);
const fullAccessRootPathSchema = z.union([z.literal("."), z.literal("/"), fullAccessPathSchema]);
const rootPathSchema = z.union([z.literal("."), pathSchema]);
const rangeStartLineSchema = z.number().int().min(1).max(262145);
const rangeMaxLinesSchema = z.number().int().min(1).max(200);
const textSchema = z.string().refine((value) => hasValidUnicode(value) && !value.includes("\0")
  && Buffer.byteLength(value, "utf8") <= NATIVE_WORKSPACE_TEXT_BYTES, "Text must fit within 262144 UTF-8 bytes.");
const fragmentSchema = textSchema.refine(value => Buffer.byteLength(value, "utf8") <= NATIVE_WORKSPACE_FRAGMENT_BYTES);
const hashSchema = z.string().regex(/^[0-9a-f]{64}$/);
export const nativeWorkspaceInputSchemas = {
  listDirectory: z.object({ path: rootPathSchema }).strict(),
  readFile: z.object({ path: pathSchema }).strict(),
  readFileRange: z.object({ path: pathSchema, startLine: rangeStartLineSchema, maxLines: rangeMaxLinesSchema }).strict(),
  searchFiles: z.object({ path: rootPathSchema, query: z.string().min(1).max(256).refine((value) => hasValidUnicode(value) && Buffer.byteLength(value, "utf8") <= 256 && !/[\p{Cc}\p{Cf}]/u.test(value)) }).strict(),
  createFile: z.object({ path: pathSchema, text: textSchema }).strict(),
  replaceFile: z.object({ path: pathSchema, text: textSchema, expectedHash: hashSchema }).strict(),
  editFile: z.object({ path: pathSchema, expectedHash: hashSchema, oldText: fragmentSchema.refine(value => value.length > 0), newText: fragmentSchema }).strict(),
  createDirectory: z.object({ path: pathSchema }).strict(),
  movePath: z.object({ path: pathSchema, destination: pathSchema }).strict(),
  runCommand: z.object({ path: rootPathSchema, command: z.string().min(1).refine(value => hasValidUnicode(value) && !value.includes("\0") && Buffer.byteLength(value, "utf8") <= 8192), timeoutSeconds: z.number().int().min(1).max(120).optional(), requestsNetwork: z.literal(true).optional() }).strict(),
  trashPath: z.object({ path: pathSchema }).strict(),
};
export const nativeWorkspaceFullAccessInputSchemas = {
  listDirectory: z.object({ path: fullAccessRootPathSchema }).strict(),
  readFile: z.object({ path: fullAccessPathSchema }).strict(),
  readFileRange: z.object({ path: fullAccessPathSchema, startLine: rangeStartLineSchema, maxLines: rangeMaxLinesSchema }).strict(),
  searchFiles: z.object({ path: fullAccessRootPathSchema, query: z.string().min(1).max(256).refine((value) => hasValidUnicode(value) && Buffer.byteLength(value, "utf8") <= 256 && !/[\p{Cc}\p{Cf}]/u.test(value)) }).strict(),
  createFile: z.object({ path: fullAccessPathSchema, text: textSchema }).strict(),
  replaceFile: z.object({ path: fullAccessPathSchema, text: textSchema, expectedHash: hashSchema }).strict(),
  editFile: z.object({ path: fullAccessPathSchema, expectedHash: hashSchema, oldText: fragmentSchema.refine(value => value.length > 0), newText: fragmentSchema }).strict(),
  createDirectory: z.object({ path: fullAccessPathSchema }).strict(),
  movePath: z.object({ path: fullAccessPathSchema, destination: fullAccessPathSchema }).strict(),
  runCommand: nativeWorkspaceInputSchemas.runCommand,
  trashPath: z.object({ path: pathSchema }).strict(),
};

/** The exact first Qwen 3.8 Local Worker range-read is deliberately more
 * forgiving than the ordinary range tool. Some OpenAI-compatible Qwen tool
 * templates omit optional range controls or serialize their names with
 * underscores. This accepts only those two aliases, keeps the path schema and
 * unknown-key rejection intact, and normalizes to Fusion's ordinary bounded
 * range contract. Callers must use it for the first Qwen worker call only. */
export const nativeQwenInitialReadFileRangeInputSchema = z.object({
  path: pathSchema,
  startLine: z.literal(1).optional(),
  maxLines: z.literal(20).optional(),
  start_line: z.literal(1).optional(),
  max_lines: z.literal(20).optional(),
}).strict().superRefine((value, context) => {
  const hasCamelCase = value.startLine !== undefined || value.maxLines !== undefined;
  const hasSnakeCase = value.start_line !== undefined || value.max_lines !== undefined;
  if (hasCamelCase && hasSnakeCase) {
    context.addIssue({ code: z.ZodIssueCode.custom, message: "Use one range-control spelling." });
  } else if (hasCamelCase && (value.startLine === undefined || value.maxLines === undefined)) {
    context.addIssue({ code: z.ZodIssueCode.custom, message: "Specify both canonical range controls." });
  } else if (hasSnakeCase && (value.start_line === undefined || value.max_lines === undefined)) {
    context.addIssue({ code: z.ZodIssueCode.custom, message: "Specify both underscored range controls." });
  }
});

export function parseNativeQwenInitialReadFileRangeInput(candidate: unknown): NativeWorkspaceInput {
  const parsed = nativeQwenInitialReadFileRangeInputSchema.parse(candidate);
  return {
    path: parsed.path,
    startLine: parsed.startLine ?? parsed.start_line ?? 1,
    maxLines: parsed.maxLines ?? parsed.max_lines ?? 20,
  };
}

/** Follow-up Qwen Local Worker reads stay deliberately small.  The first
 * compatibility tool accepts the route's omitted or underscored controls; all
 * subsequent reads use the ordinary spelling so the provider sees an explicit
 * bounded request rather than accumulating 16 KiB receipts in a small local
 * context window. */
export const nativeQwenBoundedReadFileRangeInputSchema = z.object({
  path: pathSchema,
  startLine: rangeStartLineSchema,
  maxLines: z.number().int().min(1).max(20),
}).strict();

export function parseNativeQwenBoundedReadFileRangeInput(candidate: unknown): NativeWorkspaceInput {
  const parsed = nativeQwenBoundedReadFileRangeInputSchema.parse(candidate);
  return { path: parsed.path, startLine: parsed.startLine, maxLines: parsed.maxLines };
}
export const nativeWorkspaceDeclaredCommandInputSchema = z.object({
  path: z.literal("."), commandId: nativeWorkspaceIDSchema,
}).strict();
export type NativeWorkspaceInput = { path: string; text?: string; query?: string; destination?: string; expectedHash?: string; startLine?: number; maxLines?: number; oldText?: string; newText?: string; command?: string; timeoutSeconds?: number; commandId?: string; requestsNetwork?: true };
const nativeWorkspaceCommonSchema = {
  grantId: nativeWorkspaceIDSchema,
  projectName: z.string().min(1).refine(value => hasValidUnicode(value) && Buffer.byteLength(value, "utf8") <= 256 && !/[\u0000-\u001f\u007f-\u009f]/u.test(value)).optional(),
  tools: z.array(nativeWorkspaceToolNameSchema).min(1).max(NATIVE_WORKSPACE_TOOL_NAMES.length)
    .refine((names) => new Set(names).size === names.length, "Duplicate workspace tool."),
};
const nativeWorkspaceRawSchema = z.object({
  version: z.literal(1), ...nativeWorkspaceCommonSchema,
  allowsOutsidePaths: z.literal(true).optional(),
  allowsOutsideEdits: z.literal(true).optional(),
  dockerApprovalMode: z.enum(["askForApproval", "approveForMe", "fullAccessV2"]).optional(),
}).strict().refine(workspace => workspace.allowsOutsideEdits !== true || (
  workspace.allowsOutsidePaths !== true && NATIVE_WORKSPACE_OUTSIDE_EDIT_TOOL_NAMES.some(name => workspace.tools.includes(name))
), "Outside edit requests require a scoped editing grant.")
  .refine(workspace => workspace.dockerApprovalMode === undefined || workspace.tools.includes("runCommand"),
    "Docker access requires runCommand.");
const nativeWorkspaceDeclaredSchema = z.object({
  version: z.literal(2), ...nativeWorkspaceCommonSchema,
  declaredCommandIds: z.array(nativeWorkspaceIDSchema).min(1).max(16)
    .refine((ids) => new Set(ids).size === ids.length, "Duplicate declared command."),
}).strict().refine((workspace) => workspace.tools.includes("runCommand"), "Declared commands require runCommand.");
export const nativeWorkspaceSchema = z.union([nativeWorkspaceRawSchema, nativeWorkspaceDeclaredSchema]);
const resultTextSchema = z.string().refine(value => hasValidUnicode(value) && !value.includes("\0") && Buffer.byteLength(value, "utf8") <= NATIVE_WORKSPACE_RESULT_BYTES);
export const nativeWorkspaceResultSchema = z.object({ success: z.boolean(), output: resultTextSchema }).strict();
export type NativeWorkspace = z.infer<typeof nativeWorkspaceSchema>;
export type NativeWorkspaceResult = z.infer<typeof nativeWorkspaceResultSchema>;
export type NativeWorkspaceCall = { callId: string; grantId: string; toolName: NativeWorkspaceToolName; arguments: NativeWorkspaceInput };
export type NativeWorkspaceExecute = (call: NativeWorkspaceCall) => Promise<NativeWorkspaceResult>;

/** Ordinary chat keeps its raw reviewed command schema. Local Worker version
 * 2 receives only opaque, persisted command IDs and checks membership again at
 * every provider/stream boundary. */
export function parseNativeWorkspaceInput(
  workspace: NativeWorkspace,
  toolName: NativeWorkspaceToolName,
  candidate: unknown,
): NativeWorkspaceInput {
  if (workspace.version === 2 && toolName === "runCommand") {
    const parsed = nativeWorkspaceDeclaredCommandInputSchema.parse(candidate);
    if (!workspace.declaredCommandIds.includes(parsed.commandId)) throw new Error("Command is outside the Local Worker declaration.");
    return parsed;
  }
  if (workspace.version === 1 && (workspace.allowsOutsidePaths === true ||
      workspace.allowsOutsideEdits === true && NATIVE_WORKSPACE_OUTSIDE_EDIT_TOOL_NAMES.some(name => name === toolName))) {
    return nativeWorkspaceFullAccessInputSchemas[toolName].parse(candidate);
  }
  return nativeWorkspaceInputSchemas[toolName].parse(candidate);
}

/** Account decoded content, never a caller-supplied byte count alone. */
export function nativeWorkspaceReadContextBytes(call: NativeWorkspaceCall, result: NativeWorkspaceResult): number {
  validateNativeWorkspaceResult(call, result);
  if (!result.success || !["readFile", "readFileRange"].includes(call.toolName)) return 0;
  const common = { path: z.literal(call.arguments.path), text: textSchema, byteCount: z.number().int().nonnegative().max(NATIVE_WORKSPACE_TEXT_BYTES), sha256: hashSchema };
  const parsed = call.toolName === "readFile"
    ? z.object(common).strict().parse(JSON.parse(result.output))
    : z.object({ ...common, fullFileByteCount: z.number().int().nonnegative().max(NATIVE_WORKSPACE_TEXT_BYTES), totalLines: z.number().int().nonnegative().max(262145), startLine: z.literal(call.arguments.startLine!), endLine: z.number().int().nonnegative().max(262145), nextStartLine: z.number().int().min(1).max(262145).optional(), truncated: z.boolean() }).strict().parse(JSON.parse(result.output));
  const bytes = Buffer.byteLength(parsed.text, "utf8");
  if (bytes !== parsed.byteCount || (call.toolName === "readFileRange" && bytes > NATIVE_WORKSPACE_FRAGMENT_BYTES)) throw new Error("Read result byte accounting is invalid.");
  if (call.toolName === "readFileRange") {
    const range = parsed as typeof parsed & { fullFileByteCount: number; totalLines: number; startLine: number; endLine: number; truncated: boolean; nextStartLine?: number };
    if (range.fullFileByteCount < bytes || range.truncated !== (range.endLine < range.totalLines)
      || range.nextStartLine !== (range.truncated ? range.endLine + 1 : undefined)
      || (range.totalLines === 0 ? bytes !== 0 || range.fullFileByteCount !== 0 || range.startLine !== 1 || range.endLine !== 0
        : range.endLine < range.startLine || range.endLine > range.totalLines || range.endLine - range.startLine + 1 > call.arguments.maxLines!)) throw new Error("Range result metadata is invalid.");
  }
  return bytes;
}

export class NativeWorkspaceResultBudget {
  private readBytes = 0;
  private resultBytes = 0;
  accept(call: NativeWorkspaceCall, candidate: NativeWorkspaceResult): NativeWorkspaceResult {
    const result = nativeWorkspaceResultSchema.parse(candidate);
    const raw = nativeWorkspaceReadContextBytes(call, result);
    const encoded = Buffer.byteLength(result.output, "utf8");
    if (this.readBytes + raw > NATIVE_WORKSPACE_READ_CONTEXT_BYTES || this.resultBytes + encoded > NATIVE_WORKSPACE_RESULTS_PER_TURN_BYTES) throw new Error("Workspace result context budget exceeded.");
    this.readBytes += raw; this.resultBytes += encoded;
    return result;
  }
}

const commandReceiptSchema = z.object({
  status: z.enum(["completed", "notLaunched", "cancelled", "timedOut", "outputLimit", "workspaceChanged", "supervisionFailed", "cleanupIncomplete"]),
  output: z.string().refine(value => hasValidUnicode(value) && Buffer.byteLength(value, "utf8") <= 196608),
  exitCode: z.number().int().min(0).max(255).optional(), terminationSignal: z.number().int().min(1).max(128).optional(),
  truncated: z.boolean(), timedOut: z.boolean(), cancelled: z.boolean(), launched: z.boolean(), cleanupIncomplete: z.boolean(), workspaceChanged: z.boolean(),
  message: z.string().refine(value => hasValidUnicode(value) && Buffer.byteLength(value, "utf8") <= 4096),
  capabilityLimits: z.array(z.string()).max(4).optional(),
  executionKind: z.literal("externalDocker").optional(),
  externalEffect: z.enum(["absent", "present", "unknown"]).optional(),
  resourceName: z.string().min(1).max(128).optional(),
}).strict();

export function validateNativeWorkspaceResult(call: NativeWorkspaceCall, result: NativeWorkspaceResult, commandExecuted = false): void {
  const bytes = Buffer.byteLength(result.output, "utf8");
  if (call.toolName === "runCommand" && (result.success || commandExecuted || bytes > NATIVE_WORKSPACE_FAILURE_BYTES || result.output.startsWith("{"))) {
    if (bytes > 524288) throw new Error("Command receipt exceeds its bound.");
    const receipt = commandReceiptSchema.parse(JSON.parse(result.output));
    if (receipt.executionKind === "externalDocker") {
      if (receipt.capabilityLimits !== undefined || receipt.externalEffect === undefined
        || (receipt.externalEffect === "present") !== (receipt.resourceName !== undefined)) {
        throw new Error("External Docker receipt metadata is invalid.");
      }
    } else if (receipt.externalEffect !== undefined || receipt.resourceName !== undefined) {
      throw new Error("Unexpected external-action receipt metadata.");
    }
    const success = receipt.status === "completed" && receipt.exitCode === 0 && !receipt.cleanupIncomplete && !receipt.workspaceChanged;
    if (result.success !== success) throw new Error("Command receipt success mismatch.");
  } else if (!result.success && bytes > NATIVE_WORKSPACE_FAILURE_BYTES) throw new Error("Failure result exceeds its bound.");
}
