import { randomUUID } from "node:crypto";
import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { discoverUserMcpTools } from "@/lib/user-mcp-runtime";
import {
  getStoredUserMcpServer,
  UserMcpServerError,
  userMcpAuthTypeSchema,
  userMcpServerCreateSchema,
  type StoredUserMcpServer,
} from "@/lib/user-mcp-servers";

export const runtime = "nodejs";
export const maxDuration = 30;

const discoverySchema = z.object({
  id: z.string().uuid().optional(),
  name: z.string().trim().min(1).max(48).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/).optional(),
  description: z.string().trim().max(400).optional(),
  url: z.string().trim().url().max(2_048).optional(),
  authType: userMcpAuthTypeSchema.optional(),
  credential: z.string().max(8_192).optional(),
  headerName: z.string().trim().max(80).optional(),
  workspaceKey: z.string().trim().min(1).max(120).regex(/^[a-z0-9-]+$/),
});

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 14_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid MCP discovery request." }, 400);
  }
  const parsed = discoverySchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid MCP discovery request.", issues: parsed.error.issues }, 400);
  if (!(await serverWorkspaceAccessAllowed())) {
    return noStoreJson({ error: "MCP discovery requires a signed-in Fusion identity." }, 403);
  }

  try {
    const ownerId = await getServerResourceId();
    const current = parsed.data.id ? await getStoredUserMcpServer(ownerId, parsed.data.id) : undefined;
    const candidate = userMcpServerCreateSchema.parse({
      name: parsed.data.name ?? current?.name,
      description: parsed.data.description ?? current?.description ?? "",
      url: parsed.data.url ?? current?.url,
      authType: parsed.data.authType ?? current?.authType ?? "none",
      credential: parsed.data.credential || current?.credential,
      headerName: parsed.data.headerName ?? current?.headerName,
      allowedToolNames: current?.allowedToolNames ?? [],
      workspaceKey: parsed.data.workspaceKey,
      enabled: true,
    });
    const server: StoredUserMcpServer = {
      id: current?.id ?? randomUUID(),
      name: candidate.name,
      description: candidate.description,
      url: candidate.url,
      authType: candidate.authType,
      credential: candidate.authType === "none" ? undefined : candidate.credential,
      headerName: candidate.authType === "header" ? candidate.headerName : undefined,
      allowedToolNames: current?.allowedToolNames ?? [],
      enabledWorkspaceKeys: current?.enabledWorkspaceKeys ?? [candidate.workspaceKey],
      createdAt: current?.createdAt ?? new Date().toISOString(),
      updatedAt: current?.updatedAt ?? new Date().toISOString(),
    };
    const tools = await discoverUserMcpTools(server);
    return noStoreJson({ tools });
  } catch (error) {
    if (error instanceof UserMcpServerError) return noStoreJson({ error: error.message }, error.status);
    if (error instanceof z.ZodError) return noStoreJson({ error: "Complete the required server fields before testing.", issues: error.issues }, 400);
    return noStoreJson({
      error: "MCP discovery failed. Check the endpoint, credentials, operator host allowlist, and server logs.",
    }, 502);
  }
}
