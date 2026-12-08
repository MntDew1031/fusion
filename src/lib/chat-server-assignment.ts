import "server-only";
import { chatSyncDeleted } from "./chat-sync-store";

import { randomBytes } from "node:crypto";
import type { MastraMemory, StorageThreadType } from "@mastra/core/memory";
import { z } from "zod";
import { readRecordedChatWorkspaces } from "@/lib/artifact-citations";
import type { ChatServerPresentation } from "@/lib/chat-threads";
import { opaqueServerIdForWorkspace, readChatServerCatalog } from "@/lib/connected-servers";
import { memoryWorkspaceKey, memoryWorkspaceKeySchema } from "@/lib/memory-vault-types";
import { workspaceRootSchema } from "@/lib/workspace-root";

type ChatServerCatalog = Awaited<ReturnType<typeof readChatServerCatalog>>;
type WorkspaceEvidence = ReadonlyMap<string, string | null>;
type ChatServerRequest = {
  serverId?: string;
  confirmServerAssignment?: boolean;
  workspaceMode?: "browser" | "server";
  workspaceConnectionId?: string;
  workspaceRoot?: string;
};

export const chatServerRequestFields = {
  serverId: z.string().regex(/^(?:all|[a-f0-9]{64})$/).optional(),
  confirmServerAssignment: z.boolean().optional(),
  workspaceMode: z.enum(["browser", "server"]).optional(),
  workspaceConnectionId: z.string().trim().min(1).max(80).optional(),
  workspaceRoot: workspaceRootSchema.optional(),
};

const sshWorkspace = /^server-(ssh-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})(?:-|$)/i;
const storedServerSchema = z.object({
  workspaceKey: memoryWorkspaceKeySchema,
  workspaceRoot: workspaceRootSchema.optional(),
  backfilled: z.boolean().optional(),
  notices: z.array(z.object({ id: z.string().regex(/^[a-f0-9]{32}$/), workspaceKey: memoryWorkspaceKeySchema })).max(100).optional(),
});
type StoredChatServer = z.infer<typeof storedServerSchema>;
type ChatServerErrorCode = "thread_owner_mismatch" | "server_mismatch" | "server_unavailable" | "server_assignment_required"
  | "approval_stale" | "approval_server_changed" | "approval_unavailable";

type ChatServerScope = {
  workspaceKey: string;
  workspaceRoot: string;
  workspaceMode: "server" | "browser";
  workspaceConnectionId?: string;
  canUseCodeWorkspace: boolean;
};

export class ChatServerError extends Error {
  readonly code: ChatServerErrorCode;
  readonly status: number;
  readonly server?: { id: string; label: string };

  constructor(
    code: ChatServerErrorCode,
    message: string,
    status = 409,
    server?: { id: string; label: string },
  ) {
    super(message);
    this.code = code;
    this.status = status;
    this.server = server;
  }
}

const processState = globalThis as typeof globalThis & { fusionChatThreadWrites?: Map<string, Promise<void>> };
const threadWrites = processState.fusionChatThreadWrites ??= new Map<string, Promise<void>>();

export async function withChatThreadWrite<T>(threadId: string, operation: () => Promise<T>): Promise<T> {
  const current = (threadWrites.get(threadId) ?? Promise.resolve()).then(operation);
  const tail = current.then(() => {}, () => {});
  threadWrites.set(threadId, tail);
  try {
    return await current;
  } finally {
    if (threadWrites.get(threadId) === tail) threadWrites.delete(threadId);
  }
}

export function readThreadServer(metadata?: Record<string, unknown>) {
  return storedServerSchema.safeParse(metadata?.fusionChatServer).data;
}

export function withChatServerMetadata(metadata: Record<string, unknown> | undefined, server: StoredChatServer) {
  return { ...metadata, fusionChatServer: server };
}

function evidenceServer(key: string | null | undefined) {
  return typeof key === "string" && memoryWorkspaceKeySchema.safeParse(key).success
    && (key === "browser-browser" || /^server-mounted(?:-|$)/.test(key) || sshWorkspace.test(key))
    ? { workspaceKey: key, backfilled: true }
    : undefined;
}

function requestedServer(catalog: ChatServerCatalog, id: string) {
  const server = id === "all" ? catalog.local : catalog.activeById.get(id);
  if (!server) throw new ChatServerError("server_unavailable", "That server is unavailable. Choose a connected server.");
  return server;
}

function mismatchedServer() {
  return new ChatServerError("server_mismatch", "This chat belongs to another server. Use Move to server to change it.");
}

