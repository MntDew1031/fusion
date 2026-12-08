import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { randomBytes } from "node:crypto";
import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerConnection } from "@/lib/server-connections";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { issueTerminalTicket } from "@/lib/terminal-ticket";
import { MOUNTED_EXECUTION_UNAVAILABLE } from "@/lib/terminal-policy";
import { workspaceRootSchema } from "@/lib/workspace-root";

export const runtime = "nodejs";

const sessionSchema = z.object({
  connectionId: z.string().trim().min(1).max(80).default("mounted"),
  workspaceRoot: workspaceRootSchema.default("."),
});

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Direct terminal access is not authorized." }, { status: 403 });
  }
  let body: unknown;
  try { body = await readBoundedJson(request, 2_000); }
  catch (error) { return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid terminal session request." }, { status: 400 }); }
  const parsed = sessionSchema.safeParse(body);
  if (!parsed.success) return NextResponse.json({ error: "Choose a valid server workspace." }, { status: 400 });
  if (parsed.data.connectionId === "mounted") {
    return NextResponse.json({ error: MOUNTED_EXECUTION_UNAVAILABLE }, { status: 503 });
  }

  try {
    const ownerId = await getServerResourceId();
    await getServerConnection(ownerId, parsed.data.connectionId);
    const expiresAt = Date.now() + 45_000;
    return NextResponse.json({
      ticket: issueTerminalTicket({
        version: 1,
        ownerId,
        connectionId: parsed.data.connectionId,
        workspaceRoot: parsed.data.workspaceRoot,
        expiresAt,
        nonce: randomBytes(16).toString("hex"),
      }),
      expiresAt,
      path: "/terminal-socket",
      ...(process.env.FUSION_TERMINAL_PUBLIC_URL?.trim()
        ? { endpoint: process.env.FUSION_TERMINAL_PUBLIC_URL.trim() }
        : {}),
    }, { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return NextResponse.json({ error: error instanceof Error ? error.message : "A terminal session could not be created." }, { status: 400 });
  }
}
