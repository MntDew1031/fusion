import "server-only";

import { createHash } from "node:crypto";
import { z } from "zod";
import {
  effectiveMemoryWriteFolder,
  hasMemoryWorkspacePurgeReceipt,
  listMemoryDirectories,
  listMemoryDocuments,
  listMemoryVaultConfigs,
  listMemoryWorkspaceKeys,
  MemoryVaultConflictError,
  readMemoryVaultConfig,
  readMemoryDocument,
  memoryVaultStateToken,
  purgeMemoryWorkspaces,
  verifyMemoryWorkspaceInventory,
  withMemoryVaultOwner,
  updateMemoryVaultConfig,
} from "@/lib/memory-vault";
import {
  memoryVaultPathLabel,
  memoryServerSelectionSchema,
  memoryVaultWriteFolderPathSchema,
  memoryWorkspaceKeySchema,
  memoryWorkspaceLabelSchema,
  memoryWorkspaceServerGroup as serverGroupKey,
  pathBelongsToMemoryServer,
  type MemoryVaultFileSummary,
  type MemoryWorkspaceSummary,
} from "@/lib/memory-vault-types";
import {
  deleteServerConnection,
  listServerConnections,
  serverConnectionFailureReason,
  UnreadableServerConnectionStoreError,
  type ServerConnectionSummary,
} from "@/lib/server-connections";
import { mountedWorkspaceLabel } from "@/lib/server-workspace";
import type { ConnectedServersPayload, ConnectedServerSummary } from "@/lib/connected-servers-types";
import { MAX_MEMORY_EXPORT_BYTES, portableMemoryVaultSchema } from "@/lib/memory-vault-portability";

const browserKey = "browser-browser";
const mountedKey = "server-mounted";
const localKey = "location/local";
const uuidPattern = /[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}/i;
const forbiddenLabel = /(?:workspaces\/|[\u0000-\u001f\u007f])/i;
const serverTarget = {
  id: z.string().regex(/^[a-f0-9]{64}$/),
};
export const connectedServerMutationSchema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("select"), id: memoryServerSelectionSchema }),
  z.object({ ...serverTarget, action: z.literal("rename"), label: memoryWorkspaceLabelSchema }),
  z.object({ ...serverTarget, action: z.enum(["archive", "restore", "disconnect", "default"]) }),
  z.object({ ...serverTarget, action: z.literal("delete"), confirmation: z.literal("DELETE"), expectedState: z.string().regex(/^[a-f0-9]{64}$/) }),
  z.object({ ...serverTarget, action: z.literal("export") }),
]);

function workspaceId(ownerId: string, key: string) {
  return createHash("sha256").update(JSON.stringify([ownerId, key])).digest("hex");
}

export function opaqueServerIdForWorkspace(ownerId: string, key: string) {
  return workspaceId(ownerId, serverGroupKey(key));
}

export function opaqueMemoryWorkspaceKey(ownerId: string, key: string) {
  const root = serverGroupKey(key);
  return workspaceId(ownerId, key === root || key === mountedKey ? root : key);
}

function isMountedKey(key: string) {
  return key === mountedKey || key.startsWith(`${mountedKey}-`);
}

function connectionKey(connection: ServerConnectionSummary) {
  return `server-${connection.id}`;
}

function labelOrFallback(label: string | undefined, fallback: string) {
  const parsed = memoryWorkspaceLabelSchema.safeParse(label);
  return parsed.success ? parsed.data : fallback;
}

function sshWorkspaceRoot(key: string) {
  return /^server-ssh-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}(?=$|-)/i.exec(key)?.[0];
}

type CatalogWorkspace = MemoryWorkspaceSummary & {
  displayLabel: string;
  archived: boolean;
  connection?: ServerConnectionSummary;
};

