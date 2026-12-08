import { createTool } from "@mastra/core/tools";
import { z } from "zod";
import { nativeReplaceFileToolInputSchema, nativeCreateFileToolInputSchema, nativeFileToolOutputSchema, validateNativeFileToolResult } from "./native-file-proposal-schema";

export const nativeFileProposalTool = createTool({
  id: "propose-native-file",
  description: "Propose complete replacement UTF-8 text for the supplied file, for native review. Supply text only. This never edits, saves, creates or reads a file.",
  inputSchema: nativeReplaceFileToolInputSchema,
  outputSchema: nativeFileToolOutputSchema,
  requestContextSchema: z.object({ "native-file-mode": z.literal("replace") }),
  execute: async (input, context) => {
    if (context?.abortSignal?.aborted) throw new Error("Proposal cancelled.");
    if (context?.requestContext?.get("native-file-mode") !== "replace") throw new Error("Replacement assistance was not requested.");
    return validateNativeFileToolResult({ ...input, status: "proposed" }, "replace");
  },
});

export const nativeCreateFileProposalTool = createTool({
  id: "propose-native-create-file",
  description: "Propose complete UTF-8 text and a required single filename suggestion for a new native draft. This never edits, saves, creates or reads a file.",
  inputSchema: nativeCreateFileToolInputSchema,
  outputSchema: nativeFileToolOutputSchema,
  requestContextSchema: z.object({ "native-file-mode": z.literal("create") }),
  execute: async (input, context) => {
    if (context?.abortSignal?.aborted) throw new Error("Proposal cancelled.");
    if (context?.requestContext?.get("native-file-mode") !== "create") throw new Error("New-file assistance was not requested.");
    return validateNativeFileToolResult({ ...input, status: "proposed" }, "create");
  },
});
