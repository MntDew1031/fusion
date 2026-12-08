import { createStep, createWorkflow } from "@mastra/core/workflows";
import { z } from "zod";
import {
  verificationAttemptSchema,
  verificationCommandSchema,
  type VerificationAttempt,
  type VerificationCommand,
} from "../../lib/test-execution";
import { MOUNTED_EXECUTION_UNAVAILABLE } from "@/lib/terminal-policy";
import { workspaceRootSchema } from "@/lib/workspace-root";

export const verificationWorkflowInputSchema = z.object({
  summary: z.string().trim().min(1).max(1_000),
  commands: z.array(verificationCommandSchema).min(1).max(5),
  retries: z.number().int().min(0).max(2).default(1),
  workspaceRoot: workspaceRootSchema.default("."),
});

export const plannedVerificationSchema = verificationWorkflowInputSchema.extend({
  commandCount: z.number().int().positive(),
  maximumAttempts: z.number().int().positive(),
  verificationCycle: z.number().int().positive(),
  recoveryMode: z.enum(["initial", "time-travel", "restart"]),
});

export const verificationResultSchema = plannedVerificationSchema.extend({
  workflowRunId: z.string().min(1),
  status: z.enum(["passed", "failed"]),
  results: z.array(z.object({
    label: z.string(),
    command: z.string(),
    cwd: z.string(),
    status: z.enum(["passed", "failed"]),
    attempts: z.array(verificationAttemptSchema).min(1).max(3),
  })),
  failedCommand: z.string().nullable(),
});

const planVerification = createStep({
  id: "plan-verification",
  description: "Validate the bounded verification plan before execution.",
  inputSchema: verificationWorkflowInputSchema,
  outputSchema: plannedVerificationSchema,
  execute: async ({ inputData }) => ({
    ...inputData,
    commandCount: inputData.commands.length,
    maximumAttempts: inputData.commands.length * (inputData.retries + 1),
    verificationCycle: 1,
    recoveryMode: "initial" as const,
  }),
});

export function createVerificationWorkflow(
  executeCommands: (command: VerificationCommand, retries: number, workspaceRoot: string) => Promise<VerificationAttempt[]>,
) {
  const runVerification = createStep({
    id: "run-verification",
    description: "Run tests sequentially, retry failures, and preserve every attempt.",
    inputSchema: plannedVerificationSchema,
    outputSchema: verificationResultSchema,
    execute: async ({ inputData, runId }) => {
      const results: z.infer<typeof verificationResultSchema>["results"] = [];
      for (const command of inputData.commands) {
        const attempts = await executeCommands(
          command,
          inputData.retries,
          inputData.workspaceRoot,
        );
        const status = attempts.at(-1)?.exitCode === 0 ? "passed" as const : "failed" as const;
        results.push({
          label: command.label,
          command: [command.command, ...command.args].join(" "),
          cwd: command.cwd,
          status,
          attempts,
        });
        if (status === "failed") break;
      }
      const failed = results.find((result) => result.status === "failed");
      return {
        ...inputData,
        workflowRunId: runId,
        status: failed ? "failed" as const : "passed" as const,
        results,
        failedCommand: failed?.label ?? null,
      };
    },
  });

  return createWorkflow({
    id: "test-and-retry",
    description: "Run a bounded, durable verification plan with deterministic retries, repair continuity, and complete attempt evidence.",
    inputSchema: verificationWorkflowInputSchema,
    outputSchema: verificationResultSchema,
    retryConfig: { attempts: 2, delay: 250 },
  })
    .then(planVerification)
    .then(runVerification)
    .commit();
}

export const verificationWorkflow = createVerificationWorkflow(async () => {
  throw new Error(MOUNTED_EXECUTION_UNAVAILABLE);
});

export type VerificationWorkflow = typeof verificationWorkflow;
export type VerificationWorkflowInput = z.infer<typeof verificationWorkflowInputSchema>;