export async function workspaceCatalog(ownerId: string, inventory: MemoryVaultFileSummary[], includeMounted = false) {
  const [saved, configs, directories] = await Promise.all([
    listServerConnections(ownerId)
      .then((connections) => ({ connections, connectionsUnavailable: false }))
      .catch((error: unknown) => {
        if (error instanceof UnreadableServerConnectionStoreError) return { connections: [], connectionsUnavailable: true };
        throw error;
      }),
    listMemoryVaultConfigs(ownerId),
    listMemoryWorkspaceKeys(ownerId),
  ]);
  const presentation = new Map(configs.flatMap(({ workspaceKey, config }) =>
    config.workspacePresentation ? [[workspaceKey, config.workspacePresentation] as const] : [],
  ));
  const counts = new Map<string, number>();
  let localMemoryCount = 0;
  for (const { path } of inventory) {
    const key = /^workspaces\/([^/]+)\//.exec(path)?.[1];
    if (key) counts.set(key, (counts.get(key) ?? 0) + 1);
    if (!key || key === browserKey || isMountedKey(key)) localMemoryCount++;
  }
  const keys = new Set([
    browserKey,
    ...(includeMounted || process.env.FUSION_WORKSPACE_ROOT ? [mountedKey] : []),
    ...saved.connections.map(connectionKey),
    ...directories,
    ...counts.keys(),
    ...presentation.keys(),
  ]);
  const entries: CatalogWorkspace[] = [];
  const labels = new Map<string, number>([["this server", 1]]);
  const connections = new Map(saved.connections.map((connection) => [connectionKey(connection), connection]));
  const mountedLabel = process.env.FUSION_WORKSPACE_ROOT
    ? mountedWorkspaceLabel(process.env.FUSION_WORKSPACE_ROOT, ".")
    : "Server workspace";
  for (const key of keys) {
    if (!memoryWorkspaceKeySchema.safeParse(key).success) continue;
    const root = sshWorkspaceRoot(key) ?? key;
    const connection = connections.get(root);
    const kind = key === browserKey ? "browser" : isMountedKey(key) ? "mounted" : connection ? "ssh" : "archived";
    const metadata = presentation.get(key);
    const displayLabel = labelOrFallback(metadata?.label ?? presentation.get(root)?.label ?? connection?.label,
      kind === "browser" ? "Browser workspace" : kind === "mounted" ? mountedLabel : kind === "ssh" ? "SSH server" : "Disconnected server");
    const archived = metadata?.archived ?? (connection ? presentation.get(root)?.archived ?? false : kind === "archived");
    if (connection && key === root && !archived) {
      labels.set(displayLabel.toLowerCase(), (labels.get(displayLabel.toLowerCase()) ?? 0) + 1);
    }
    entries.push({ key, displayLabel, label: displayLabel, kind, connected: kind !== "archived" && !archived, archived, connection, memoryCount: counts.get(key) ?? 0 });
  }
  for (const workspace of entries) {
    if (workspace.kind === "archived" || workspace.archived) {
      workspace.label = `${workspace.displayLabel} (disconnected)`;
    } else if (workspace.connection && workspace.key === connectionKey(workspace.connection)
      && (labels.get(workspace.displayLabel.toLowerCase()) ?? 0) > 1) {
      workspace.label = `${workspace.displayLabel} · ${workspaceId(ownerId, workspace.key).slice(0, 8)}`;
    }
  }
  const workspaces = entries.map(({ key, label, kind, connected, archived, memoryCount }): MemoryWorkspaceSummary => ({ key, label, kind, connected, archived, memoryCount }));
  return { workspaces, entries, configuredKeys: configs.map(({ workspaceKey }) => workspaceKey), localMemoryCount, connectionsUnavailable: saved.connectionsUnavailable };
}

type Catalog = Awaited<ReturnType<typeof workspaceCatalog>>;
type ActiveServer = { workspaceKey: string; id: string; label: string };
type ServerDescription = { id: string; label: string; disconnected: boolean };

