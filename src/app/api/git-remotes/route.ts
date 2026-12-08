import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import {
  createGitRemote,
  deleteGitRemote,
  GitRemoteError,
  listGitRemotes,
  updateGitRemote,
} from "@/lib/git-remotes";
import { recordGovernanceAudit } from "@/lib/governance-audit";

export const runtime = "nodejs";

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) throw new GitRemoteError("Git remote access is not authorized.", 403);
  return getServerResourceId();
}

function failure(error: unknown) {
  const status = error instanceof GitRemoteError ? error.status : 400;
  return NextResponse.json({ error: error instanceof Error ? error.message : "The Git remote request failed." }, { status, headers: { "Cache-Control": "no-store" } });
}

export async function GET() {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  try { return NextResponse.json({ remotes: await listGitRemotes(await authorize()) }, { headers: { "Cache-Control": "no-store" } }); }
  catch (error) { return failure(error); }
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  let body: unknown;
  try { body = await readBoundedJson(request, 20_000); }
  catch (error) { return safetyErrorResponse(error) ?? failure(error); }
  try { const ownerId = await authorize(); const remote = await createGitRemote(ownerId, body); await recordGovernanceAudit(ownerId, { category: "credential", action: "git-remote-create", target: remote.name, workspaceKey: remote.enabledWorkspaceKeys[0] ?? null, outcome: "success", detail: `${remote.provider} ${remote.repository}` }); return NextResponse.json({ remote }, { headers: { "Cache-Control": "no-store" } }); }
  catch (error) { return failure(error); }
}

export async function PATCH(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  let body: unknown;
  try { body = await readBoundedJson(request, 20_000); }
  catch (error) { return safetyErrorResponse(error) ?? failure(error); }
  try { const ownerId = await authorize(); const remote = await updateGitRemote(ownerId, body); await recordGovernanceAudit(ownerId, { category: "credential", action: "git-remote-update", target: remote.name, workspaceKey: null, outcome: "success", detail: `${remote.provider} ${remote.repository}` }); return NextResponse.json({ remote }, { headers: { "Cache-Control": "no-store" } }); }
  catch (error) { return failure(error); }
}

export async function DELETE(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  let body: unknown;
  try { body = await readBoundedJson(request, 2_000); }
  catch (error) { return safetyErrorResponse(error) ?? failure(error); }
  try {
    const id = body && typeof body === "object" && "id" in body ? String(body.id) : "";
    const ownerId = await authorize(); const result = await deleteGitRemote(ownerId, id); await recordGovernanceAudit(ownerId, { category: "credential", action: "git-remote-delete", target: id, workspaceKey: null, outcome: "success", detail: null }); return NextResponse.json(result, { headers: { "Cache-Control": "no-store" } });
  } catch (error) { return failure(error); }
}
