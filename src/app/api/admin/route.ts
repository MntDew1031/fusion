import { NextResponse } from "next/server";
import {
  AdminControlError,
  incidentControlKeySchema,
  readDeploymentObservability,
  setIncidentControl,
} from "@/lib/admin-observability";
import { recordGovernanceAudit } from "@/lib/governance-audit";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { canManageGovernance } from "@/lib/organization-policy";
import { getServerPrincipal } from "@/lib/server-identity";

export const runtime = "nodejs";

async function administrator() {
  const principal = await getServerPrincipal();
  if (!canManageGovernance(principal)) {
    throw new AdminControlError("Deployment administration requires the admin role.", 403);
  }
  return principal;
}

function failure(error: unknown) {
  if (error instanceof AdminControlError) {
    return NextResponse.json({ error: error.message }, { status: error.status });
  }
  return NextResponse.json(
    { error: error instanceof Error ? error.message : "Deployment administration failed." },
    { status: 400 },
  );
}

export async function GET() {
  try {
    await administrator();
    return NextResponse.json(await readDeploymentObservability(), { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return failure(error);
  }
}

export async function POST(request: Request) {
  try {
    const principal = await administrator();
    const body = await readBoundedJson(request);
    const controls = await setIncidentControl(body);
    const control = incidentControlKeySchema.parse((body as { control?: unknown }).control);
    const state = controls[control];

    // The audit records who changed the deployment's posture and why, so a
    // suspension can never be an untraceable action.
    await recordGovernanceAudit(principal.ownerId, {
      category: "policy",
      action: state.suspended ? "capability-suspended" : "capability-restored",
      target: control,
      workspaceKey: null,
      outcome: "success",
      detail: state.reason,
    });

    return NextResponse.json(controls);
  } catch (error) {
    const safety = safetyErrorResponse(error);
    if (safety) return safety;
    return failure(error);
  }
}
