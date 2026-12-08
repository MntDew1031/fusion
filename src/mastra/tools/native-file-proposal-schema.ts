import { z } from "zod";

export const NATIVE_FILE_TEXT_BYTES = 16_384;
export const NATIVE_FILE_TOOL_NAME = "proposeNativeFile" as const;

// Buffer's UTF-8 encoder repairs unpaired surrogates, so validate first.
export function hasValidUnicode(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    const unit = value.charCodeAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      const next = value.charCodeAt(++i);
      if (!(next >= 0xdc00 && next <= 0xdfff)) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) return false;
  }
  return true;
}

function utf8String(maximum: number) {
  return z.string().max(maximum).refine((value) => hasValidUnicode(value)
    && Buffer.byteLength(value, "utf8") <= maximum, "Invalid or oversized UTF-8 text.");
}

export const nativeFileTextSchema = utf8String(NATIVE_FILE_TEXT_BYTES)
  .refine((value) => !value.includes("\0"), "NUL is not supported.");
export const nativeFileNameSchema = utf8String(255).refine((value) => value.length > 0
  && value !== "." && value !== ".." && !/[\/\\\p{Cc}\p{Cf}]/u.test(value), "Invalid filename suggestion.");
const contextId = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
const common = { version: z.literal(1), contextId };
export const nativeFileAssistanceSchema = z.discriminatedUnion("mode", [
  z.object({ ...common, mode: z.literal("replace"), displayName: utf8String(1024)
    .refine((value) => value.length > 0 && !/[\p{Cc}\p{Cf}]/u.test(value)), text: nativeFileTextSchema }).strict(),
  z.object({ ...common, mode: z.literal("create") }).strict(),
]);
export const nativeFileProposalSchema = z.discriminatedUnion("mode", [
  z.object({ ...common, mode: z.literal("replace"), text: nativeFileTextSchema }).strict(),
  z.object({ ...common, mode: z.literal("create"), text: nativeFileTextSchema, suggestedName: nativeFileNameSchema }).strict(),
]);
export type NativeFileAssistance = z.infer<typeof nativeFileAssistanceSchema>;
export type NativeFileProposal = z.infer<typeof nativeFileProposalSchema>;
export const nativeReplaceFileToolInputSchema = z.object({ text: nativeFileTextSchema }).strict();
export const nativeCreateFileToolInputSchema = z.object({ text: nativeFileTextSchema, suggestedName: nativeFileNameSchema }).strict();
export function nativeFileInputSchemaForMode(mode: NativeFileAssistance["mode"]) {
  return mode === "create" ? nativeCreateFileToolInputSchema : nativeReplaceFileToolInputSchema;
}
// Shared extraction type only; model-visible input schemas are mode-specific.
export const nativeFileToolInputSchema = z.object({ text: nativeFileTextSchema, suggestedName: nativeFileNameSchema.optional() }).strict();
export const nativeFileToolOutputSchema = nativeFileToolInputSchema.extend({ status: z.literal("proposed") }).strict();

export function validateNativeFileToolResult(value: unknown, mode: NativeFileAssistance["mode"]) {
  const result = nativeFileToolOutputSchema.parse(value);
  if ((mode === "create") !== (result.suggestedName !== undefined)) throw new Error("Invalid proposal mode.");
  return result;
}
