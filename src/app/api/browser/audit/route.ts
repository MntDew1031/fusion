import { NextResponse } from "next/server";
import { z } from "zod";
import { browserAuditLimits, listBrowserAuditEvents } from "@/lib/browser-audit";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { ChatServerError, resolveBrowserChatWorkspace } from "@/lib/chat-server-assignment";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";

export const runtime = "nodejs";

const querySchema = z.object({
  threadId: z.string().trim().min(1).max(320),
  workspaceKey: z.string().trim().min(1).max(320),
});

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

export async function GET(request: Request) {
  try {
    if (!(await serverWorkspaceAccessAllowed())) throw new Error("Browser activity requires a signed-in Fusion identity.");
    const url = new URL(request.url);
    const query = querySchema.parse({
      threadId: url.searchParams.get("threadId"),
      workspaceKey: url.searchParams.get("workspaceKey"),
    });
    const ownerId = await getServerResourceId();
    const codeWorkspaceEnabled = webCodeWorkspaceEnabled();
    const workspaceKey = codeWorkspaceEnabled ? query.workspaceKey
      : await resolveBrowserChatWorkspace(ownerId, query.threadId, query.workspaceKey);
    const events = await listBrowserAuditEvents(ownerId, query.threadId, workspaceKey);
    return noStoreJson({
      events: codeWorkspaceEnabled ? events : events.map(({ id, threadId, actor, action, label, status, location, durationMs, createdAt }) =>
        ({ id, threadId, actor, action, label, status, location, durationMs, createdAt })),
      limits: browserAuditLimits(),
      replayMode: "read-only",
      redaction: "Text, form values, search terms, URL queries, fragments, and credentials are never retained.",
    });
  } catch (error) {
    if (error instanceof ChatServerError) return noStoreJson({ error: error.message, code: error.code }, error.status);
    return noStoreJson({ error: error instanceof Error ? error.message : "Browser activity could not be loaded." }, 500);
  }
}
