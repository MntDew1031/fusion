import { createStep, createWorkflow } from "@mastra/core/workflows";
import { z } from "zod";

const runbookStepSchema = z.object({
  id: z.string().uuid(),
  title: z.string().trim().min(1).max(80),
  instructions: z.string().trim().min(1).max(4_000),
});

export const userRunbookWorkflowInputSchema = z.object({
  workflowId: z.string().uuid(),
  name: z.string().trim().min(1).max(64),
  description: z.string().trim().min(1).max(600),
  workspaceLabel: z.string().trim().min(1).max(120),
  objective: z.string().trim().max(1_000).default(""),
  steps: z.array(runbookStepSchema).min(1).max(6),
});

const plannedRunbookSchema = userRunbookWorkflowInputSchema.extend({
  stepCount: z.number().int().min(1).max(6),
  instructionCharacters: z.number().int().positive(),
});

export const compiledRunbookSchema = z.object({
  workflowId: z.string().uuid(),
  name: z.string(),
  workspaceLabel: z.string(),
  stepCount: z.number().int().min(1).max(6),
  prompt: z.string().min(1).max(30_000),
});

const planRunbook = createStep({
  id: "plan-user-runbook",
  description: "Validate and inventory a bounded user-managed runbook.",
  inputSchema: userRunbookWorkflowInputSchema,
  outputSchema: plannedRunbookSchema,
  execute: async ({ inputData }) => ({
    ...inputData,
    stepCount: inputData.steps.length,
    instructionCharacters: inputData.steps.reduce((total, step) => total + step.instructions.length, 0),
  }),
});

const compileRunbook = createStep({
  id: "compile-user-runbook",
  description: "Compile an inspectable prompt that preserves ordered workflow steps and Fusion safety boundaries.",
  inputSchema: plannedRunbookSchema,
  outputSchema: compiledRunbookSchema,
  execute: async ({ inputData }) => {
    const objective = inputData.objective
      ? `\nCurrent objective:\n${inputData.objective}\n`
      : "";
    const steps = inputData.steps.map((step, index) => [
      `## Step ${index + 1}: ${step.title}`,
      step.instructions,
    ].join("\n")).join("\n\n");
    return {
      workflowId: inputData.workflowId,
      name: inputData.name,
      workspaceLabel: inputData.workspaceLabel,
      stepCount: inputData.stepCount,
      prompt: [
        `Run the reusable Fusion workflow \`${inputData.name}\` in workspace \`${inputData.workspaceLabel}\`.`,
        inputData.description,
        objective,
        "Follow the ordered steps below. State which step is active, preserve evidence from tool calls, and stop with a clear blocker if a step cannot complete. Do not bypass Fusion approvals or workspace boundaries. Use the registered verification workflow for checks when appropriate.",
        steps,
        "## Completion report",
        "Summarize the result of every step, changed files, verification evidence, and remaining risk.",
      ].filter(Boolean).join("\n\n"),
    };
  },
});

export const userRunbookWorkflow = createWorkflow({
  id: "compile-user-runbook",
  description: "Compile an identity-owned reusable agent workflow into a bounded, reviewable Fusion runbook prompt.",
  inputSchema: userRunbookWorkflowInputSchema,
  outputSchema: compiledRunbookSchema,
})
  .then(planRunbook)
  .then(compileRunbook)
  .commit();

export type UserRunbookWorkflow = typeof userRunbookWorkflow;
