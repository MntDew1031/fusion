import { NextResponse } from "next/server";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { applyMemoryVaultArchiveImport, previewMemoryVaultArchiveImport } from "@/lib/memory-vault-archive-import";
import { MAX_MEMORY_ARCHIVE_IMPORT_BYTES, memoryArchiveImportRequestSchema, memoryArchiveWorkspaceMappingSchema } from "@/lib/memory-vault-archive-import-types";
import { MemoryVaultConflictError } from "@/lib/memory-vault";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { opaqueMemoryWorkspaceKey, readServerMemoryScope } from "@/lib/connected-servers";
import { z } from "zod";

export const runtime = "nodejs";

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) throw new Error("Memory archive restore requires a signed-in Fusion identity.");
  return getServerResourceId();
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, MAX_MEMORY_ARCHIVE_IMPORT_BYTES);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid Memory archive request." }, { status: 400 });
  }
  const scoped = new URL(request.url).searchParams.has("server");
  try {
    const ownerId = await authorize();
    const scope = scoped ? await readServerMemoryScope(ownerId, "all") : null;
    const targetKeys = new Map<string, string>();
    const sourceKeys = new Map<string, string>();
    const remap = (path: string, keys: ReadonlyMap<string, string>) =>
      path.replace(/^workspaces\/([^/]+)(?=\/|$)/, (_, key: string) => {
        const mapped = keys.get(key);
        if (!mapped) throw new Error("That workspace is outside the reviewed archive.");
        return `workspaces/${mapped}`;
      });
    if (scope) {
      const request = z.object({
        workspaceMappings: z.array(memoryArchiveWorkspaceMappingSchema).max(500),
        selectedPaths: z.array(z.string().max(320)).max(500).optional(),
      }).passthrough().parse(body);
      const workspaceMappings = request.workspaceMappings.map(({ sourceWorkspaceKey, targetWorkspaceKey }) => {
        const resolved = targetWorkspaceKey === sourceWorkspaceKey
          ? sourceWorkspaceKey : scope.toPrivatePath(`workspaces/${targetWorkspaceKey}`)?.slice(11);
        if (!resolved) throw new Error("That Memory workspace is no longer available.");
        sourceKeys.set(sourceWorkspaceKey, `archive-${sourceKeys.size + 1}`);
        targetKeys.set(resolved, scope.toPublicPath(`workspaces/${resolved}`)?.slice(11) ?? opaqueMemoryWorkspaceKey(ownerId, resolved));
        return { sourceWorkspaceKey, targetWorkspaceKey: resolved };
      });
      const privateKeys = new Map([...targetKeys].map(([key, value]) => [value, key]));
      body = {
        ...request,
        workspaceMappings,
        ...(request.selectedPaths && { selectedPaths: request.selectedPaths.map((path) => remap(path, privateKeys)) }),
      };
    }
    const parsed = memoryArchiveImportRequestSchema.safeParse(body);
    if (!parsed.success) return NextResponse.json({ error: "Invalid Memory archive request.", ...(!scoped && { issues: parsed.error.issues }) }, { status: 400 });
    const payload = parsed.data.action === "previewArchive"
      ? await previewMemoryVaultArchiveImport(ownerId, parsed.data)
      : await applyMemoryVaultArchiveImport(ownerId, parsed.data);
    const projected = scope && "items" in payload ? {
      ...payload,
      sourceWorkspaces: payload.sourceWorkspaces.map((key) => sourceKeys.get(key)),
      items: payload.items.map((item) => ({
        ...item, sourcePath: remap(item.sourcePath, sourceKeys), targetPath: remap(item.targetPath, targetKeys),
      })),
    } : payload;
    return NextResponse.json(projected, { headers: { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" } });
  } catch (error) {
    return NextResponse.json(
      { error: !scoped && error instanceof Error ? error.message : "Memory archive restore could not be processed." },
      { status: error instanceof MemoryVaultConflictError ? 409 : 400, headers: { "Cache-Control": "no-store" } },
    );
  }
}
