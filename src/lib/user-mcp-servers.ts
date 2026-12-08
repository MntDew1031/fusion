import "server-only";

import {
  createHash,
  randomUUID,
} from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { extensionProvenanceSchema, extensionRevocation, userExtensionProvenance } from "@/lib/extension-governance";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";

export const USER_MCP_SERVER_LIMIT = 8;
export const USER_MCP_TOOL_LIMIT = 32;

const workspaceKeySchema = z.string().trim().min(1).max(120).regex(/^[a-z0-9-]+$/);
const toolNameSchema = z.string().trim().min(1).max(128).regex(/^[A-Za-z0-9_.:/-]+$/);
const forbiddenHeaderNames = new Set([
  "connection",
  "content-length",
  "cookie",
  "host",
  "proxy-authorization",
  "transfer-encoding",
  "x-forwarded-for",
  "x-forwarded-host",
  "x-forwarded-proto",
]);

export const userMcpAuthTypeSchema = z.enum(["none", "bearer", "header"]);

const userMcpServerFieldsSchema = z.object({
  name: z.string().trim().min(1).max(48).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/),
  description: z.string().trim().max(400).default(""),
  url: z.string().trim().url().max(2_048),
  authType: userMcpAuthTypeSchema,
  credential: z.string().max(8_192).optional(),
  headerName: z.string().trim().max(80).optional(),
  allowedToolNames: z.array(toolNameSchema).max(USER_MCP_TOOL_LIMIT).default([]),
});

function validateAuthentication(value: z.infer<typeof userMcpServerFieldsSchema>, context: z.RefinementCtx) {
  if (value.authType !== "none" && !value.credential) {
    context.addIssue({ code: "custom", path: ["credential"], message: "Enter the server credential." });
  }
  if (value.authType === "header") {
    const header = value.headerName?.toLowerCase();
    if (!header || !/^[a-z0-9-]+$/.test(header) || forbiddenHeaderNames.has(header)) {
      context.addIssue({ code: "custom", path: ["headerName"], message: "Enter a safe API-key header name." });
    }
  }
}

export const userMcpServerCreateSchema = userMcpServerFieldsSchema.extend({
  workspaceKey: workspaceKeySchema,
  enabled: z.boolean().default(true),
}).superRefine(validateAuthentication);

export const userMcpServerUpdateSchema = z.object({
  id: z.string().uuid(),
  name: z.string().trim().min(1).max(48).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/).optional(),
  description: z.string().trim().max(400).optional(),
  url: z.string().trim().url().max(2_048).optional(),
  authType: userMcpAuthTypeSchema.optional(),
  credential: z.string().max(8_192).optional(),
  headerName: z.string().trim().max(80).optional(),
  allowedToolNames: z.array(toolNameSchema).max(USER_MCP_TOOL_LIMIT).optional(),
  workspaceKey: workspaceKeySchema.optional(),
  enabled: z.boolean().optional(),
}).refine(
  (value) => Object.keys(value).some((key) => key !== "id"),
  { message: "At least one MCP server setting is required." },
);

const storedUserMcpServerSchema = userMcpServerFieldsSchema.extend({
  id: z.string().uuid(),
  enabledWorkspaceKeys: z.array(workspaceKeySchema).max(32),
  createdAt: z.string().datetime(),
  updatedAt: z.string().datetime(),
  provenance: extensionProvenanceSchema.optional(),
}).superRefine(validateAuthentication);

const catalogSchema = z.object({
  version: z.literal(1),
  servers: z.array(storedUserMcpServerSchema).max(USER_MCP_SERVER_LIMIT),
});

export type StoredUserMcpServer = z.infer<typeof storedUserMcpServerSchema>;
export type UserMcpServerSummary = Omit<StoredUserMcpServer, "credential"> & { hasCredential: boolean };

export class UserMcpServerError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

