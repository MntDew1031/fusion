import { createTool } from "@mastra/core/tools";
import { z } from "zod";
import { parseSerializedFileChange } from "@/lib/serialized-tool-input";
import { requiresAgentApproval, type AgentAccessMode, type UserToolPolicy, userToolPolicySchema } from "@/lib/agent-access";
import { modelCapabilityProfileSchema } from "@/lib/model-capability";
import { MOUNTED_EXECUTION_UNAVAILABLE } from "@/lib/terminal-policy";
import { workspaceRootSchema } from "@/lib/workspace-root";
import {
  multiFileWorkflow,
  multiFileWorkflowInputSchema,
} from "../workflows/multi-file-workflow";
import { verificationWorkflow } from "../workflows/verification-workflow";

const localModelWorkflowInputSchema = z.object({
  summary: z.string().min(1).max(1_000),
  files: z
    .array(
      z.string().describe(
        'A JSON object string with path, language, content, mode ("create" or "overwrite"), and explanation.',
      ),
    )
    .min(2)
    .max(20),
});

export const multiFileImplementationTool = createTool({
  id: "multi-file-implementation",
  description:
    "Run the registered Mastra workflow that validates and stages a change spanning two or more virtual files.",
  inputSchema: localModelWorkflowInputSchema,
  outputSchema: multiFileWorkflow.outputSchema,
  requestContextSchema: z.object({
    "model-capability": modelCapabilityProfileSchema,
  }),
  execute: async (inputData, context) => {
    const capability = context?.requestContext?.get("model-capability");
    if (!capability?.multiFile) {
      throw new Error("This model capability profile is restricted to one explicit file at a time.");
    }
    const workflowInput = multiFileWorkflowInputSchema.parse({
      summary: inputData.summary,
      files: inputData.files.map(parseSerializedFileChange),
    });
    const run = await multiFileWorkflow.createRun();
    const result = await run.start({ inputData: workflowInput });

    if (result.status !== "success") {
      throw new Error(`Multi-file workflow ended with status ${result.status}.`);
    }

    return result.result;
  },
});

const WORKFLOW_RUN_ID_PATTERN = /^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-8][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)$/;

export const localModelVerificationSchema = z.object({
  summary: z.string().min(1).max(1_000),
  commands: z.array(z.string().max(1_000).describe(
    "A JSON object string with label, command, args, cwd, and optional timeoutMs.",
  )).min(1).max(5),
  retries: z.number().int().min(0).max(2).default(1),
  workflowRunId: z.string()
    .min(36)
    .max(36)
    .refine((value) => WORKFLOW_RUN_ID_PATTERN.test(value), "workflowRunId must be a UUID.")
    .optional()
    .describe(
      "The workflowRunId from a failed verification when continuing that exact run after a repair.",
    ),
  recoveryMode: z.enum(["repair", "restart"]).optional().describe(
    "Use repair after changing code for a failed check. Use restart only after an interrupted active workflow.",
  ),
}).superRefine((value, issueContext) => {
  if (Boolean(value.workflowRunId) !== Boolean(value.recoveryMode)) {
    issueContext.addIssue({
      code: "custom",
      path: value.workflowRunId ? ["recoveryMode"] : ["workflowRunId"],
      message: "workflowRunId and recoveryMode must be provided together.",
    });
  }
});

export const verifyWorkspaceTool = createTool({
  id: "verify-workspace",
  description: MOUNTED_EXECUTION_UNAVAILABLE,
  inputSchema: localModelVerificationSchema,
  outputSchema: verificationWorkflow.outputSchema,
  requestContextSchema: z.object({
    "workspace-mode": z.enum(["browser", "server"]).optional(),
    "workspace-connection-id": z.string().max(80).optional(),
    "workspace-root": workspaceRootSchema.optional(),
    "agent-access-mode": z.enum(["ask", "approve-edits", "full-access"]).optional(),
    "user-tool-policy": userToolPolicySchema.optional(),
    "mutation-authorized": z.boolean().optional(),
    "workflow-resource-id": z.string().min(1).max(320),
    "model-capability": modelCapabilityProfileSchema,
  }),
  requireApproval: (_input, context) => {
    const mode = context?.requestContext?.["agent-access-mode"] as AgentAccessMode | undefined;
    const policy = context?.requestContext?.["user-tool-policy"] as UserToolPolicy | undefined;
    return requiresAgentApproval("verifyWorkspace", mode ?? "ask", policy);
  },
  mcp: {
    annotations: {
      title: "Verify workspace",
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: true,
    },
  },
  execute: async () => {
    throw new Error(MOUNTED_EXECUTION_UNAVAILABLE);
  },
});
