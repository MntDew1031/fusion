import { NextResponse } from "next/server";
import { extensionApiContract } from "@/lib/extension-api";
import { serverWorkspaceAccessAllowed } from "@/lib/server-identity";

export const runtime = "nodejs";

/**
 * Publishes the stable extension API surface so an extension author can check
 * what a given deployment guarantees rather than inferring it from a stored
 * record. The contract carries no user data — it is the schema shape only.
 */
export async function GET() {
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Extension contract access is not authorized." }, { status: 403 });
  }
  return NextResponse.json(extensionApiContract(), { headers: { "Cache-Control": "no-store" } });
}
