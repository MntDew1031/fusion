import { NextResponse } from "next/server";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { canManageGovernance } from "@/lib/organization-policy";
import {
  deleteProductionTelemetry,
  readProductionTelemetrySummary,
  recordProductionTelemetryBatch,
} from "@/lib/production-telemetry-store";
import { getServerPrincipal } from "@/lib/server-identity";

export const runtime = "nodejs";

function failure(error: unknown, status = 400) {
  return NextResponse.json({ error: error instanceof Error ? error.message : "Telemetry request failed." }, { status });
}

export async function POST(request: Request) {
  try {
    await getServerPrincipal();
    return NextResponse.json(
      await recordProductionTelemetryBatch(await readBoundedJson(request, 12_000)),
      { status: 202, headers: { "Cache-Control": "no-store" } },
    );
  } catch (error) {
    return safetyErrorResponse(error) ?? failure(error);
  }
}

export async function GET() {
  try {
    const principal = await getServerPrincipal();
    if (!canManageGovernance(principal)) return failure(new Error("Telemetry summaries require the admin role."), 403);
    return NextResponse.json(await readProductionTelemetrySummary(), { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return failure(error, 403);
  }
}

export async function DELETE(request: Request) {
  try {
    const principal = await getServerPrincipal();
    if (!canManageGovernance(principal)) return failure(new Error("Telemetry deletion requires the admin role."), 403);
    const body = await readBoundedJson(request, 1_000);
    const confirmation = body && typeof body === "object" && "confirmation" in body ? String(body.confirmation) : "";
    return NextResponse.json(await deleteProductionTelemetry(confirmation));
  } catch (error) {
    return safetyErrorResponse(error) ?? failure(error);
  }
}