function chatServerCatalog(ownerId: string, catalog: Catalog, storedSelection: string | undefined) {
  const local: ActiveServer = { workspaceKey: mountedKey, id: workspaceId(ownerId, localKey), label: "This server" };
  const activeById = new Map([[local.id, local]]);
  const entries = new Map(catalog.entries.map((entry) => [entry.key, entry]));
  for (const entry of catalog.entries) {
    if (!entry.connection || entry.archived || entry.key !== connectionKey(entry.connection)) continue;
    const id = workspaceId(ownerId, entry.key);
    activeById.set(id, { workspaceKey: entry.key, id, label: entry.label });
  }
  const selectedId = storedSelection && (storedSelection === "all" || activeById.has(storedSelection)) ? storedSelection : local.id;
  const describeWorkspace = (key: string): ServerDescription => {
    const root = serverGroupKey(key);
    const id = workspaceId(ownerId, root);
    const active = activeById.get(id);
    const entry = entries.get(root) ?? entries.get(key);
    return {
      id,
      label: active?.label ?? `${entry?.displayLabel ?? "Server"} (disconnected)`,
      disconnected: !active,
    };
  };
  return { local, activeById, selectedId, describeWorkspace };
}

export async function readChatServerCatalog(ownerId: string) {
  const [catalog, config] = await Promise.all([workspaceCatalog(ownerId, []), readMemoryVaultConfig(ownerId, mountedKey)]);
  return chatServerCatalog(ownerId, catalog, config.serverSelection);
}

export async function activeServerForId(ownerId: string, id: string) {
  const { local, activeById } = await readChatServerCatalog(ownerId);
  return id === "all" ? local : activeById.get(id) ?? null;
}

export async function serverIdForWorkspace(ownerId: string, key: string) {
  return (await readChatServerCatalog(ownerId)).describeWorkspace(key);
}

export async function readServerSelection(ownerId: string) {
  return (await readChatServerCatalog(ownerId)).selectedId;
}

export async function readServerMemoryScope(ownerId: string, selection: string, inventory: MemoryVaultFileSummary[] = []) {
  const catalog = await workspaceCatalog(ownerId, inventory, true);
  const { local, activeById, describeWorkspace } = chatServerCatalog(ownerId, catalog, selection);
  const active = selection === "all" ? local : activeById.get(selection);
  if (!active) throw new ConnectedServerUnavailableError();
  const publicByKey = new Map<string, string>();
  const privateByKey = new Map<string, string>();
  const workspaces = catalog.entries.flatMap((entry): MemoryWorkspaceSummary[] => {
    const server = describeWorkspace(entry.key);
    if (selection !== "all" && server.id !== selection) return [];
    const root = serverGroupKey(entry.key);
    const primary = entry.key === root || entry.key === mountedKey;
    const key = opaqueMemoryWorkspaceKey(ownerId, entry.key);
    const branchLabel = !primary ? entry.kind === "browser" ? "Browser workspace" : `Workspace · ${key.slice(0, 8)}` : undefined;
    publicByKey.set(entry.key, key);
    privateByKey.set(key, entry.key);
    return [{
      key,
      label: branchLabel ? `${server.label} / ${branchLabel}` : server.label,
      kind: entry.kind,
      connected: !server.disconnected,
      archived: server.disconnected,
      memoryCount: entry.memoryCount,
      serverId: server.id,
      serverLabel: server.label,
      branchLabel,
    }];
  });
  const remapPath = (path: string, keys: ReadonlyMap<string, string>) => {
    if (path === "shared" || path.startsWith("shared/")) return path;
    const match = /^workspaces\/([^/]+)(.*)$/.exec(path);
    const key = match && keys.get(match[1]);
    return key ? `workspaces/${key}${match[2]}` : undefined;
  };
  return {
    all: selection === "all",
    workspaceKey: active.workspaceKey,
    workspaceId: active.id,
    workspaces,
    toPublicPath: (path: string) => remapPath(path, publicByKey),
    toPrivatePath: (path: string) => remapPath(path, privateByKey),
  };
}

