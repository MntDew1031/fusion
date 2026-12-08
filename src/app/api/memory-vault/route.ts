import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import {
  deleteMemoryDocument,
  deleteEmptyMemoryDirectory,
  createMemoryDirectory,
  listMemoryDirectories,
  listMemoryDocuments,
  listMemoryDocumentHistory,
  loadMemoryVaultContext,
  MemoryVaultConflictError,
  readMemoryDocument,
  readMemoryDocumentRevision,
  readMemoryVaultConfig,
  effectiveMemoryWriteFolder,
  scopedMemoryPinLimit,
  restoreMemoryDocumentRevision,
  writeMemoryDocument,
  writeMemoryVaultConfig,
} from "@/lib/memory-vault";
import {
  memoryVaultConfigSchema,
  memoryVaultDirectoryPathSchema,
  memoryVaultPathSchema,
  memoryVaultRevisionIdSchema,
  memoryWorkspaceKeySchema,
  memoryServerSelectionSchema,
  MAX_MEMORY_VAULT_PINS,
  type MemoryVaultConfig,
  type MemoryVaultFileSummary,
  type MemoryWorkspaceSummary,
} from "@/lib/memory-vault-types";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { readServerMemoryScope, readServerSelection, workspaceCatalog } from "@/lib/connected-servers";
import { buildMemoryGalaxy, memoryNoteProvenance } from "@/lib/memory-galaxy";
import type { MemoryGalaxyPayload, MemoryGalaxySourceDocument } from "@/lib/memory-galaxy-types";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";

export const runtime = "nodejs";

const MAX_GALAXY_DOCUMENTS = 300;
const MAX_GALAXY_CONTENT_BYTES = 4_000_000;
const noStore = { headers: { "Cache-Control": "no-store" } };

const mutationSchema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("write"), path: memoryVaultPathSchema, content: z.string().max(100_000), mode: z.enum(["create", "overwrite"]), expectedHash: z.string().regex(/^[a-f0-9]{64}$/).optional() }),
  z.object({ action: z.literal("delete"), path: memoryVaultPathSchema, expectedHash: z.string().regex(/^[a-f0-9]{64}$/) }),
  z.object({ action: z.literal("createDirectory"), path: memoryVaultDirectoryPathSchema }),
  z.object({ action: z.literal("deleteDirectory"), path: memoryVaultDirectoryPathSchema }),
  z.object({ action: z.literal("restore"), path: memoryVaultPathSchema, revisionId: memoryVaultRevisionIdSchema, expectedHash: z.string().regex(/^[a-f0-9]{64}$/).optional() }),
  z.object({ action: z.literal("configure"), workspaceKey: memoryWorkspaceKeySchema, config: memoryVaultConfigSchema }),
]);

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) throw new Error("Memory Vault access requires a signed-in Fusion identity.");
  return getServerResourceId();
}

type MemoryScope = Awaited<ReturnType<typeof readServerMemoryScope>>;

async function serverScope(ownerId: string, url: URL, inventory?: MemoryVaultFileSummary[]) {
  const requested = url.searchParams.get("server");
  if (!requested && webCodeWorkspaceEnabled()) return null;
  return readServerMemoryScope(ownerId, memoryServerSelectionSchema.parse(requested ?? await readServerSelection(ownerId)), inventory);
}

function scopedPath(scope: MemoryScope, path: string, direction: "public" | "private") {
  const mapped = direction === "public" ? scope.toPublicPath(path) : scope.toPrivatePath(path);
  if (!mapped) throw new Error("That note is outside the selected server.");
  return mapped;
}

function scopedConfig(scope: MemoryScope, config: MemoryVaultConfig): MemoryVaultConfig {
  return {
    version: 1,
    includeShared: config.includeShared,
    selectedPaths: scope.all ? [] : config.selectedPaths.flatMap((path) => scope.toPublicPath(path) ?? []),
    defaultWriteFolder: scope.all ? "shared" : scopedPath(scope, effectiveMemoryWriteFolder(scope.workspaceKey, config, true), "public"),
  };
}

