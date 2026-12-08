import { createHash } from "node:crypto";
import { z } from "zod";
import { chatSyncEnabled } from "@/lib/chat-sync-feature";
import {
  ConnectedServerUnavailableError,
  ConnectedServerChangedError,
  exportConnectedServerNotes,
  connectedServerMutationSchema,
  mutateConnectedServers,
  readChatServerCatalog,
  readConnectedServers,
  readServerSelection,
} from "@/lib/connected-servers";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { memoryServerSelectionSchema, memoryWorkspaceKeySchema } from "@/lib/memory-vault-types";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";

export const runtime = "nodejs";

const requestSchema = connectedServerMutationSchema.and(z.object({
  workspaceKey: memoryWorkspaceKeySchema.default("browser-browser"),
  server: memoryServerSelectionSchema.optional(),
}));

function response(body: unknown, status = 200) {
  return Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
}

async function ownerId() {
  try {
    if (await serverWorkspaceAccessAllowed()) return await getServerResourceId();
  } catch {
    return undefined;
  }
}

async function chatCounts(owner: string) {
  try {
    const { readChatServerCounts } = await import("@/lib/chat-server-assignment");
    return await readChatServerCounts(owner, await readChatServerCatalog(owner));
  } catch {
    return undefined;
  }
}

function serverHost(request: Request) {
  const url = new URL(request.url);
  const configured = process.env.FUSION_PUBLIC_URL;
  return configured ? URL.parse(configured)?.hostname || url.hostname : url.hostname;
}

function pairingScope(owner: string) {
  return createHash("sha256").update("fusion-web-node-pairing:" + owner).digest("hex");
}

async function snapshot(request: Request, owner: string, workspaceKey: string, server?: string) {
  const counts = await chatCounts(owner);
  const codeWorkspace = webCodeWorkspaceEnabled();
  const data = await readConnectedServers(owner, workspaceKey, {
    host: serverHost(request),
    chatCounts: counts?.byServerId,
    notAssignedChatCount: counts?.notAssigned,
    canAddServer: codeWorkspace,
  }, server ?? (codeWorkspace ? undefined : await readServerSelection(owner)));
  return { ...data, pairingScope: pairingScope(owner), chatSyncEnabled: chatSyncEnabled() };
}

export async function GET(request: Request) {
  const owner = await ownerId();
  if (!owner) return response({ error: "Connected servers require a signed-in Fusion identity." }, 403);
  const query = new URL(request.url).searchParams;
  if (query.get("pairingScope") === "1") return response({ pairingScope: pairingScope(owner) });
  const workspaceKey = memoryWorkspaceKeySchema.safeParse(query.get("workspaceKey") ?? "browser-browser");
  const server = memoryServerSelectionSchema.optional().safeParse(query.get("server") ?? undefined);
  if (!workspaceKey.success || !server.success) return response({ error: "Invalid memory workspace." }, 400);
  try {
    return response(await snapshot(request, owner, workspaceKey.data, server.data));
  } catch {
    return response({ error: "Connected servers could not be loaded." }, 500);
  }
}

export async function POST(request: Request) {
  const owner = await ownerId();
  if (!owner) return response({ error: "Connected servers require a signed-in Fusion identity." }, 403);
  let body: unknown;
  try {
    body = await readBoundedJson(request, 4_096);
  } catch (error) {
    return safetyErrorResponse(error) ?? response({ error: "Invalid connected server request." }, 400);
  }
  const parsed = requestSchema.safeParse(body);
  if (!parsed.success) return response({ error: "Invalid connected server request." }, 400);
  const { workspaceKey, server, ...mutation } = parsed.data;
  try {
    if (mutation.action === "export") {
      const archive = await exportConnectedServerNotes(owner, mutation.id);
      return new Response(JSON.stringify(archive, null, 2), { headers: {
        "Content-Type": "application/json", "Cache-Control": "no-store",
        "Content-Disposition": 'attachment; filename="fusion-workspace-notes.json"',
      } });
    }
    const targetServer = server ?? (mutation.action === "default" && !webCodeWorkspaceEnabled()
      ? await readServerSelection(owner) : undefined);
    await mutateConnectedServers(owner, workspaceKey, mutation, targetServer);
  } catch (error) {
    if (error instanceof ConnectedServerChangedError) return response({ error: "The workspace changed. Reload Connected servers and review it before deleting." }, 409);
    if (error instanceof ConnectedServerUnavailableError) return response({ error: "That server or memory workspace is no longer available." }, 404);
    return response({ error: "Connected server settings could not be updated." }, 409);
  }
  try {
    return response(await snapshot(request, owner, workspaceKey, server));
  } catch {
    return response({ error: "The change was saved. Reload Connected servers to see it." }, 500);
  }
}