function serverRows(ownerId: string, catalog: Catalog, local: { host: string; chatCount?: number; chatCounts?: ReadonlyMap<string, number> }) {
  const entries = new Map<string, CatalogWorkspace>();
  for (const entry of catalog.entries) {
    if (entry.kind !== "archived" && entry.kind !== "ssh") continue;
    const root = serverGroupKey(entry.key);
    if (!entries.has(root) || entry.key === root) entries.set(root, entry);
  }
  const localSummary: ConnectedServerSummary = {
    id: workspaceId(ownerId, localKey),
    kind: "local",
    label: local.host,
    archived: false,
    canDisconnect: false,
    memoryCount: catalog.localMemoryCount,
    ...(local.chatCounts ? { chatCount: local.chatCounts.get(workspaceId(ownerId, localKey)) ?? 0 }
      : local.chatCount !== undefined && { chatCount: local.chatCount }),
  };
  const servers: ConnectedServerSummary[] = [...entries].map(([root, { connection, label, displayLabel, archived }]) => {
    const check = connection?.lastCheck;
    const host = connection && /^[a-zA-Z0-9._\\-]+$/.test(connection.username) && /^[a-zA-Z0-9._:-]+$/.test(connection.host)
      && !uuidPattern.test(connection.username) && !uuidPattern.test(connection.host)
      ? `${connection.username}@${connection.host}`
      : undefined;
    return {
      id: workspaceId(ownerId, root),
      kind: connection ? "ssh" : "archived",
      label,
      ...(label !== displayLabel && { renameLabel: displayLabel }),
      ...(local.chatCounts && { chatCount: local.chatCounts.get(workspaceId(ownerId, root)) ?? 0 }),
      archived,
      canDisconnect: Boolean(connection),
      memoryCount: catalog.entries.filter((workspace) => serverGroupKey(workspace.key) === root).reduce((total, workspace) => total + workspace.memoryCount, 0),
      ...(connection && {
        host,
        status: check === "connected" ? "connected" : check ? "unavailable" : "unknown",
        statusReason: check === "connected" ? undefined : check ? serverConnectionFailureReason(check) : "Connection has not been checked.",
      }),
    };
  });
  return [localSummary, ...servers.sort((a, b) => Number(a.kind === "archived") - Number(b.kind === "archived") || a.label.localeCompare(b.label))];
}

function defaultFolderTargets(ownerId: string, workspaceKey: string, catalog: Awaited<ReturnType<typeof workspaceCatalog>>, directories: string[]) {
  const localFolder = `workspaces/${isMountedKey(workspaceKey) ? workspaceKey : browserKey}`;
  const roots = catalog.entries.filter(({ kind, key, connection }) =>
    kind === "archived" || (connection && key === connectionKey(connection)),
  );
  const targets = new Map<string, string>([
    [workspaceId(ownerId, localKey), localFolder],
    ...roots.map(({ key }) => [workspaceId(ownerId, key), `workspaces/${key}`] as const),
  ]);
  const represented = new Set(targets.values());
  const otherFolders = new Set(["shared", "handoffs", ...catalog.workspaces.map(({ key }) => `workspaces/${key}`), ...directories]);
  const options = [];
  for (const path of otherFolders) {
    if (represented.has(path) || !memoryVaultWriteFolderPathSchema.safeParse(path).success) continue;
    const id = workspaceId(ownerId, `folder/${path}`);
    const label = memoryVaultPathLabel(path, catalog.workspaces);
    targets.set(id, path);
    options.push({ id, label: uuidPattern.test(label) || forbiddenLabel.test(label) ? `Custom memory folder · ${id.slice(0, 8)}` : label });
  }
  return { targets, options: options.sort((a, b) => a.label.localeCompare(b.label)) };
}

export async function readConnectedServers(ownerId: string, workspaceKey: string, local: { host: string; chatCount?: number; chatCounts?: ReadonlyMap<string, number>; notAssignedChatCount?: number; canAddServer: boolean }, serverSelection?: string): Promise<ConnectedServersPayload> {
  return withMemoryVaultOwner(ownerId, () => connectedServersSnapshot(ownerId, workspaceKey, local, serverSelection));
}