function projectGraph(scope: MemoryScope, graph: MemoryGalaxyPayload): MemoryGalaxyPayload {
  const pathFor = (path: string) => path === "workspaces" || path === "handoffs" ? path : scopedPath(scope, path, "public");
  const ids = new Map(graph.nodes.map(({ id, path }) => [id, `${id.split(":", 1)[0]}:${pathFor(path)}`]));
  return {
    ...graph,
    nodes: graph.nodes.map((node) => ({
      ...node,
      id: ids.get(node.id)!,
      path: pathFor(node.path),
      parentId: node.parentId ? ids.get(node.parentId) : undefined,
      workspaceKey: node.workspaceKey ? pathFor(`workspaces/${node.workspaceKey}`).slice(11) : undefined,
    })),
    edges: graph.edges.map((edge) => {
      const source = ids.get(edge.source)!;
      const target = ids.get(edge.target)!;
      return { id: `${edge.kind}:${source}:${target}`, kind: edge.kind, source, target };
    }),
  };
}

async function galaxyPayload(ownerId: string, inventory: MemoryVaultFileSummary[], directories: string[], workspaces: MemoryWorkspaceSummary[]): Promise<MemoryGalaxyPayload> {
  const selectedSummaries = [] as MemoryVaultFileSummary[];
  let contentBytes = 0;
  let truncated = inventory.length > MAX_GALAXY_DOCUMENTS;
  for (const summary of inventory.slice(0, MAX_GALAXY_DOCUMENTS)) {
    if (contentBytes + summary.size > MAX_GALAXY_CONTENT_BYTES) {
      truncated = true;
      continue;
    }
    selectedSummaries.push(summary);
    contentBytes += summary.size;
  }
  const documents: MemoryGalaxySourceDocument[] = await Promise.all(selectedSummaries.map((summary) => readMemoryDocument(ownerId, summary.path)));
  return buildMemoryGalaxy({ inventory, directories, workspaces, documents, truncated });
}

