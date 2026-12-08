import { NextResponse } from "next/server";
import { encryptionKeyringStatus } from "@/lib/encryption-keyring";
import { recordGovernanceAudit } from "@/lib/governance-audit";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { enforceSameOrigin, RequestSafetyError } from "@/lib/http-safety";

export async function GET() {
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Keyring status is not authorized." }, { status: 403 });
  }

  try {
    return NextResponse.json(encryptionKeyringStatus(), {
      headers: { "Cache-Control": "no-store" },
    });
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "Keyring status failed." },
      { status: 503, headers: { "Cache-Control": "no-store" } },
    );
  }
}

export async function POST(request: Request) {
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Keyring audit is not authorized." }, { status: 403 });
  }

  try {
    enforceSameOrigin(request);
    const ownerId = await getServerResourceId();
    const status = encryptionKeyringStatus();
    await recordGovernanceAudit(ownerId, {
      category: "credential",
      action: "keyring-status-reviewed",
      target: status.currentKeyId,
      workspaceKey: null,
      outcome: "success",
      detail: `${status.previousKeyCount} previous keys`,
    });
    return NextResponse.json(status, {
      headers: { "Cache-Control": "no-store" },
    });
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "Keyring status failed." },
      {
        status: error instanceof RequestSafetyError ? error.status : 503,
        headers: { "Cache-Control": "no-store" },
      },
    );
  }
}