async function connectedServersSnapshot(ownerId: string, workspaceKey: string, local: { host: string; chatCount?: number; chatCounts?: ReadonlyMap<string, number>; notAssignedChatCount?: number; canAddServer: boolean }, serverSelection?: string): Promise<ConnectedServersPayload> {
  const [catalog, selectionConfig, directories] = await Promise.all([
    listMemoryDocuments(ownerId).then((inventory) => workspaceCatalog(ownerId, inventory, serverSelection !== undefined)),
    readMemoryVaultConfig(ownerId, mountedKey),
    listMemoryDirectories(ownerId),
  ]);
  const servers = chatServerCatalog(ownerId, catalog, selectionConfig.serverSelection);
  const contextKey = serverSelection === undefined ? workspaceKey
    : (servers.activeById.get(serverSelection) ?? servers.local).workspaceKey;
  const config = contextKey === mountedKey ? selectionConfig : await readMemoryVaultConfig(ownerId, contextKey);
  const savedFolder = effectiveMemoryWriteFolder(contextKey, config);
  const defaultFolder = serverSelection !== undefined && !pathBelongsToMemoryServer(savedFolder, contextKey)
    ? `workspaces/${contextKey}` : savedFolder;
  const { targets, options } = defaultFolderTargets(ownerId, contextKey, catalog, directories);
  const defaultId = [...targets].find(([, path]) => path === defaultFolder)?.[0];
  const defaultLabel = memoryVaultPathLabel(defaultFolder, catalog.workspaces);
  const rows = serverRows(ownerId, catalog, local);
  const deletable = rows.filter((row) => deletableWorkspaces(ownerId, catalog, row.id, workspaceKey, serverSelection)?.length);
  if (deletable.length) {
    const deleteState = await memoryVaultStateToken(ownerId);
    for (const row of deletable) row.deleteState = deleteState;
  }
  return {
    servers: rows,
    selection: servers.selectedId,
    notAssignedChatCount: local.notAssignedChatCount,
    defaultWorkspaceId: defaultId ?? null,
    defaultWorkspaceLabel: uuidPattern.test(defaultLabel) || forbiddenLabel.test(defaultLabel) ? "Custom memory folder" : defaultLabel,
    defaultFolderOptions: serverSelection === undefined ? options
      : options.filter(({ id }) => pathBelongsToMemoryServer(targets.get(id) ?? "", contextKey)),
    canAddServer: local.canAddServer,
    connectionsUnavailable: catalog.connectionsUnavailable,
  };
}

type ConnectedServerMutation = z.infer<typeof connectedServerMutationSchema>;
export class ConnectedServerUnavailableError extends Error {}
export class ConnectedServerChangedError extends Error {
  constructor() { super("The workspace changed after review."); }
}

function deletableWorkspaces(ownerId: string, catalog: Catalog, id: string, workspaceKey: string, serverSelection?: string) {
  const matchesGroup = (key: string) => workspaceId(ownerId, serverGroupKey(key)) === id;
  if (catalog.connectionsUnavailable || serverSelection === id || matchesGroup(workspaceKey)) return;
  const matching = catalog.entries.filter(({ key }) => matchesGroup(key));
  const configured = catalog.configuredKeys.filter(matchesGroup);
  if (!matching.length) return configured.length ? undefined : [];
  if (matching.every(({ key, kind, archived, connection }) => kind === "archived" && archived && !connection
    && !/^browser-browser$|^server-mounted(?:-|$)/i.test(key))) return [...new Set([...matching.map(({ key }) => key), ...configured])];
}

export async function exportConnectedServerNotes(ownerId: string, id: string) {
  return withMemoryVaultOwner(ownerId, async () => {
    const inventory = await listMemoryDocuments(ownerId);
    const catalog = await workspaceCatalog(ownerId, inventory);
    const keys = new Set(deletableWorkspaces(ownerId, catalog, id, browserKey));
    if (!keys.size) throw new ConnectedServerUnavailableError();
    await verifyMemoryWorkspaceInventory(ownerId, [...keys], inventory);
    const documents = [];
    let bytes = 0;
    for (const summary of inventory) {
      const key = /^workspaces\/([^/]+)\//.exec(summary.path)?.[1];
      if (!key || !keys.has(key)) continue;
      const document = await readMemoryDocument(ownerId, summary.path);
      bytes += document.size;
      if (bytes > MAX_MEMORY_EXPORT_BYTES) throw new Error("Workspace export exceeds the portable export limit.");
      documents.push({ ...document, path: document.path.replace(`workspaces/${key}/`, `workspaces/${opaqueMemoryWorkspaceKey(ownerId, key)}/`) });
    }
    return portableMemoryVaultSchema.parse({ kind: "fusion.memory-vault", version: 1, exportedAt: new Date().toISOString(),
      directories: [], documents, workspaceConfigs: [], stats: { directories: 0, documents: documents.length, revisions: 0, bytes } });
  });
}

