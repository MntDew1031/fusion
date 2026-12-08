import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { getEnabledUserWorkflow, UserWorkflowStoreError } from "@/lib/user-workflows";
import { mastra } from "@/mastra";

export const runtime = "nodejs";

const compileSchema = z.object({
  id: z.string().uuid(),
  workspaceKey: z.string().trim().min(1).max(120).regex(/^[a-z0-9-]+$/),
  workspaceLabel: z.string().trim().min(1).max(120),
  objective: z.string().trim().max(1_000).default(""),
});

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 4_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid workflow request." }, 400);
  }
  const parsed = compileSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid workflow request.", issues: parsed.error.issues }, 400);
  try {
    if (!(await serverWorkspaceAccessAllowed())) {
      throw new UserWorkflowStoreError("Workflow access requires a signed-in Fusion identity.", 403);
    }
    const ownerId = await getServerResourceId();
    const workflow = await getEnabledUserWorkflow(ownerId, parsed.data.id, parsed.data.workspaceKey);
    const run = await mastra.getWorkflow("userRunbookWorkflow").createRun({ resourceId: ownerId });
    const result = await run.start({
      inputData: {
        workflowId: workflow.id,
        name: workflow.name,
        description: workflow.description,
        workspaceLabel: parsed.data.workspaceLabel,
        objective: parsed.data.objective,
        steps: workflow.steps,
      },
    });
    if (result.status !== "success") {
      throw new UserWorkflowStoreError(`Workflow compilation ended with status ${result.status}.`, 500);
    }
    return noStoreJson({ compiled: result.result, workflowRunId: run.runId });
  } catch (error) {
    if (error instanceof UserWorkflowStoreError) return noStoreJson({ error: error.message }, error.status);
    if (error instanceof z.ZodError) return noStoreJson({ error: "The workflow could not be compiled.", issues: error.issues }, 400);
    return noStoreJson({ error: "The workflow could not be compiled." }, 500);
  }
}
