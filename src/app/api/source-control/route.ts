import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { z } from "zod";
import { getServerConnection } from "@/lib/server-connections";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { mutateGitWorkspace, readGitWorkspaceDiff, readGitWorkspaceStatus } from "@/lib/git-workspace";
import { MOUNTED_GIT_UNAVAILABLE } from "@/lib/git-status";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { workspaceRootSchema } from "@/lib/workspace-root";
import { recordGovernanceAudit } from "@/lib/governance-audit";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";

export const runtime = "nodejs";

const querySchema = z.object({
  connectionId: z.string().trim().min(1).max(80).optional(),
  path: z.string().trim().min(1).max(500).optional(),
  scope: z.enum(["working", "staged"]).default("working"),
  workspaceRoot: workspaceRootSchema.default("."),
});

const mutationSchema = z.discriminatedUnion("action", [
  z.object({
    action: z.enum(["stage", "unstage"]),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    paths: z.array(z.string().trim().min(1).max(500)).min(1).max(20),
  }),
  z.object({
    action: z.literal("commit"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    message: z.string().trim().min(1).max(160),
  }),
  z.object({
    action: z.enum(["create-branch", "switch-branch"]),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    name: z.string().trim().min(1).max(120),
  }),
  z.object({
    action: z.literal("create-worktree"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    name: z.string().trim().min(1).max(64),
    branch: z.string().trim().min(1).max(120),
    startPoint: z.string().trim().min(1).max(120).optional(),
  }),
  z.object({
    action: z.literal("remove-worktree"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    name: z.string().trim().min(1).max(64),
  }),
]);

async function resolveConnection(connectionId?: string) {
  if (!connectionId || connectionId === "mounted") return null;
  if (!connectionId.startsWith("ssh-")) throw new Error("Invalid server connection identifier.");
  return getServerConnection(await getServerResourceId(), connectionId);
}

function sourceControlError(error: unknown) {
  const message = error instanceof Error ? error.message : "Source control could not complete the request.";
  const status = message === MOUNTED_GIT_UNAVAILABLE ? 503 : /not a git repository|nothing to commit|no changes added to commit/i.test(message)
    ? 409
    : /inside the active workspace|invalid server connection|between 1 and|single line|select between|branch names must|worktree names must|workspace roots must/i.test(message)
      ? 400
      : 500;
  return NextResponse.json({ error: message }, { status, headers: { "Cache-Control": "no-store" } });
}

export async function GET(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Source control requires an authenticated server workspace." }, { status: 403 });
  }
  const url = new URL(request.url);
  const parsed = querySchema.safeParse({
    connectionId: url.searchParams.get("connectionId") || undefined,
    path: url.searchParams.get("path") || undefined,
    scope: url.searchParams.get("scope") || undefined,
    workspaceRoot: url.searchParams.get("workspaceRoot") || undefined,
  });
  if (!parsed.success) return NextResponse.json({ error: "Invalid source-control request." }, { status: 400 });

  try {
    const connection = await resolveConnection(parsed.data.connectionId);
    if (parsed.data.path) {
      return NextResponse.json(await readGitWorkspaceDiff(connection, parsed.data.path, parsed.data.scope, parsed.data.workspaceRoot));
    }
    return NextResponse.json(await readGitWorkspaceStatus(connection, parsed.data.workspaceRoot));
  } catch (error) {
    return sourceControlError(error);
  }
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Source control requires an authenticated server workspace." }, { status: 403 });
  }

  let body: unknown;
  try {
    body = await readBoundedJson(request, 16_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid source-control request." }, { status: 400 });
  }
  const parsed = mutationSchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json({ error: "Choose a valid source-control action." }, { status: 400 });
  }

  try {
    const connection = await resolveConnection(parsed.data.connectionId);
    const result = await mutateGitWorkspace(connection, parsed.data, parsed.data.workspaceRoot);
    if (parsed.data.action === "create-worktree" || parsed.data.action === "remove-worktree") {
      const ownerId = await getServerResourceId(); await recordGovernanceAudit(ownerId, { category: "git", action: parsed.data.action, target: parsed.data.name, workspaceKey: memoryWorkspaceKey("server", parsed.data.connectionId ?? "mounted", parsed.data.workspaceRoot), outcome: "success", detail: null });
    }
    return NextResponse.json(result, { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return sourceControlError(error);
  }
}