function legacyWorkspace(input: ChatServerRequest, catalog: ChatServerCatalog, codeWorkspaceEnabled: boolean) {
  const mode = input.workspaceMode ?? "browser";
  const connectionId = input.workspaceConnectionId;
  const root = input.workspaceRoot ?? ".";
  if (!codeWorkspaceEnabled) {
    if (mode === "server" || (connectionId && connectionId !== "mounted") || root !== ".") throw mismatchedServer();
    return undefined;
  }
  if (input.workspaceMode === undefined && !connectionId && input.workspaceRoot === undefined) return undefined;
  if (mode === "browser" && ((connectionId && connectionId !== "mounted") || root !== ".")) throw mismatchedServer();
  if (mode === "server" && connectionId && connectionId !== "mounted"
    && ![...catalog.activeById.values()].some((server) => server.workspaceKey === `server-${connectionId}`)) {
    throw new ChatServerError("server_unavailable", "That workspace server is not connected to this account.");
  }
  return { workspaceKey: memoryWorkspaceKey(mode, connectionId, root), workspaceRoot: root };
}

export async function authorizeChatServer(memory: MastraMemory, options: {
  ownerId: string;
  threadId: string;
  request: ChatServerRequest;
  codeWorkspaceEnabled: boolean;
  admit?: (scope: ChatServerScope) => Promise<void>;
  catalog?: () => Promise<ChatServerCatalog>;
  evidence?: () => Promise<WorkspaceEvidence>;
}) {
  const { ownerId, threadId, request, codeWorkspaceEnabled } = options;
  return withChatThreadWrite(threadId, async () => {
    const thread = await memory.getThreadById({ threadId });
    if (thread && (thread.resourceId !== ownerId || chatSyncDeleted(thread.metadata))) {
      throw new ChatServerError("thread_owner_mismatch", "This chat belongs to a different Fusion identity. Start a new chat to continue safely.");
    }
    const catalog = await (options.catalog?.() ?? readChatServerCatalog(ownerId));
    const legacy = legacyWorkspace(request, catalog, codeWorkspaceEnabled);
    const stored = readThreadServer(thread?.metadata);
    const evidenced = !stored && thread ? evidenceServer((await (options.evidence?.() ?? readRecordedChatWorkspaces(ownerId))).get(threadId)) : undefined;
    let assignment: StoredChatServer | undefined = stored ?? evidenced;
    if (assignment) {
      if (!codeWorkspaceEnabled && request.workspaceConnectionId === "mounted"
        && catalog.describeWorkspace(assignment.workspaceKey).id !== catalog.local.id) throw mismatchedServer();
      if (request.serverId !== undefined
        && (request.serverId === "all" ? catalog.local.id : request.serverId) !== catalog.describeWorkspace(assignment.workspaceKey).id) throw mismatchedServer();
      if (legacy && (legacy.workspaceKey !== assignment.workspaceKey
        || (assignment.workspaceRoot !== undefined && legacy.workspaceRoot !== assignment.workspaceRoot))) throw mismatchedServer();
    } else {
      const selected = requestedServer(catalog, request.serverId ?? catalog.selectedId);
      if (thread && !request.confirmServerAssignment) {
        const confirmTarget = legacy ? catalog.describeWorkspace(legacy.workspaceKey) : selected;
        throw new ChatServerError("server_assignment_required", "Choose a server for this unassigned chat before sending a message.", 409,
          { id: confirmTarget.id, label: confirmTarget.label });
      }
      if (legacy && request.serverId !== undefined && catalog.describeWorkspace(legacy.workspaceKey).id !== selected.id) throw mismatchedServer();
      assignment = legacy ?? { workspaceKey: selected.workspaceKey };
    }
    const { workspaceKey, workspaceRoot = legacy?.workspaceRoot ?? "." } = assignment;
    const canUseCodeWorkspace = codeWorkspaceEnabled && !catalog.describeWorkspace(workspaceKey).disconnected;
    const scope: ChatServerScope = {
      workspaceKey,
      workspaceRoot,
      workspaceMode: canUseCodeWorkspace && workspaceKey.startsWith("server-") ? "server" : "browser",
      workspaceConnectionId: canUseCodeWorkspace ? sshWorkspace.exec(workspaceKey)?.[1] : undefined,
      canUseCodeWorkspace,
    };
    await options.admit?.(scope);
    if (!stored) {
      const metadata = withChatServerMetadata(thread?.metadata, assignment);
      if (thread) await memory.saveThread({ thread: { ...thread, metadata } });
      else await memory.createThread({ threadId, resourceId: ownerId, metadata });
    }
    return scope;
  });
}

export function chatServerPresentation(thread: StorageThreadType | null | undefined, catalog: ChatServerCatalog): ChatServerPresentation {
  const server = readThreadServer(thread?.metadata);
  const target = server ? catalog.describeWorkspace(server.workspaceKey) : null;
  return {
    serverId: target?.id ?? null,
    serverLabel: target?.label ?? null,
    serverDisconnected: target?.disconnected ?? false,
    serverNotices: server?.notices?.map(({ id, workspaceKey }) => ({ id, label: catalog.describeWorkspace(workspaceKey).label })) ?? [],
  };
}