export async function GET(request: Request) {
  let scoped = !webCodeWorkspaceEnabled();
  try {
    const ownerId = await authorize();
    const url = new URL(request.url);
    scoped ||= url.searchParams.has("server");
    const scope = await serverScope(ownerId, url);
    const workspaceKey = scope?.workspaceKey ?? memoryWorkspaceKeySchema.parse(url.searchParams.get("workspaceKey") ?? "browser-browser");
    const path = url.searchParams.get("path");
    // Previously saved chat citations can reference the selected server's stored path.
    const requestedPath = path && scope && !scope.toPublicPath(path) ? scopedPath(scope, path, "private") : path;
    const project = <T extends { path: string }>(value: T) =>
      scope ? { ...value, path: scopedPath(scope, value.path, "public") } : value;
    const view = url.searchParams.get("view");
    if (requestedPath && view === "history") {
      const revisionId = url.searchParams.get("revisionId");
      if (revisionId) return NextResponse.json({ revision: project(await readMemoryDocumentRevision(ownerId, requestedPath, revisionId)) }, noStore);
      return NextResponse.json({ history: (await listMemoryDocumentHistory(ownerId, requestedPath)).map(project) }, noStore);
    }
    if (requestedPath && view !== "provenance") return NextResponse.json({ document: project(await readMemoryDocument(ownerId, requestedPath)) }, noStore);
    if (scope) {
      const [inventory, config, directories] = await Promise.all([
        listMemoryDocuments(ownerId), readMemoryVaultConfig(ownerId, workspaceKey), listMemoryDirectories(ownerId),
      ]);
      const files = inventory.filter(({ path }) => scope.toPublicPath(path));
      const folders = directories.filter((path) => scope.toPublicPath(path));
      if (view === "graph" || requestedPath) {
        const workspaces = scope.workspaces.map((workspace) => ({
          ...workspace, key: scopedPath(scope, `workspaces/${workspace.key}`, "private").slice(11),
        }));
        const graph = projectGraph(scope, await galaxyPayload(ownerId, files, folders, workspaces));
        if (!requestedPath) return NextResponse.json(graph, noStore);
        const document = project(await readMemoryDocument(ownerId, requestedPath));
        return NextResponse.json({ document, provenance: memoryNoteProvenance(graph, document.path) }, noStore);
      }
      const publicConfig = scopedConfig(scope, config);
      return NextResponse.json({
        workspaceKey: scope.workspaceId,
        defaultWriteFolder: publicConfig.defaultWriteFolder,
        config: publicConfig,
        pinnedLimit: scope.all ? 0 : scopedMemoryPinLimit(config),
        inventory: files.map(project),
        directories: folders.map((path) => scopedPath(scope, path, "public")),
        workspaces: scope.workspaces,
      }, noStore);
    }
    const [context, config, directories] = await Promise.all([
      loadMemoryVaultContext(ownerId, workspaceKey),
      readMemoryVaultConfig(ownerId, workspaceKey),
      listMemoryDirectories(ownerId),
    ]);
    const { workspaces } = await workspaceCatalog(ownerId, context.inventory);
    if (view === "graph") return NextResponse.json(await galaxyPayload(ownerId, context.inventory, directories, workspaces), noStore);
    if (requestedPath && view === "provenance") {
      const [document, graph] = await Promise.all([
        readMemoryDocument(ownerId, requestedPath),
        galaxyPayload(ownerId, context.inventory, directories, workspaces),
      ]);
      return NextResponse.json({ document, provenance: memoryNoteProvenance(graph, document.path) }, noStore);
    }
    return NextResponse.json({ ...context, config: { ...config, defaultWriteFolder: effectiveMemoryWriteFolder(workspaceKey, config) }, directories, workspaces }, noStore);
  } catch (error) {
    return NextResponse.json({ error: scoped ? "Memory Vault could not be loaded for the selected server." : error instanceof Error ? error.message : "Memory Vault could not be loaded." }, { status: 403, ...noStore });
  }
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 120_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid Memory Vault request." }, { status: 400 });
  }
  let scoped = !webCodeWorkspaceEnabled();
  let conflictScope: MemoryScope | null = null;
  try {
    const ownerId = await authorize();
    const url = new URL(request.url);
    scoped ||= url.searchParams.has("server");
    const scope = await serverScope(ownerId, url);
    conflictScope = scope;
    if (scope && body && typeof body === "object" && "action" in body) {
      if (body.action === "configure" && "config" in body) {
        if (scope.all) return NextResponse.json({ error: "Choose a server to change automatic context." }, { status: 400 });
        const config = z.object({ version: z.literal(1), includeShared: z.boolean(), selectedPaths: z.array(z.string().max(320)).max(MAX_MEMORY_VAULT_PINS) }).parse(body.config);
        body = {
          action: "configure",
          workspaceKey: scope.workspaceKey,
          config: { ...config, selectedPaths: config.selectedPaths.map((path) => scopedPath(scope, path, "private")) },
        };
      } else if ("path" in body && typeof body.path === "string" && body.path.length <= 320) {
        body = { ...body, path: scopedPath(scope, body.path, "private") };
      } else {
        return NextResponse.json({ error: "Invalid Memory Vault request." }, { status: 400 });
      }
    }
    const parsed = mutationSchema.safeParse(body);
    if (!parsed.success) return NextResponse.json({ error: "Invalid Memory Vault request.", ...(!scoped && { issues: parsed.error.issues }) }, { status: 400 });
    const project = <T extends { path: string }>(value: T) =>
      scope ? { ...value, path: scopedPath(scope, value.path, "public") } : value;
    if (parsed.data.action === "configure") {
      const config = await writeMemoryVaultConfig(ownerId, parsed.data.workspaceKey, parsed.data.config, { scopeServer: !!scope });
      return NextResponse.json(scope
        ? { config: scopedConfig(scope, config), pinnedLimit: scopedMemoryPinLimit(config) }
        : { config });
    }
    if (parsed.data.action === "createDirectory") return NextResponse.json({ directory: project(await createMemoryDirectory(ownerId, parsed.data.path)) });
    if (parsed.data.action === "deleteDirectory") return NextResponse.json({ directory: project(await deleteEmptyMemoryDirectory(ownerId, parsed.data.path)) });
    if (parsed.data.action === "delete") return NextResponse.json(project(await deleteMemoryDocument(ownerId, parsed.data.path, parsed.data.expectedHash)));
    if (parsed.data.action === "restore") return NextResponse.json({ document: project(await restoreMemoryDocumentRevision(ownerId, parsed.data)) });
    return NextResponse.json({ document: project(await writeMemoryDocument(ownerId, parsed.data)) });
  } catch (error) {
    const status = error instanceof MemoryVaultConflictError ? 409 : 400;
    const conflict = error instanceof MemoryVaultConflictError ? error.conflict : undefined;
    const publicPath = conflict && (conflictScope ? conflictScope.toPublicPath(conflict.path) : scoped ? null : conflict.path);
    return NextResponse.json({
      error: scoped ? status === 409 ? "The note changed. Reload it and try again." : "Memory Vault could not be updated for the selected server." : error instanceof Error ? error.message : "Memory Vault could not be updated.",
      ...(conflict && publicPath ? { conflict: { ...conflict, path: publicPath } } : {}),
    }, { status, ...noStore });
  }
}
