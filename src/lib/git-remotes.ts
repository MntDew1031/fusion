import "server-only";

import {
  createHash,
  randomUUID,
} from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";

export const GIT_REMOTE_LIMIT = 8;
const workspaceKeySchema = z.string().trim().min(1).max(80).regex(/^[a-zA-Z0-9_-]+$/);
const remoteNameSchema = z.string().trim().min(1).max(48).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/);
const repositorySchema = z.string().trim().min(3).max(160).regex(/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/);
const usernameSchema = z.string().trim().min(1).max(120).regex(/^[^\s\0\r\n]+$/);
const tokenSchema = z.string().trim().min(1).max(8_192);

export const gitRemoteProviderSchema = z.enum(["github", "gitea"]);

const gitRemoteFieldsSchema = z.object({
  name: remoteNameSchema,
  provider: gitRemoteProviderSchema,
  baseUrl: z.string().trim().url().max(2_048),
  repository: repositorySchema,
  username: usernameSchema,
  token: tokenSchema.optional(),
});

export const gitRemoteCreateSchema = gitRemoteFieldsSchema.extend({
  workspaceKey: workspaceKeySchema,
  enabled: z.boolean().default(true),
});

export const gitRemoteUpdateSchema = z.object({
  id: z.string().uuid(),
  name: remoteNameSchema.optional(),
  provider: gitRemoteProviderSchema.optional(),
  baseUrl: z.string().trim().url().max(2_048).optional(),
  repository: repositorySchema.optional(),
  username: usernameSchema.optional(),
  token: tokenSchema.optional(),
  workspaceKey: workspaceKeySchema.optional(),
  enabled: z.boolean().optional(),
}).refine((value) => Object.keys(value).some((key) => key !== "id"), {
  message: "At least one Git remote setting is required.",
});

const storedGitRemoteSchema = gitRemoteFieldsSchema.extend({
  id: z.string().uuid(),
  token: tokenSchema,
  enabledWorkspaceKeys: z.array(workspaceKeySchema).max(32),
  createdAt: z.string().datetime(),
  updatedAt: z.string().datetime(),
});

const catalogSchema = z.object({ version: z.literal(1), remotes: z.array(storedGitRemoteSchema).max(GIT_REMOTE_LIMIT) });

export type StoredGitRemote = z.infer<typeof storedGitRemoteSchema>;
export type GitRemoteSummary = Omit<StoredGitRemote, "token"> & { hasToken: boolean; remoteUrl: string };

export class GitRemoteError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

function storeRoot() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_GIT_REMOTE_DATA_ROOT ??
      (process.env.NODE_ENV === "production"
        ? "/data/git-remotes"
        : path.join(process.cwd(), ".fusion-data/git-remotes")),
  );
}

function ownerPath(ownerId: string) {
  return path.join(storeRoot(), `${createHash("sha256").update(ownerId).digest("hex")}.json`);
}

function encrypt(catalog: z.infer<typeof catalogSchema>) { return encryptWithKeyring("git-remotes", catalog); }
function decrypt(store: unknown) { return catalogSchema.parse(JSON.parse(decryptWithKeyring("git-remotes", store).plaintext)); }