export async function mutateConnectedServers(ownerId: string, workspaceKey: string, mutation: ConnectedServerMutation, serverSelection?: string) {
  if (mutation.action !== "disconnect") return withMemoryVaultOwner(ownerId, () => mutateConnectedServersLocked(ownerId, workspaceKey, mutation, serverSelection));
  return mutateConnectedServersLocked(ownerId, workspaceKey, mutation, serverSelection);
}

async function mutateConnectedServersLocked(ownerId: string, workspaceKey: string, mutation: ConnectedServerMutation, serverSelection?: string) {
  if (mutation.action === "export") throw new ConnectedServerUnavailableError();
  if (mutation.action === "select") {
    if (!await activeServerForId(ownerId, mutation.id)) throw new ConnectedServerUnavailableError();
    await updateMemoryVaultConfig(ownerId, mountedKey, (current) => ({ ...current, serverSelection: mutation.id }));
    return;
  }
  const catalog = await workspaceCatalog(ownerId, await listMemoryDocuments(ownerId), serverSelection !== undefined);
  if (mutation.action === "delete") {
    const keys = deletableWorkspaces(ownerId, catalog, mutation.id, workspaceKey, serverSelection);
    const receipt = createHash("sha256")
      .update(JSON.stringify([ownerId, mutation.id, mutation.expectedState, workspaceKey, serverSelection])).digest("hex");
    if (!keys?.length) {
      if (keys && mutation.confirmation === "DELETE" && await hasMemoryWorkspacePurgeReceipt(ownerId, receipt)) return;
      throw new ConnectedServerUnavailableError();
    }
    if (mutation.confirmation !== "DELETE") throw new ConnectedServerChangedError();
    try {
      await purgeMemoryWorkspaces(ownerId, keys, { receipt, expectedState: mutation.expectedState });
    } catch (error) {
      if (error instanceof MemoryVaultConflictError) throw new ConnectedServerChangedError();
      throw error;
    }
    return;
  }
  if (mutation.action === "default") {
    const selected = serverSelection === undefined ? null : await activeServerForId(ownerId, serverSelection);
    if (serverSelection !== undefined && (!selected || serverSelection === "all")) throw new ConnectedServerUnavailableError();
    const contextKey = selected?.workspaceKey ?? workspaceKey;
    const { targets } = defaultFolderTargets(ownerId, contextKey, catalog, await listMemoryDirectories(ownerId));
    const folder = targets.get(mutation.id);
    if (!folder || selected && !pathBelongsToMemoryServer(folder, contextKey)) {
      throw new ConnectedServerUnavailableError();
    }
    await updateMemoryVaultConfig(ownerId, contextKey, (current) => ({ ...current, defaultWriteFolder: folder }));
    return;
  }
  const matching = catalog.entries.filter(({ key, kind }) =>
    (kind === "archived" || kind === "ssh") && workspaceId(ownerId, serverGroupKey(key)) === mutation.id,
  );
  const target = matching.find(({ key }) => key === serverGroupKey(key)) ?? matching[0];
  if (!target) throw new ConnectedServerUnavailableError();
  if (mutation.action === "disconnect") {
    if (!target.connection) throw new ConnectedServerUnavailableError();
    await deleteServerConnection(ownerId, target.connection.id);
    return;
  }
  await updateMemoryVaultConfig(ownerId, target.key, (current) => {
    const presentation = current.workspacePresentation;
    const label = mutation.action === "rename" ? mutation.label : presentation?.label ?? target.displayLabel;
    const archived = mutation.action === "archive" ? true
      : mutation.action === "restore" ? (target.connection ? undefined : false)
      : presentation?.archived;
    return { ...current, workspacePresentation: { label, archived } };
  });
}
