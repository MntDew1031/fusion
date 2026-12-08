import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { admitTaskWorker, taskWorkerRuntimeStatus } from "@/lib/task-worker-runtime";
import { z } from "zod";
import { discoverPreviewScripts, inspectDevContainer, listPreviews, managedPreviewRuntimeStatus, stopPreview } from "@/lib/preview-runtime";
import { MANAGED_PREVIEW_UNAVAILABLE } from "@/lib/preview-security";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { workspaceRootSchema } from "@/lib/workspace-root";
import { recordGovernanceAudit } from "@/lib/governance-audit";
import { workosConfigured } from "@/lib/workos";

export const runtime = "nodejs";
const querySchema = z.object({ workspaceRoot: workspaceRootSchema.default("."), workspaceKey: z.string().min(1).max(80) });
const requestSchema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("start"), workspaceRoot: workspaceRootSchema.default("."), workspaceKey: z.string().min(1).max(80), packageManager: z.enum(["npm", "pnpm", "yarn", "bun"]), script: z.string().min(1).max(80) }),
  z.object({ action: z.literal("stop"), id: z.string().uuid() }),
]);
async function authorize() { if (!(await serverWorkspaceAccessAllowed())) throw new Error("Preview processes require an authenticated mounted workspace."); return getServerResourceId(); }
/**
 * Reports the real admission decision for this exact target rather than only
 * whether a runtime exists, so the UI can state why execution is unavailable
 * instead of showing a control that would fail.
 */
function devContainerRuntimeState(
  devContainer: Awaited<ReturnType<typeof inspectDevContainer>>,
  ownerId: string,
  workspaceKey: string,
) {
  const status = taskWorkerRuntimeStatus();
  const admission = admitTaskWorker({ ownerId, workspaceKey, target: devContainer });
  return {
    enabled: status.enabled,
    implementation: status.kind,
    namespace: status.namespace,
    allowedImages: status.allowedImages,
    executable: admission.admitted,
    blockedReason: admission.admitted ? null : admission.reason,
  };
}

export async function GET(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  try {
    const ownerId = await authorize();
    const url = new URL(request.url);
    const query = querySchema.parse({ workspaceRoot: url.searchParams.get("workspaceRoot") || ".", workspaceKey: url.searchParams.get("workspaceKey") });
    if (workosConfigured()) {
      return NextResponse.json({ error: MANAGED_PREVIEW_UNAVAILABLE }, { status: 503, headers: { "Cache-Control": "no-store" } });
    }
    const [discovery, devContainer, previews] = await Promise.all([discoverPreviewScripts(query.workspaceRoot), inspectDevContainer(query.workspaceRoot), listPreviews(ownerId, query.workspaceKey)]);
    return NextResponse.json({ discovery, devContainer, runtime: { ...devContainerRuntimeState(devContainer, ownerId, query.workspaceKey), preview: managedPreviewRuntimeStatus() }, previews }, { headers: { "Cache-Control": "no-store" } });
  }
  catch (error) { return NextResponse.json({ error: error instanceof Error ? error.message : "Preview status failed." }, { status: 400 }); }
}
export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  let body: unknown; try { body = await readBoundedJson(request, 8_000); } catch (error) { return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid preview request." }, { status: 400 }); }
  const parsed = requestSchema.safeParse(body); if (!parsed.success) return NextResponse.json({ error: "Choose a valid preview action." }, { status: 400 });
  try {
    const ownerId = await authorize();
    if (parsed.data.action === "start") return NextResponse.json({ error: MANAGED_PREVIEW_UNAVAILABLE }, { status: 503 });
    const result = await stopPreview(ownerId, parsed.data.id);
    await recordGovernanceAudit(ownerId, { category: "runtime", action: "preview-stop", target: result.script, workspaceKey: result.workspaceKey, outcome: "success", detail: `status ${result.status}` });
    return NextResponse.json(result);
  }
  catch (error) { return NextResponse.json({ error: error instanceof Error ? error.message : "Preview action failed." }, { status: 400 }); }
}
