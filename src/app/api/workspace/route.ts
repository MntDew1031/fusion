import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { z } from "zod";
import { editorFileSchema } from "@/lib/editor-types";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import {
  createServerWorkspaceDirectory,
  deleteServerWorkspacePath,
  loadServerWorkspace,
  readServerWorkspaceFileSnapshots,
  renameServerWorkspacePath,
  writeServerWorkspaceFile,
  writeServerWorkspaceFilesAtomically,
} from "@/lib/server-workspace";
import { getServerResourceId } from "@/lib/server-identity";
import { getServerConnection } from "@/lib/server-connections";
import {
  createRemoteWorkspaceDirectory,
  deleteRemoteWorkspacePath,
  loadRemoteWorkspace,
  readRemoteWorkspaceFileSnapshots,
  renameRemoteWorkspacePath,
  writeRemoteWorkspaceFile,
  writeRemoteWorkspaceFilesAtomically,
} from "@/lib/remote-workspace";
import { workspaceRootSchema } from "@/lib/workspace-root";
import { sshConnectionErrorDetails } from "@/lib/ssh-client";
import { workosConfigured } from "@/lib/workos";
import { HostedWorkspaceConflict } from "@/lib/hosted-checkpoint-store";
import {
  HostedWorkspaceInputError,
  hostedWorkspaceSnapshots,
  hostedWorkspaceStore,
  loadHostedWorkspace,
  mutateHostedWorkspace,
} from "@/lib/hosted-workspace";

export const runtime = "nodejs";

