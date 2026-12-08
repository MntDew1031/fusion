import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import {
  createUserMcpServer,
  deleteUserMcpServer,
  listUserMcpServers,
  updateUserMcpServer,
  UserMcpServerError,
  userMcpServerCreateSchema,
  userMcpServerUpdateSchema,
} from "@/lib/user-mcp-servers";

export const runtime = "nodejs";

const deleteSchema = z.object({ id: z.string().uuid() });
const workspaceKeySchema = z.string().trim().min(1).max(120).regex(/^[a-z0-9-]+$/);

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) {
    throw new UserMcpServerError("MCP server access requires a signed-in Fusion identity.", 403);
  }
  return getServerResourceId();
}

function responseError(error: unknown, fallback: string) {
  if (error instanceof UserMcpServerError) return noStoreJson({ error: error.message }, error.status);
  if (error instanceof z.ZodError) return noStoreJson({ error: fallback, issues: error.issues }, 400);
  return noStoreJson({ error: fallback }, 500);
}

export async function GET(request: Request) {
  try {
    const workspaceKey = workspaceKeySchema.parse(new URL(request.url).searchParams.get("workspaceKey"));
    const ownerId = await authorize();
    const servers = (await listUserMcpServers(ownerId)).map((server) => ({
      ...server,
      enabled: server.enabledWorkspaceKeys.includes(workspaceKey),
    }));
    return noStoreJson({ workspaceKey, servers });
  } catch (error) {
    return responseError(error, "MCP servers could not be loaded.");
  }
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 16_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid MCP server." }, 400);
  }
  const parsed = userMcpServerCreateSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid MCP server.", issues: parsed.error.issues }, 400);
  try {
    const server = await createUserMcpServer(await authorize(), parsed.data);
    return noStoreJson({ server: { ...server, enabled: parsed.data.enabled } }, 201);
  } catch (error) {
    return responseError(error, "The MCP server could not be created.");
  }
}

export async function PATCH(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 16_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid MCP server update." }, 400);
  }
  const parsed = userMcpServerUpdateSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid MCP server update.", issues: parsed.error.issues }, 400);
  try {
    const server = await updateUserMcpServer(await authorize(), parsed.data);
    return noStoreJson({
      server: {
        ...server,
        enabled: parsed.data.workspaceKey
          ? server.enabledWorkspaceKeys.includes(parsed.data.workspaceKey)
          : undefined,
      },
    });
  } catch (error) {
    return responseError(error, "The MCP server could not be saved.");
  }
}

export async function DELETE(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 2_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid MCP server deletion." }, 400);
  }
  const parsed = deleteSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid MCP server deletion." }, 400);
  try {
    await deleteUserMcpServer(await authorize(), parsed.data.id);
    return noStoreJson({ deleted: true });
  } catch (error) {
    return responseError(error, "The MCP server could not be deleted.");
  }
}
