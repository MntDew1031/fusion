import { NextResponse } from "next/server";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { exportMemoryVault, memoryVaultExportRequestSchema } from "@/lib/memory-vault-portability";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";

export const runtime = "nodejs";

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 2_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid Memory Vault export request." }, { status: 400 });
  }
  const parsed = memoryVaultExportRequestSchema.safeParse(body);
  if (!parsed.success) return NextResponse.json({ error: "Invalid Memory Vault export request.", issues: parsed.error.issues }, { status: 400 });
  try {
    if (!(await serverWorkspaceAccessAllowed())) throw new Error("Memory export requires a signed-in Fusion identity.");
    const payload = await exportMemoryVault(await getServerResourceId(), parsed.data);
    const date = payload.exportedAt.slice(0, 10);
    return new NextResponse(`${JSON.stringify(payload, null, 2)}\n`, {
      headers: {
        "Cache-Control": "no-store",
        "Content-Disposition": `attachment; filename="fusion-memory-vault-${date}.json"`,
        "Content-Type": "application/json; charset=utf-8",
        "X-Content-Type-Options": "nosniff",
      },
    });
  } catch (error) {
    return NextResponse.json({ error: error instanceof Error ? error.message : "Memory Vault could not be exported." }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }
}
