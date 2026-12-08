import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import {
  createUserWorkflow,
  deleteUserWorkflow,
  listUserWorkflows,
  updateUserWorkflow,
  UserWorkflowStoreError,
  userWorkflowCreateSchema,
  userWorkflowUpdateSchema,
} from "@/lib/user-workflows";

export const runtime = "nodejs";

const deleteSchema = z.object({ id: z.string().uuid() });
const workspaceKeySchema = z.string().trim().min(1).max(120).regex(/^[a-z0-9-]+$/);

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) {
    throw new UserWorkflowStoreError("Workflow access requires a signed-in Fusion identity.", 403);
  }
  return getServerResourceId();
}

function envelope(workflows: Awaited<ReturnType<typeof listUserWorkflows>>, workspaceKey: string) {
  return {
    workspaceKey,
    workflows: workflows.map((workflow) => ({
      ...workflow,
      enabled: workflow.enabledWorkspaceKeys.includes(workspaceKey),
    })),
  };
}

function errorResponse(error: unknown, fallback: string) {
  if (error instanceof UserWorkflowStoreError) return noStoreJson({ error: error.message }, error.status);
  if (error instanceof z.ZodError) return noStoreJson({ error: fallback, issues: error.issues }, 400);
  return noStoreJson({ error: fallback }, 500);
}

export async function GET(request: Request) {
  try {
    const workspaceKey = workspaceKeySchema.parse(new URL(request.url).searchParams.get("workspaceKey"));
    const ownerId = await authorize();
    return noStoreJson(envelope(await listUserWorkflows(ownerId), workspaceKey));
  } catch (error) {
    return errorResponse(error, "Workflows could not be loaded.");
  }
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 30_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid workflow." }, 400);
  }
  const parsed = userWorkflowCreateSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid workflow.", issues: parsed.error.issues }, 400);
  try {
    const ownerId = await authorize();
    const workflow = await createUserWorkflow(ownerId, parsed.data);
    return noStoreJson({ workflow: { ...workflow, enabled: parsed.data.enabled } }, 201);
  } catch (error) {
    return errorResponse(error, "The workflow could not be created.");
  }
}

export async function PATCH(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 30_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid workflow update." }, 400);
  }
  const parsed = userWorkflowUpdateSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid workflow update.", issues: parsed.error.issues }, 400);
  try {
    const ownerId = await authorize();
    const workflow = await updateUserWorkflow(ownerId, parsed.data);
    return noStoreJson({
      workflow: {
        ...workflow,
        enabled: parsed.data.workspaceKey ? workflow.enabledWorkspaceKeys.includes(parsed.data.workspaceKey) : undefined,
      },
    });
  } catch (error) {
    return errorResponse(error, "The workflow could not be saved.");
  }
}

export async function DELETE(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 2_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid workflow deletion." }, 400);
  }
  const parsed = deleteSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid workflow deletion." }, 400);
  try {
    const ownerId = await authorize();
    await deleteUserWorkflow(ownerId, parsed.data.id);
    return noStoreJson({ deleted: true });
  } catch (error) {
    return errorResponse(error, "The workflow could not be deleted.");
  }
}
