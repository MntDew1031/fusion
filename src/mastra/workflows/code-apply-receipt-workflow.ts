import { createStep, createWorkflow } from "@mastra/core/workflows";
import {
  codeApplyReceiptEventSchema,
  codeApplyReceiptResultSchema,
} from "@/lib/code-apply-receipt";

const recordCodeApplyReceipt = createStep({
  id: "record-code-apply-receipt",
  description: "Persist the reviewed assistant code-card decision and mutation outcome as a Mastra workflow result.",
  inputSchema: codeApplyReceiptEventSchema,
  outputSchema: codeApplyReceiptResultSchema,
  execute: async ({ inputData, runId }) => ({
    ...inputData,
    workflowRunId: runId,
    recordedAt: new Date().toISOString(),
  }),
});

export const codeApplyReceiptWorkflow = createWorkflow({
  id: "code-apply-receipt",
  description: "Create a durable, content-hashed receipt for an assistant Markdown code-card decision and its workspace outcome.",
  inputSchema: codeApplyReceiptEventSchema,
  outputSchema: codeApplyReceiptResultSchema,
})
  .then(recordCodeApplyReceipt)
  .commit();
