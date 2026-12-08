import { NextResponse } from "next/server";
import { recordGovernanceAudit } from "@/lib/governance-audit";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { MarketplaceTrustError, marketplaceTrustStatus, verifyMarketplacePackage } from "@/lib/marketplace-trust";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";

export const runtime = "nodejs";

export async function GET() {
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Marketplace status is not authorized." }, { status: 403 });
  }
  return NextResponse.json(marketplaceTrustStatus(), { headers: { "Cache-Control": "no-store" } });
}

/**
 * Verifies a signed marketplace package and returns the manifest plus the
 * provenance to persist. Verification is separate from installation so the
 * existing skill, workflow, and MCP creation paths keep sole ownership of
 * writing an extension.
 */
export async function POST(request: Request) {
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Marketplace installation is not authorized." }, { status: 403 });
  }

  let body: unknown;
  try {
    body = await readBoundedJson(request, 256_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid marketplace package." }, { status: 400 });
  }

  const ownerId = await getServerResourceId();
  const candidate = body as { publisher?: unknown; version?: unknown };
  const label = `${String(candidate.publisher ?? "unknown")}@${String(candidate.version ?? "unknown")}`;

  try {
    const verified = verifyMarketplacePackage(body);
    await recordGovernanceAudit(ownerId, {
      category: "extension",
      action: "marketplace-verified",
      target: label,
      workspaceKey: null,
      outcome: "success",
      detail: verified.provenance.digest.slice(0, 16),
    });
    return NextResponse.json(verified);
  } catch (error) {
    // A rejected package is security-relevant evidence, so record it as blocked
    // rather than letting a failed signature check pass silently.
    await recordGovernanceAudit(ownerId, {
      category: "extension",
      action: "marketplace-rejected",
      target: label,
      workspaceKey: null,
      outcome: "blocked",
      detail: error instanceof Error ? error.message.slice(0, 300) : null,
    }).catch(() => undefined);

    if (error instanceof MarketplaceTrustError) {
      return NextResponse.json({ error: error.message }, { status: error.status });
    }
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "The marketplace package could not be verified." },
      { status: 400 },
    );
  }
}