const mutationSchema = z.discriminatedUnion("action", [
  z.object({
    action: z.literal("restore"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    checkpointId: z.string().uuid(),
  }),
  z.object({
    action: z.literal("write"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    file: editorFileSchema,
    overwrite: z.boolean(),
  }),
  z.object({
    action: z.literal("write-bundle"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    changes: z.array(z.object({
      file: editorFileSchema,
      overwrite: z.boolean(),
      expectedContent: z.string().max(250_000).optional(),
    })).min(1).max(80),
  }),
  z.object({
    action: z.literal("mkdir"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    path: z.string().trim().min(1).max(240),
  }),
  z.object({
    action: z.literal("rename"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    path: z.string().trim().min(1).max(240),
    newPath: z.string().trim().min(1).max(240),
  }),
  z.object({
    action: z.literal("delete"),
    connectionId: z.string().trim().min(1).max(80).optional(),
    workspaceRoot: workspaceRootSchema.default("."),
    path: z.string().trim().min(1).max(240),
    kind: z.enum(["file", "directory"]),
    recursive: z.boolean().default(false),
  }),
]);

export async function GET(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json(
      { enabled: false, error: "Server workspace access requires WorkOS identity or trusted local-owner mode." },
      { status: 403 },
    );
  }
  try {
    const connectionId = new URL(request.url).searchParams.get("connectionId");
    const workspaceRoot = workspaceRootSchema.parse(new URL(request.url).searchParams.get("workspaceRoot") || ".");
    if (connectionId?.startsWith("ssh-")) {
      const connection = await getServerConnection(await getServerResourceId(), connectionId);
      return NextResponse.json(await loadRemoteWorkspace(connection, workspaceRoot));
    }
    if (workosConfigured()) {
      if (connectionId && connectionId !== "mounted") return NextResponse.json({ error: "Invalid workspace connection." }, { status: 400 });
      const owner = await getServerResourceId();
      const store = await hostedWorkspaceStore();
      const snapshot = await store.run(owner, workspaceRoot, (scope) => loadHostedWorkspace(scope, workspaceRoot));
      return NextResponse.json(snapshot, { headers: { "Cache-Control": "no-store" } });
    }
    return NextResponse.json(await loadServerWorkspace(workspaceRoot));
  } catch (error) {
    if (workosConfigured() && !new URL(request.url).searchParams.get("connectionId")?.startsWith("ssh-")) {
      return hostedWorkspaceError(error);
    }
    const details = sshConnectionErrorDetails(error);
    const transient = details.code === "network-unreachable" || details.code === "ssh-handshake-failed";
    return NextResponse.json(
      {
        enabled: true,
        error: error instanceof Error ? error.message : "Workspace could not be loaded.",
        ...details,
      },
      { status: transient ? 503 : 500 },
    );
  }
}

function hostedWorkspaceError(error: unknown) {
  const status = error instanceof HostedWorkspaceConflict ? 409 : error instanceof HostedWorkspaceInputError ? 400 : 500;
  const message = status !== 500 && error instanceof Error ? error.message : "The hosted workspace could not complete the request.";
  return NextResponse.json({ error: message }, { status, headers: { "Cache-Control": "no-store" } });
}

async function hostedWorkspaceMutation(mutation: z.infer<typeof mutationSchema>) {
  const { workspaceRoot, connectionId } = mutation;
  if (connectionId && connectionId !== "mounted") return NextResponse.json({ error: "Invalid workspace connection." }, { status: 400 });
  try {
    const owner = await getServerResourceId();
    const store = await hostedWorkspaceStore();
    const result = await store.run(owner, workspaceRoot, async (scope) => {
      try {
        return await mutateHostedWorkspace(scope, mutation);
      } catch (error) {
        if (!(error instanceof HostedWorkspaceConflict) || mutation.action !== "write-bundle") throw error;
        const snapshots = await hostedWorkspaceSnapshots(scope, mutation.changes.map(({ file }) => file.path));
        return {
          error: error.message,
          code: "stale-base",
          conflicts: snapshots.map((snapshot, index) => ({ ...snapshot, language: mutation.changes[index].file.language })),
        };
      }
    });
    if (!result) return NextResponse.json({ error: "That checkpoint is no longer available in this workspace." }, { status: 404 });
    return NextResponse.json(result, { status: "conflicts" in result ? 409 : 200, headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return hostedWorkspaceError(error);
  }
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) {
    return NextResponse.json({ error: "Server workspace writes are not authorized." }, { status: 403 });
  }
  let body: unknown;
  try {
    body = await readBoundedJson(request, 1_500_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid request." }, { status: 400 });
  }
  const parsed = mutationSchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json({ error: "Invalid workspace write request." }, { status: 400 });
  }
  if (workosConfigured() && !parsed.data.connectionId?.startsWith("ssh-")) {
    return hostedWorkspaceMutation(parsed.data);
  }
  if (parsed.data.action === "restore") {
    return NextResponse.json({ error: "Hosted checkpoints are unavailable for this connection." }, { status: 404 });
  }
  try {
    const connection = parsed.data.connectionId?.startsWith("ssh-")
      ? await getServerConnection(await getServerResourceId(), parsed.data.connectionId)
      : null;
    const workspaceRoot = parsed.data.workspaceRoot;
    if (parsed.data.action === "mkdir") {
      if (connection) return NextResponse.json(await createRemoteWorkspaceDirectory(connection, parsed.data.path, workspaceRoot));
      return NextResponse.json(await createServerWorkspaceDirectory(parsed.data.path, workspaceRoot));
    }
    if (parsed.data.action === "rename") {
      if (connection) return NextResponse.json(await renameRemoteWorkspacePath(connection, parsed.data.path, parsed.data.newPath, workspaceRoot));
      return NextResponse.json(
        await renameServerWorkspacePath(parsed.data.path, parsed.data.newPath, workspaceRoot),
      );
    }
    if (parsed.data.action === "delete") {
      if (connection) {
        return NextResponse.json(await deleteRemoteWorkspacePath(
          connection,
          parsed.data.path,
          parsed.data.kind,
          parsed.data.recursive,
          workspaceRoot,
        ));
      }
      return NextResponse.json(await deleteServerWorkspacePath(
        parsed.data.path,
        parsed.data.kind,
        parsed.data.recursive,
        workspaceRoot,
      ));
    }
    if (parsed.data.action === "write-bundle") {
      if (connection) return NextResponse.json(await writeRemoteWorkspaceFilesAtomically(connection, parsed.data.changes, workspaceRoot));
      return NextResponse.json(await writeServerWorkspaceFilesAtomically(parsed.data.changes, workspaceRoot));
    }
    if (connection) return NextResponse.json(await writeRemoteWorkspaceFile(connection, parsed.data.file, parsed.data.overwrite, workspaceRoot));
    return NextResponse.json(
      await writeServerWorkspaceFile(parsed.data.file, parsed.data.overwrite, workspaceRoot),
    );
  } catch (error) {
    const message = error instanceof Error ? error.message : "File could not be saved.";
    const status = /relative|inside the configured root/i.test(message)
      ? 400
      : /exists|changed|disappeared|appeared/i.test(message)
        ? 409
        : 500;
    if (status === 409 && parsed.data.action === "write-bundle") {
      try {
        const connection = parsed.data.connectionId?.startsWith("ssh-")
          ? await getServerConnection(await getServerResourceId(), parsed.data.connectionId)
          : null;
        const paths = parsed.data.changes.map((change) => change.file.path);
        const snapshots = connection
          ? await readRemoteWorkspaceFileSnapshots(connection, paths, parsed.data.workspaceRoot)
          : await readServerWorkspaceFileSnapshots(paths, parsed.data.workspaceRoot);
        const currentByPath = new Map(snapshots.map((snapshot) => [snapshot.path, snapshot]));
        return NextResponse.json({
          error: message,
          code: "stale-base",
          conflicts: parsed.data.changes.map((change) => {
            const current = currentByPath.get(change.file.path);
            return {
              path: change.file.path,
              exists: current?.exists ?? false,
              language: change.file.language,
              currentContent: current?.currentContent ?? "",
            };
          }),
        }, { status });
      } catch {
        // Preserve the original conflict when the recovery snapshot cannot load.
      }
    }
    return NextResponse.json({ error: message }, { status });
  }
}