export async function moveChatServer(memory: MastraMemory, ownerId: string, threadId: string, targetId: string, catalog: ChatServerCatalog) {
  return withChatThreadWrite(threadId, async () => {
    const thread = await memory.getThreadById({ threadId });
    if (!thread || thread.resourceId !== ownerId || chatSyncDeleted(thread.metadata)) throw new ChatServerError("thread_owner_mismatch", "Chat not found.", 404);
    const target = catalog.activeById.get(targetId);
    if (!target) throw new ChatServerError("server_unavailable", "This chat can only move to a connected server.");
    const old = readThreadServer(thread.metadata);
    if (old && catalog.describeWorkspace(old.workspaceKey).id === target.id) return thread;
    const notices = [...(old?.notices ?? []), { id: randomBytes(16).toString("hex"), workspaceKey: target.workspaceKey }].slice(-100);
    const metadata = withChatServerMetadata(thread.metadata, { workspaceKey: target.workspaceKey, backfilled: old?.backfilled, notices });
    return memory.updateThread({ id: threadId, metadata });
  });
}

export async function backfillChatServer(memory: MastraMemory, ownerId: string, thread: StorageThreadType, evidence: WorkspaceEvidence) {
  if (thread.resourceId !== ownerId || chatSyncDeleted(thread.metadata)) return null;
  if (readThreadServer(thread.metadata)) return thread;
  const assignment = evidenceServer(evidence.get(thread.id));
  if (!assignment) return thread;
  return withChatThreadWrite(thread.id, async () => {
    const current = await memory.getThreadById({ threadId: thread.id });
    if (!current || current.resourceId !== ownerId || chatSyncDeleted(current.metadata)) return null;
    if (readThreadServer(current.metadata)) return current;
    return memory.saveThread({ thread: { ...current, metadata: withChatServerMetadata(current.metadata, assignment) } });
  });
}

export async function readChatServerCounts(ownerId: string, catalog: ChatServerCatalog) {
  const { mastra } = await import("@/mastra");
  const memory = await mastra.getAgentById("coding-agent").getMemory();
  const byServerId = new Map<string, number>();
  let notAssigned = 0;
  let backfilled = 0;
  if (!memory) return { byServerId, notAssigned, backfilled };
  const evidence = await readRecordedChatWorkspaces(ownerId);
  for (let page = 0; ; page++) {
    const result = await memory.listThreads({
      filter: { resourceId: ownerId },
      page,
      perPage: 100,
      orderBy: { field: "createdAt", direction: "ASC" },
    });
    for (const thread of result.threads) {
      if (thread.resourceId !== ownerId) continue;
      const latest = await backfillChatServer(memory, ownerId, thread, evidence);
      if (!latest) continue;
      const assignment = readThreadServer(latest.metadata);
      if (!assignment) { notAssigned++; continue; }
      const { id } = catalog.describeWorkspace(assignment.workspaceKey);
      byServerId.set(id, (byServerId.get(id) ?? 0) + 1);
      if (assignment.backfilled) backfilled++;
    }
    if (!result.hasMore) return { byServerId, notAssigned, backfilled };
  }
}

export async function resolveBrowserChatWorkspace(ownerId: string, threadId: string, requestedId: string, fixture?: {
  memory: MastraMemory;
  catalog: () => Promise<ChatServerCatalog>;
  evidence: () => Promise<WorkspaceEvidence>;
}) {
  try {
    const memory = fixture?.memory ?? await (await import("@/mastra")).mastra.getAgentById("coding-agent").getMemory();
    if (!memory) throw new Error("Chat memory unavailable");
    const thread = await memory.getThreadById({ threadId });
    if (thread && (thread.resourceId !== ownerId || chatSyncDeleted(thread.metadata))) throw new ChatServerError("thread_owner_mismatch", "Chat not found.", 404);
    let stored = readThreadServer(thread?.metadata);
    if (thread && !stored) {
      const evidence = await (fixture?.evidence() ?? readRecordedChatWorkspaces(ownerId));
      const latest = await backfillChatServer(memory, ownerId, thread, evidence);
      if (!latest) throw new ChatServerError("thread_owner_mismatch", "Chat not found.", 404);
      stored = readThreadServer(latest.metadata);
    }
    const requestTarget = requestedId === "browser-browser" ? undefined : requestedId;
    if (stored) {
      if (requestTarget && (requestTarget === "all" ? opaqueServerIdForWorkspace(ownerId, "server-mounted") : requestTarget)
        !== opaqueServerIdForWorkspace(ownerId, stored.workspaceKey)) throw mismatchedServer();
      return stored.workspaceKey;
    }
    const catalog = await (fixture?.catalog() ?? readChatServerCatalog(ownerId));
    return requestedServer(catalog, requestTarget ?? catalog.selectedId).workspaceKey;
  } catch (error) {
    if (error instanceof ChatServerError) throw error;
    throw new ChatServerError("server_unavailable", "Fusion could not verify this chat's browser workspace. Try again.", 503);
  }
}
