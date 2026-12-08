import { NextResponse } from "next/server";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { applyMemoryImport, previewMemoryImport } from "@/lib/memory-vault-import";
import { MAX_MEMORY_IMPORT_TOTAL_BYTES, memoryImportRequestSchema } from "@/lib/memory-vault-import-types";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { readServerMemoryScope, readServerSelection } from "@/lib/connected-servers";
import { memoryServerSelectionSchema } from "@/lib/memory-vault-types";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";
import { z } from "zod";

export const runtime = "nodejs";

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) throw new Error("Memory import requires a signed-in Fusion identity.");
  return getServerResourceId();
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, MAX_MEMORY_IMPORT_TOTAL_BYTES + 250_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid Memory import request." }, { status: 400 });
  }
  const requested = new URL(request.url).searchParams.get("server");
  const scoped = requested !== null || !webCodeWorkspaceEnabled();
  try {
    const ownerId = await authorize();
    const scope = scoped ? await readServerMemoryScope(ownerId, memoryServerSelectionSchema.parse(requested ?? await readServerSelection(ownerId))) : null;
    if (scope) {
      const fields = z.object({ action: z.string(), destination: z.string().max(300), entries: z.array(z.record(z.string(), z.unknown())).max(100) }).passthrough().parse(body);
      const destination = scope.toPrivatePath(fields.destination);
      if (!destination || scope.all) throw new Error("Choose a server for the import destination.");
      body = {
        ...fields,
        destination,
        entries: fields.action === "applyImport" ? fields.entries.map((entry) => ({
          ...entry, targetPath: typeof entry.targetPath === "string" ? scope.toPrivatePath(entry.targetPath) : undefined,
        })) : fields.entries,
      };
    }
    const parsed = memoryImportRequestSchema.safeParse(body);
    if (!parsed.success) return NextResponse.json({ error: "Invalid Memory import request.", ...(!scoped && { issues: parsed.error.issues }) }, { status: 400 });
    const payload = parsed.data.action === "previewImport"
      ? await previewMemoryImport(ownerId, parsed.data)
      : await applyMemoryImport(ownerId, parsed.data);
    const projected = scope ? {
      ...payload,
      destination: scope.toPublicPath(payload.destination),
      ...("items" in payload ? { items: payload.items.map((item) => ({ ...item, targetPath: item.targetPath ? scope.toPublicPath(item.targetPath) : undefined })) }
        : { results: payload.results.map((item) => ({ ...item, targetPath: scope.toPublicPath(item.targetPath), error: item.error ? "The note could not be imported. Review the latest state." : undefined })) }),
    } : payload;
    return NextResponse.json(projected, { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return NextResponse.json({ error: !scoped && error instanceof Error ? error.message : "Memory import could not be processed for the selected server." }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }
}
