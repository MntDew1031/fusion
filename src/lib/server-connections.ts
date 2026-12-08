import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";
import { updateMemoryVaultConfig } from "@/lib/memory-vault";
import { memoryWorkspaceKey, memoryWorkspaceLabelSchema } from "@/lib/memory-vault-types";
import type { SshConnectionErrorCode } from "@/lib/ssh-client";

export const sshConnectionInputSchema = z.object({
  label: z.string().trim().min(1).max(80),
  host: z.string().trim().min(1).max(253).regex(/^[a-zA-Z0-9._:-]+$/),
  port: z.number().int().min(1).max(65_535).default(22),
  username: z.string().trim().min(1).max(80),
  rootPath: z.string().trim().min(1).max(500).default("."),
  authType: z.enum(["password", "privateKey"]),
  password: z.string().max(4_096).optional(),
  privateKey: z.string().max(64_000).optional(),
  passphrase: z.string().max(4_096).optional(),
  fingerprint: z.string().trim().max(200).optional(),
}).superRefine((value, context) => {
  if (value.authType === "password" && !value.password) {
    context.addIssue({ code: "custom", path: ["password"], message: "Enter the SSH password." });
  }
  if (value.authType === "privateKey" && !value.privateKey) {
    context.addIssue({ code: "custom", path: ["privateKey"], message: "Paste the private key." });
  }
});

export type SshConnectionInput = z.infer<typeof sshConnectionInputSchema>;

type FailedConnectionCheck = SshConnectionErrorCode | "unavailable";
type ConnectionCheck = "connected" | FailedConnectionCheck;

const failureReasons: Record<FailedConnectionCheck, string> = {
  "network-unreachable": "Fusion could not reach the server.",
  "authentication-failed": "SSH authentication failed.",
  "host-key-changed": "The trusted SSH host key changed.",
  "ssh-handshake-failed": "The SSH handshake failed.",
  "workspace-unavailable": "The workspace directory is unavailable.",
  unavailable: "The SSH connection failed.",
};

export function serverConnectionFailureReason(check: FailedConnectionCheck) {
  return Object.hasOwn(failureReasons, check) ? failureReasons[check] : failureReasons.unavailable;
}

export type ServerConnectionSummary = {
  id: string;
  kind: "ssh";
  label: string;
  host: string;
  port: number;
  username: string;
  rootPath: string;
  authType: "password" | "privateKey";
  fingerprint: string;
  createdAt: number;
  lastCheck?: ConnectionCheck;
};

export type StoredServerConnection = ServerConnectionSummary & {
  password?: string;
  privateKey?: string;
  passphrase?: string;
};

const connectionStoreLocks = new Map<string, Promise<void>>();

function storeRoot() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_CONNECTION_DATA_ROOT ??
      (process.env.NODE_ENV === "production" ? "/data/connections" : path.join(process.cwd(), ".fusion-data/connections")),
  );
}

function ownerPath(ownerId: string) {
  const safeOwner = createHash("sha256").update(ownerId).digest("hex");
  return path.join(storeRoot(), `${safeOwner}.json`);
}

export class UnreadableServerConnectionStoreError extends Error {
  readonly code = "connection-vault-unreadable";

  constructor() {
    super("Fusion cannot unlock the saved server connection vault for this account.");
    this.name = "UnreadableServerConnectionStoreError";
  }
}

async function withConnectionStoreLock<T>(ownerId: string, update: () => Promise<T>) {
  const key = ownerPath(ownerId);
  const operation = (connectionStoreLocks.get(key) ?? Promise.resolve()).then(update);
  const pending = operation.then(() => {}, () => {});
  connectionStoreLocks.set(key, pending);
  try {
    return await operation;
  } finally {
    if (connectionStoreLocks.get(key) === pending) connectionStoreLocks.delete(key);
  }
}

function encrypt(connections: StoredServerConnection[]) { return encryptWithKeyring("server-connections", connections); }
function decrypt(store: unknown) {
  const parsed = JSON.parse(decryptWithKeyring("server-connections", store).plaintext) as StoredServerConnection[];
  return Array.isArray(parsed) ? parsed : [];
}

