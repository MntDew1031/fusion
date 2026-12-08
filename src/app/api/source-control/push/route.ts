import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { z } from "zod";
import { getServerConnection } from "@/lib/server-connections";
import { getEnabledStoredGitRemote } from "@/lib/git-remotes";
import { applyReviewedGitPush, prepareGitPushReview } from "@/lib/git-push";
import { MOUNTED_GIT_UNAVAILABLE } from "@/lib/git-status";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { workspaceRootSchema } from "@/lib/workspace-root";
import { recordGovernanceAudit } from "@/lib/governance-audit";

export const runtime = "nodejs";
export const maxDuration = 120;

const baseSchema = z.object({
  connectionId: z.string().trim().min(1).max(80).default("mounted"),
  workspaceRoot: workspaceRootSchema.default("."),
  remoteId: z.string().uuid(),
  branch: z.string().trim().min(1).max(120),
});

const requestSchema = z.discriminatedUnion("action", [
  baseSchema.extend({ action: z.literal("preview") }),
  baseSchema.extend({
    action: z.literal("apply"),
    localHead: z.string().regex(/^[a-f0-9]{40,64}$/),
    remoteHead: z.string().regex(/^[a-f0-9]{40,64}$/).nullable(),
    reviewToken: z.string().min(32).max(128),
  }),
]);

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) return NextResponse.json({ error: "Git push requires an authenticated server workspace." }, { status: 403 });
  let body: unknown;
  try { body = await readBoundedJson(request, 12_000); }
  catch (error) { return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid push request." }, { status: 400 }); }
  const parsed = requestSchema.safeParse(body);
  if (!parsed.success) return NextResponse.json({ error: "Choose a valid push review action." }, { status: 400 });
  if (parsed.data.connectionId === "mounted") {
    return NextResponse.json({ error: MOUNTED_GIT_UNAVAILABLE }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }
  try {
    const ownerId = await getServerResourceId();
    const connection = await getServerConnection(ownerId, parsed.data.connectionId);
    const workspaceKey = memoryWorkspaceKey("server", parsed.data.connectionId, parsed.data.workspaceRoot);
    const remote = await getEnabledStoredGitRemote(ownerId, parsed.data.remoteId, workspaceKey);
    const options = { ownerId, workspaceKey, connection, workspaceRoot: parsed.data.workspaceRoot, remote, branch: parsed.data.branch };
    const result = parsed.data.action === "preview"
      ? await prepareGitPushReview(options)
      : await applyReviewedGitPush({ ...options, localHead: parsed.data.localHead, remoteHead: parsed.data.remoteHead, reviewToken: parsed.data.reviewToken });
    await recordGovernanceAudit(ownerId, { category: "git", action: parsed.data.action === "preview" ? "push-preview" : "push-apply", target: remote.name, workspaceKey, outcome: "success", detail: `${parsed.data.branch} ${"localHead" in result ? result.localHead.slice(0, 12) : ""}`.trim() });
    return NextResponse.json(result, { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    const message = error instanceof Error ? error.message : "The push review failed.";
    const status = /not enabled|not authorized|allowlist/i.test(message) ? 403 : /changed after review|no reviewed commits|not an ancestor|will not force|expired/i.test(message) ? 409 : 400;
    return NextResponse.json({ error: message }, { status, headers: { "Cache-Control": "no-store" } });
  }
}
