import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import {
  archiveUnreadableServerConnectionStore,
  deleteServerConnection,
  getServerConnection,
  listServerConnections,
  recordServerConnectionCheck,
  saveServerConnection,
  serverConnectionFailureReason,
  sshConnectionInputSchema,
  UnreadableServerConnectionStoreError,
} from "@/lib/server-connections";
import { sshConnectionErrorDetails, testSshConnection } from "@/lib/ssh-client";

export const runtime = "nodejs";

const requestSchema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("test"), connection: sshConnectionInputSchema }),
  z.object({
    action: z.literal("save"),
    connection: sshConnectionInputSchema.and(z.object({ fingerprint: z.string().trim().min(8).max(200) })),
  }),
  z.object({ action: z.literal("delete"), connectionId: z.string().trim().min(1).max(80) }),
  z.object({ action: z.literal("health"), connectionId: z.string().trim().min(1).max(80) }),
  z.object({ action: z.literal("archive-unreadable") }),
]);

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) throw new Error("Server connection access is not authorized.");
  return getServerResourceId();
}

export async function GET() {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  try {
    return NextResponse.json({ connections: await listServerConnections(await authorize()) });
  } catch (error) {
    if (error instanceof UnreadableServerConnectionStoreError) {
      return NextResponse.json({ error: error.message, code: error.code, recoverable: true }, { status: 409 });
    }
    return NextResponse.json({ error: error instanceof Error ? error.message : "Connections could not be loaded." }, { status: 403 });
  }
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  let body: unknown;
  try { body = await readBoundedJson(request, 100_000); }
  catch (error) { return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid connection request." }, { status: 400 }); }
  const parsed = requestSchema.safeParse(body);
  if (!parsed.success) return NextResponse.json({ error: parsed.error.issues[0]?.message ?? "Invalid connection settings." }, { status: 400 });
  try {
    const ownerId = await authorize();
    if (parsed.data.action === "archive-unreadable") {
      return NextResponse.json(await archiveUnreadableServerConnectionStore(ownerId));
    }
    if (parsed.data.action === "delete") return NextResponse.json(await deleteServerConnection(ownerId, parsed.data.connectionId));
    if (parsed.data.action === "health") {
      const connection = await getServerConnection(ownerId, parsed.data.connectionId);
      const verified = await testSshConnection(connection, connection.fingerprint).catch(async (error: unknown) => {
        await recordServerConnectionCheck(ownerId, connection.id, sshConnectionErrorDetails(error).code ?? "unavailable");
        throw error;
      });
      await recordServerConnectionCheck(ownerId, connection.id, "connected");
      return NextResponse.json(verified);
    }
    if (parsed.data.action === "test") return NextResponse.json(await testSshConnection(parsed.data.connection));
    const verified = await testSshConnection(parsed.data.connection, parsed.data.connection.fingerprint);
    return NextResponse.json({ connection: await saveServerConnection(ownerId, { ...parsed.data.connection, fingerprint: verified.fingerprint }, "connected") });
  } catch (error) {
    if (error instanceof UnreadableServerConnectionStoreError) {
      return NextResponse.json({ error: error.message, code: error.code, recoverable: true }, { status: 409 });
    }
    const details = sshConnectionErrorDetails(error);
    const message = parsed.data.action === "delete" ? "The saved connection could not be removed."
      : parsed.data.action === "archive-unreadable" ? "The saved connection vault could not be archived."
      : serverConnectionFailureReason(details.code ?? "unavailable");
    return NextResponse.json({ error: message, ...details }, { status: 400 });
  }
}