async function readConnections(ownerId: string): Promise<StoredServerConnection[]> {
  try {
    return decrypt(JSON.parse(await readFile(ownerPath(ownerId), "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw new UnreadableServerConnectionStoreError();
  }
}

export async function archiveUnreadableServerConnectionStore(ownerId: string) {
  return withConnectionStoreLock(ownerId, async () => {
    const target = ownerPath(ownerId);
    try {
      await readConnections(ownerId);
    } catch (error) {
      if (!(error instanceof UnreadableServerConnectionStoreError)) throw error;
      const archivedPath = `${target}.unreadable-${Date.now()}.bak`;
      await rename(target, archivedPath);
      return { archived: true, backup: path.basename(archivedPath) };
    }
    throw new Error("The saved connection vault is readable and does not need recovery.");
  });
}

async function writeConnections(ownerId: string, connections: StoredServerConnection[]) {
  const target = ownerPath(ownerId);
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encrypt(connections)), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
}

function toSummary(connection: StoredServerConnection): ServerConnectionSummary {
  const { lastCheck } = connection;
  return {
    id: connection.id,
    kind: connection.kind,
    label: connection.label,
    host: connection.host,
    port: connection.port,
    username: connection.username,
    rootPath: connection.rootPath,
    authType: connection.authType,
    fingerprint: connection.fingerprint,
    createdAt: connection.createdAt,
    ...((lastCheck === "connected" || (lastCheck && Object.hasOwn(failureReasons, lastCheck))) && { lastCheck }),
  };
}

export async function listServerConnections(ownerId: string) {
  return (await readConnections(ownerId)).map(toSummary);
}

export async function getServerConnection(ownerId: string, connectionId: string) {
  if (!/^ssh-[a-f0-9-]{36}$/.test(connectionId)) throw new Error("Invalid server connection identifier.");
  const connection = (await readConnections(ownerId)).find((candidate) => candidate.id === connectionId);
  if (!connection) throw new Error("That server connection no longer exists.");
  return connection;
}

export async function saveServerConnection(ownerId: string, input: SshConnectionInput & { fingerprint: string }, lastCheck?: "connected") {
  const connection: StoredServerConnection = {
    id: `ssh-${randomUUID()}`,
    kind: "ssh",
    label: input.label,
    host: input.host,
    port: input.port,
    username: input.username,
    rootPath: input.rootPath,
    authType: input.authType,
    fingerprint: input.fingerprint,
    createdAt: Date.now(),
    lastCheck,
    password: input.authType === "password" ? input.password : undefined,
    privateKey: input.authType === "privateKey" ? input.privateKey : undefined,
    passphrase: input.authType === "privateKey" ? input.passphrase : undefined,
  };
  await withConnectionStoreLock(ownerId, async () => {
    const connections = await readConnections(ownerId);
    await writeConnections(ownerId, [...connections, connection].slice(-24));
  });
  return toSummary(connection);
}

export async function recordServerConnectionCheck(ownerId: string, connectionId: string, result: ConnectionCheck) {
  await withConnectionStoreLock(ownerId, async () => {
    const connections = await readConnections(ownerId);
    const connection = connections.find(({ id }) => id === connectionId);
    if (!connection || connection.lastCheck === result) return;
    connection.lastCheck = result;
    await writeConnections(ownerId, connections);
  });
}

export async function deleteServerConnection(ownerId: string, connectionId: string) {
  return withConnectionStoreLock(ownerId, async () => {
    const connections = await readConnections(ownerId);
    const connection = connections.find(({ id }) => id === connectionId);
    if (!connection) throw new Error("That server connection no longer exists.");
    const savedLabel = memoryWorkspaceLabelSchema.safeParse(connection.label);
    await updateMemoryVaultConfig(ownerId, memoryWorkspaceKey("server", connectionId), (current) => {
      const previousLabel = memoryWorkspaceLabelSchema.safeParse(current.workspacePresentation?.label);
      return { ...current, workspacePresentation: {
        label: previousLabel.data ?? savedLabel.data ?? "Disconnected server",
        archived: current.workspacePresentation?.archived || undefined,
      } };
    });
    await writeConnections(ownerId, connections.filter(({ id }) => id !== connectionId));
    return { deleted: true };
  });
}