function storeRoot() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_MCP_DATA_ROOT ??
      (process.env.NODE_ENV === "production"
        ? "/data/mcp-servers"
        : path.join(process.cwd(), ".fusion-data/mcp-servers")),
  );
}

function ownerPath(ownerId: string) {
  const safeOwner = createHash("sha256").update(ownerId).digest("hex");
  return path.join(storeRoot(), `${safeOwner}.json`);
}

function encrypt(catalog: z.infer<typeof catalogSchema>) { return encryptWithKeyring("user-mcp-servers", catalog); }
function decrypt(store: unknown) { return catalogSchema.parse(JSON.parse(decryptWithKeyring("user-mcp-servers", store).plaintext)); }

async function readCatalog(ownerId: string) {
  try {
    return decrypt(JSON.parse(await readFile(ownerPath(ownerId), "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return { version: 1 as const, servers: [] };
    }
    throw error;
  }
}

async function writeCatalog(ownerId: string, servers: StoredUserMcpServer[]) {
  const target = ownerPath(ownerId);
  const catalog = catalogSchema.parse({ version: 1, servers });
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encrypt(catalog)), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
}

function configuredHosts() {
  const hosts = new Set(
    (process.env.FUSION_MCP_HOST_ALLOWLIST ?? "")
      .split(",")
      .map((entry) => entry.trim().toLowerCase())
      .filter(Boolean),
  );
  if (process.env.NODE_ENV !== "production") {
    hosts.add("127.0.0.1");
    hosts.add("localhost");
  }
  return hosts;
}

export function assertMcpEndpointAllowed(value: string) {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new UserMcpServerError("Enter a valid MCP server URL.");
  }
  if (!/^https?:$/.test(url.protocol) || url.username || url.password || url.hash) {
    throw new UserMcpServerError("MCP endpoints must use HTTP(S) without embedded credentials or fragments.");
  }
  const allowed = configuredHosts();
  if (!allowed.has(url.host.toLowerCase()) && !allowed.has(url.hostname.toLowerCase())) {
    throw new UserMcpServerError(
      `The Fusion operator must add ${url.host} to FUSION_MCP_HOST_ALLOWLIST before this server can be used.`,
      403,
    );
  }
  return url;
}

function summary(server: StoredUserMcpServer): UserMcpServerSummary {
  const { credential, ...safe } = server;
  return { ...safe, hasCredential: Boolean(credential) };
}

function sorted(servers: StoredUserMcpServer[]) {
  return [...servers].sort((left, right) => left.name.localeCompare(right.name));
}

export async function listStoredUserMcpServers(ownerId: string) {
  return sorted((await readCatalog(ownerId)).servers);
}

export async function listUserMcpServers(ownerId: string) {
  return (await listStoredUserMcpServers(ownerId)).map(summary);
}

export async function getStoredUserMcpServer(ownerId: string, id: string) {
  const safeId = z.string().uuid().parse(id);
  const server = (await listStoredUserMcpServers(ownerId)).find((entry) => entry.id === safeId);
  if (!server) throw new UserMcpServerError("MCP server not found.", 404);
  return server;
}

export async function createUserMcpServer(ownerId: string, input: unknown) {
  const parsed = userMcpServerCreateSchema.parse(input);
  assertMcpEndpointAllowed(parsed.url);
  const catalog = await readCatalog(ownerId);
  if (catalog.servers.length >= USER_MCP_SERVER_LIMIT) {
    throw new UserMcpServerError(`Each Fusion identity can save up to ${USER_MCP_SERVER_LIMIT} MCP servers.`, 409);
  }
  if (catalog.servers.some((server) => server.name === parsed.name)) {
    throw new UserMcpServerError(`An MCP server named ${parsed.name} already exists.`, 409);
  }
  const now = new Date().toISOString();
  const server = storedUserMcpServerSchema.parse({
    id: randomUUID(),
    name: parsed.name,
    description: parsed.description,
    url: parsed.url,
    authType: parsed.authType,
    credential: parsed.authType === "none" ? undefined : parsed.credential,
    headerName: parsed.authType === "header" ? parsed.headerName : undefined,
    allowedToolNames: [...new Set(parsed.allowedToolNames)].sort(),
    enabledWorkspaceKeys: parsed.enabled ? [parsed.workspaceKey] : [],
    createdAt: now,
    updatedAt: now,
    provenance: userExtensionProvenance({ name: parsed.name, description: parsed.description, url: parsed.url, allowedToolNames: parsed.allowedToolNames }, now),
  });
  await writeCatalog(ownerId, [...catalog.servers, server]);
  return summary(server);
}