async function readCatalog(ownerId: string) {
  try {
    return decrypt(JSON.parse(await readFile(ownerPath(ownerId), "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return { version: 1 as const, remotes: [] };
    throw error;
  }
}

async function writeCatalog(ownerId: string, remotes: StoredGitRemote[]) {
  const target = ownerPath(ownerId);
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encrypt(catalogSchema.parse({ version: 1, remotes }))), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
}

function configuredHosts() {
  const hosts = new Set((process.env.FUSION_GIT_REMOTE_HOST_ALLOWLIST ?? "")
    .split(",")
    .map((entry) => entry.trim().toLowerCase())
    .filter(Boolean));
  if (process.env.NODE_ENV !== "production") {
    hosts.add("127.0.0.1");
    hosts.add("localhost");
  }
  return hosts;
}

export function assertGitRemoteBaseUrlAllowed(value: string) {
  let url: URL;
  try { url = new URL(value); }
  catch { throw new GitRemoteError("Enter a valid Git provider URL."); }
  if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) {
    throw new GitRemoteError("Git provider URLs must use HTTPS without credentials, queries, or fragments.");
  }
  const allowed = configuredHosts();
  if (!allowed.has(url.host.toLowerCase()) && !allowed.has(url.hostname.toLowerCase())) {
    throw new GitRemoteError(`The Fusion operator must add ${url.host} to FUSION_GIT_REMOTE_HOST_ALLOWLIST before this provider can be used.`, 403);
  }
  return url;
}

export function gitRemoteUrl(remote: Pick<StoredGitRemote, "baseUrl" | "repository">) {
  const base = assertGitRemoteBaseUrlAllowed(remote.baseUrl);
  const repository = repositorySchema.parse(remote.repository).replace(/\.git$/i, "");
  const pathname = `${base.pathname.replace(/\/$/, "")}/${repository}.git`.replace(/\/+/g, "/");
  return new URL(pathname, `${base.protocol}//${base.host}`).href;
}

function summary(remote: StoredGitRemote): GitRemoteSummary {
  const { token, ...safe } = remote;
  return { ...safe, hasToken: Boolean(token), remoteUrl: gitRemoteUrl(remote) };
}

function sorted(remotes: StoredGitRemote[]) {
  return [...remotes].sort((left, right) => left.name.localeCompare(right.name));
}

export async function listStoredGitRemotes(ownerId: string) {
  return sorted((await readCatalog(ownerId)).remotes);
}

export async function listGitRemotes(ownerId: string) {
  return (await listStoredGitRemotes(ownerId)).map(summary);
}

export async function getStoredGitRemote(ownerId: string, id: string) {
  const safeId = z.string().uuid().parse(id);
  const remote = (await listStoredGitRemotes(ownerId)).find((entry) => entry.id === safeId);
  if (!remote) throw new GitRemoteError("Git remote not found.", 404);
  return remote;
}

export async function createGitRemote(ownerId: string, input: unknown) {
  const parsed = gitRemoteCreateSchema.parse(input);
  assertGitRemoteBaseUrlAllowed(parsed.baseUrl);
  if (!parsed.token) throw new GitRemoteError("Enter the provider token.");
  const catalog = await readCatalog(ownerId);
  if (catalog.remotes.length >= GIT_REMOTE_LIMIT) throw new GitRemoteError(`Each Fusion identity can save up to ${GIT_REMOTE_LIMIT} Git remotes.`, 409);
  if (catalog.remotes.some((remote) => remote.name === parsed.name)) throw new GitRemoteError("A Git remote with that name already exists.", 409);
  const now = new Date().toISOString();
  const remote = storedGitRemoteSchema.parse({
    ...parsed,
    id: randomUUID(),
    token: parsed.token,
    enabledWorkspaceKeys: parsed.enabled ? [parsed.workspaceKey] : [],
    createdAt: now,
    updatedAt: now,
  });
  await writeCatalog(ownerId, [...catalog.remotes, remote]);
  return summary(remote);
}

export async function updateGitRemote(ownerId: string, input: unknown) {
  const parsed = gitRemoteUpdateSchema.parse(input);
  const catalog = await readCatalog(ownerId);
  const index = catalog.remotes.findIndex((remote) => remote.id === parsed.id);
  if (index < 0) throw new GitRemoteError("Git remote not found.", 404);
  const current = catalog.remotes[index];
  if (parsed.name && catalog.remotes.some((remote, candidate) => candidate !== index && remote.name === parsed.name)) {
    throw new GitRemoteError("A Git remote with that name already exists.", 409);
  }
  const enabledWorkspaceKeys = parsed.workspaceKey && parsed.enabled !== undefined
    ? parsed.enabled
      ? [...new Set([...current.enabledWorkspaceKeys, parsed.workspaceKey])].slice(0, 32)
      : current.enabledWorkspaceKeys.filter((key) => key !== parsed.workspaceKey)
    : current.enabledWorkspaceKeys;
  const remote = storedGitRemoteSchema.parse({
    ...current,
    ...parsed,
    token: parsed.token || current.token,
    enabledWorkspaceKeys,
    updatedAt: new Date().toISOString(),
  });
  if (parsed.baseUrl) assertGitRemoteBaseUrlAllowed(remote.baseUrl);
  const remotes = [...catalog.remotes];
  remotes[index] = remote;
  await writeCatalog(ownerId, remotes);
  return summary(remote);
}

export async function deleteGitRemote(ownerId: string, id: string) {
  const safeId = z.string().uuid().parse(id);
  const catalog = await readCatalog(ownerId);
  const remotes = catalog.remotes.filter((remote) => remote.id !== safeId);
  if (remotes.length === catalog.remotes.length) throw new GitRemoteError("Git remote not found.", 404);
  await writeCatalog(ownerId, remotes);
  return { deleted: true };
}

export async function enabledGitRemotes(ownerId: string, workspaceKey: string) {
  const key = workspaceKeySchema.parse(workspaceKey);
  return (await listStoredGitRemotes(ownerId)).filter((remote) => remote.enabledWorkspaceKeys.includes(key));
}

export async function getEnabledStoredGitRemote(ownerId: string, id: string, workspaceKey: string) {
  const remote = await getStoredGitRemote(ownerId, id);
  const key = workspaceKeySchema.parse(workspaceKey);
  if (!remote.enabledWorkspaceKeys.includes(key)) {
    throw new GitRemoteError("That Git remote is not enabled for this workspace.", 403);
  }
  return remote;
}
