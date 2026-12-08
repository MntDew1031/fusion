import type { z } from "zod";
import {
  plannedVerificationSchema,
  verificationResultSchema,
  verificationWorkflowInputSchema,
  type VerificationWorkflow,
  type VerificationWorkflowInput,
} from "../mastra/workflows/verification-workflow";

function sameVerificationPlan(
  left: VerificationWorkflowInput,
  right: VerificationWorkflowInput,
) {
  return JSON.stringify(left) === JSON.stringify(right);
}

export type VerificationWorkflowResult = z.infer<typeof verificationResultSchema>;
export const RETRYABLE_VERIFICATION_STEP_ID = "run-verification" as const;

async function storedVerificationPlan(workflow: VerificationWorkflow, workflowRunId: string, resourceId: string) {
  const previous = await workflow.getWorkflowRunById(workflowRunId, { fields: ["result", "steps"] });
  if (!previous) throw new Error("That verification run was not found. Start a new verification instead.");
  if (previous.resourceId !== resourceId) throw new Error("That verification run belongs to a different Fusion session.");
  const storedPlanStep = previous.steps?.["plan-verification"];
  const previousPlan = plannedVerificationSchema.safeParse(
    Array.isArray(storedPlanStep) ? storedPlanStep.at(-1)?.output : storedPlanStep?.output,
  );
  if (!previousPlan.success) throw new Error("Fusion could not recover the stored verification plan. Start a new verification instead.");
  return { previous, previousPlan: previousPlan.data };
}

export async function retryExactVerificationStep({
  workflow,
  workflowRunId,
  resourceId,
  stepId,
}: {
  workflow: VerificationWorkflow;
  workflowRunId: string;
  resourceId: string;
  stepId: typeof RETRYABLE_VERIFICATION_STEP_ID;
}): Promise<VerificationWorkflowResult> {
  if (stepId !== RETRYABLE_VERIFICATION_STEP_ID) throw new Error("That workflow step cannot be retried independently.");
  const { previous, previousPlan } = await storedVerificationPlan(workflow, workflowRunId, resourceId);
  const previousResult = verificationResultSchema.safeParse(previous.result);
  if (!previousResult.success || previousResult.data.status !== "failed") {
    throw new Error("Only a failed verification step can be retried.");
  }
  const run = await workflow.createRun({ runId: workflowRunId, resourceId });
  const retried = await run.timeTravel({
    step: stepId,
    inputData: {
      ...previousPlan,
      verificationCycle: previousResult.data.verificationCycle + 1,
      recoveryMode: "time-travel" as const,
    },
  });
  if (retried.status !== "success") {
    throw new Error(`Verification workflow ${run.runId} ended with status ${retried.status} after retrying ${stepId}.`);
  }
  return retried.result;
}

export async function executeVerificationWorkflow({
  workflow,
  workflowInput,
  workflowRunId,
  recoveryMode,
  resourceId,
}: {
  workflow: VerificationWorkflow;
  workflowInput: VerificationWorkflowInput;
  workflowRunId?: string;
  recoveryMode?: "repair" | "restart";
  resourceId: string;
}): Promise<VerificationWorkflowResult> {
  if (!workflowRunId || !recoveryMode) {
    const run = await workflow.createRun({ resourceId });
    const result = await run.start({ inputData: workflowInput });
    if (result.status !== "success") {
      throw new Error(`Verification workflow ${run.runId} ended with status ${result.status}.`);
    }
    return result.result;
  }

  if (recoveryMode === "restart") {
    const previous = await workflow.getWorkflowRunById(workflowRunId, { fields: ["result", "steps"] });
    if (!previous) throw new Error("That verification run was not found. Start a new verification instead.");
    if (previous.resourceId !== resourceId) throw new Error("That verification run belongs to a different Fusion session.");
    if (previous.status !== "running" && previous.status !== "waiting") {
      throw new Error(`Only an interrupted active verification can restart; this run is ${previous.status}. Use repair after a failed check.`);
    }
    const run = await workflow.createRun({ runId: workflowRunId, resourceId });
    const restarted = await run.restart();
    if (restarted.status !== "success") {
      throw new Error(`Verification workflow ${run.runId} ended with status ${restarted.status} after restart.`);
    }
    return restarted.result;
  }

  const { previousPlan } = await storedVerificationPlan(workflow, workflowRunId, resourceId);
  const originalInput = verificationWorkflowInputSchema.parse(previousPlan);
  if (!sameVerificationPlan(originalInput, workflowInput)) {
    throw new Error("Repair mode must reuse the original commands, retries, and summary. Start a new verification for a different plan.");
  }

  return retryExactVerificationStep({
    workflow,
    workflowRunId,
    resourceId,
    stepId: RETRYABLE_VERIFICATION_STEP_ID,
  });
}
