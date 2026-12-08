import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { getServerResourceId } from "@/lib/server-identity";
import { getServerConnection } from "@/lib/server-connections";
import { runRemoteTerminalCommand } from "@/lib/remote-workspace";
import { MOUNTED_EXECUTION_UNAVAILABLE } from "@/lib/terminal-policy";
import { workspaceRootSchema } from "@/lib/workspace-root";

export const runtime = "nodejs";

const terminalRequestSchema = z.object({
  command: z.string().trim().min(1).max(4_000),
  cwd: z.string().trim().max(240).default("."),
  connectionId: z.string().trim().min(1).max(80).optional(),
  workspaceRoot: workspaceRootSchema.default("."),
});

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Direct terminal access is not authorized." }, { status: 403 });
  }

  let body: unknown;
  try {
    body = await readBoundedJson(request, 12_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid terminal request." }, { status: 400 });
  }

  const parsed = terminalRequestSchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json({ error: "Enter a valid command and workspace directory." }, { status: 400 });
  }

  const { connectionId, command, cwd, workspaceRoot } = parsed.data;
  if (!connectionId || connectionId === "mounted") {
    return NextResponse.json({ error: MOUNTED_EXECUTION_UNAVAILABLE }, { status: 503 });
  }

  try {
    const connection = await getServerConnection(await getServerResourceId(), connectionId);
    return NextResponse.json(await runRemoteTerminalCommand(connection, command, cwd || ".", workspaceRoot));
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "The command could not be run." },
      { status: 400 },
    );
  }
}
