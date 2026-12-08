import { z } from "zod";
import { hasValidUnicode } from "./native-file-proposal-schema";

export const NATIVE_MEMORY_TOOL_NAMES = ["memory_inspect", "memory_read", "memory_write"] as const;
export const NATIVE_MEMORY_MAX_CALLS = 16;
export const NATIVE_MEMORY_RESULT_BYTES = 65_536;
export const NATIVE_MEMORY_RESULTS_PER_TURN_BYTES = 262_144;
export const NATIVE_MEMORY_TEXT_BYTES = 32_768;

const id = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
const safePath = (maximum: number) => z.string().min(1).refine(value =>
  hasValidUnicode(value) && Buffer.byteLength(value, "utf8") <= maximum &&
  !value.startsWith("/") && !value.includes("\\") &&
  !/[\p{Cc}\p{Cf}]/u.test(value) &&
  value.split("/").every(part => part.length > 0 && !/^\.+$/.test(part)),
  "Use a vault-relative path without traversal, separators in names, or control characters.");
const notePath = safePath(240).refine(value => value.endsWith(".md"), "Use a Markdown note path.");
const relativeNotePath = safePath(180).refine(value => value.endsWith(".md") &&
  !["shared", "handoffs", "workspaces"].includes(value.split("/")[0]), "Use a relative Markdown note path below the destination.");
const destinationPath = safePath(220).refine(value =>
  value === "shared" || value === "handoffs" || value.startsWith("shared/") ||
  value.startsWith("handoffs/") || value.startsWith("workspaces/"),
  "Use a folder in the selected vault scope.");
const text = z.string().refine(value => hasValidUnicode(value) && !value.includes("\0") && Buffer.byteLength(value, "utf8") <= NATIVE_MEMORY_TEXT_BYTES);
const hash = z.string().regex(/^[a-f0-9]{64}$/);

export const nativeMemorySchema = z.object({
  version: z.literal(1), grantId: id,
  tools: z.array(z.enum(NATIVE_MEMORY_TOOL_NAMES)).min(1).max(NATIVE_MEMORY_TOOL_NAMES.length)
    .refine(values => new Set(values).size === values.length),
}).strict();
export type NativeMemory = z.infer<typeof nativeMemorySchema>;

export const nativeMemoryInputSchemas = {
  memory_inspect: z.object({}).strict(),
  memory_read: z.object({ path: notePath }).strict(),
  memory_write: z.object({ relativePath: relativeNotePath, text, expectedHash: hash.optional(), destination: destinationPath.optional() }).strict(),
};
// Let bounded provider arguments reach the native validator so a rejected call
// can return a precise correction instead of ending the whole model turn.
export const nativeMemoryProviderInputSchemas = {
  memory_inspect: z.object({}).passthrough(),
  memory_read: z.object({ path: z.unknown().optional() }).passthrough(),
  memory_write: z.object({ relativePath: z.unknown().optional(), text: z.unknown().optional(),
    expectedHash: z.unknown().optional(), destination: z.unknown().optional() }).passthrough(),
};
export type NativeMemoryToolName = keyof typeof nativeMemoryInputSchemas;
export const nativeMemoryResultSchema = z.object({ success: z.boolean(), output: z.string().refine(value =>
  hasValidUnicode(value) && !value.includes("\0") && Buffer.byteLength(value, "utf8") <= NATIVE_MEMORY_RESULT_BYTES) }).strict();
export type NativeMemoryResult = z.infer<typeof nativeMemoryResultSchema>;
export type NativeMemoryCall = { callId: string; grantId: string; toolName: NativeMemoryToolName; arguments: Record<string, unknown> };
export type NativeMemoryExecute = (call: NativeMemoryCall) => Promise<NativeMemoryResult>;

export function validateNativeMemoryCall(grant: NativeMemory, call: NativeMemoryCall): NativeMemoryCall {
  id.parse(call.callId);
  if (call.grantId !== grant.grantId || !grant.tools.includes(call.toolName)) throw new Error("Memory tool was not granted.");
  nativeMemoryProviderInputSchemas[call.toolName].parse(call.arguments);
  return call;
}

export class NativeMemoryResultBudget {
  private calls = 0;
  private bytes = 0;
  accept(candidate: NativeMemoryResult): NativeMemoryResult {
    const result = nativeMemoryResultSchema.parse(candidate);
    const bytes = Buffer.byteLength(result.output, "utf8");
    if (++this.calls > NATIVE_MEMORY_MAX_CALLS || bytes > (result.success ? NATIVE_MEMORY_RESULT_BYTES : 4_096)
      || this.bytes + bytes > NATIVE_MEMORY_RESULTS_PER_TURN_BYTES) throw new Error("Memory result budget exceeded.");
    this.bytes += bytes;
    return result;
  }
}