export async function updateUserMcpServer(ownerId: string, input: unknown) {
  const parsed = userMcpServerUpdateSchema.parse(input);
  const catalog = await readCatalog(ownerId);
  const index = catalog.servers.findIndex((server) => server.id === parsed.id);
  if (index < 0) throw new UserMcpServerError("MCP server not found.", 404);
  if (parsed.name && catalog.servers.some((server, candidate) => candidate !== index && server.name === parsed.name)) {
    throw new UserMcpServerError(`An MCP server named ${parsed.name} already exists.`, 409);
  }

  const current = catalog.servers[index];
  const enabledWorkspaceKeys = new Set(current.enabledWorkspaceKeys);
  if (parsed.enabled !== undefined) {
    if (!parsed.workspaceKey) throw new UserMcpServerError("A workspace is required to change MCP availability.");
    if (parsed.enabled) enabledWorkspaceKeys.add(parsed.workspaceKey);
    else enabledWorkspaceKeys.delete(parsed.workspaceKey);
  }
  const authType = parsed.authType ?? current.authType;
  const credential = authType === "none" ? undefined : parsed.credential || current.credential;
  const headerName = authType === "header" ? parsed.headerName ?? current.headerName : undefined;
  const server = storedUserMcpServerSchema.parse({
    ...current,
    ...(parsed.name === undefined ? {} : { name: parsed.name }),
    ...(parsed.description === undefined ? {} : { description: parsed.description }),
    ...(parsed.url === undefined ? {} : { url: parsed.url }),
    authType,
    credential,
    headerName,
    ...(parsed.allowedToolNames === undefined ? {} : { allowedToolNames: [...new Set(parsed.allowedToolNames)].sort() }),
    enabledWorkspaceKeys: [...enabledWorkspaceKeys].sort(),
    updatedAt: new Date().toISOString(),
    provenance: current.provenance ?? userExtensionProvenance({ name: current.name, description: current.description, url: current.url, allowedToolNames: current.allowedToolNames }, current.createdAt),
  });
  assertMcpEndpointAllowed(server.url);
  const next = [...catalog.servers];
  next[index] = server;
  await writeCatalog(ownerId, next);
  return summary(server);
}

export async function deleteUserMcpServer(ownerId: string, id: string) {
  const safeId = z.string().uuid().parse(id);
  const catalog = await readCatalog(ownerId);
  const next = catalog.servers.filter((server) => server.id !== safeId);
  if (next.length === catalog.servers.length) throw new UserMcpServerError("MCP server not found.", 404);
  await writeCatalog(ownerId, next);
}

export async function enabledStoredUserMcpServers(ownerId: string, workspaceKey: string) {
  const safeWorkspaceKey = workspaceKeySchema.parse(workspaceKey);
  const candidates = (await listStoredUserMcpServers(ownerId)).filter(
    (server) => server.enabledWorkspaceKeys.includes(safeWorkspaceKey) && server.allowedToolNames.length > 0,
  );
  const revocations = await Promise.all(candidates.map((server) => extensionRevocation(ownerId, "mcp", server.id)));
  return candidates.filter((_, index) => !revocations[index]);
}

export function userMcpServerSummary(server: StoredUserMcpServer) {
  return summary(server);
}
