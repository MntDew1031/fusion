import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { MOUNTED_EXECUTION_UNAVAILABLE } from "@/lib/terminal-policy";
import { RETRYABLE_VERIFICATION_STEP_ID } from "@/lib/verification-run";

export const runtime = "nodejs";

const requestSchema = z.object({
  threadId: z.string().trim().min(1).max(160),
  workflowRunId: z.string().uuid(),
  stepId: z.literal(RETRYABLE_VERIFICATION_STEP_ID),
});

function json(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) return json({ error: "Workflow retry requires a signed-in Fusion identity." }, 403);
  let body: unknown;
  try { body = await readBoundedJson(request, 4_000); }
  catch (error) { return safetyErrorResponse(error) ?? json({ error: "Invalid workflow retry." }, 400); }
  const parsed = requestSchema.safeParse(body);
  if (!parsed.success) return json({ error: "Choose an exact retryable workflow step." }, 400);

  return json({ error: MOUNTED_EXECUTION_UNAVAILABLE }, 503);
}

