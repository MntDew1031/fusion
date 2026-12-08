import "server-only";

import { opaqueMemoryWorkspaceKey } from "@/lib/connected-servers";
import { pathBelongsToMemoryServer, type MemoryVaultContext } from "@/lib/memory-vault-types";

export function chatMemoryPublicPath(ownerId: string, path: string) {
  const match = /^workspaces\/([^/]+)(.*)$/.exec(path);
  return match ? `workspaces/${opaqueMemoryWorkspaceKey(ownerId, match[1])}${match[2]}` : path;
}

export function chatMemoryPathAllowed(path: string, workspaceKey: string) {
  return path.startsWith("shared/") || pathBelongsToMemoryServer(path, workspaceKey);
}

export function chatMemoryPrivatePath(ownerId: string, context: MemoryVaultContext, path: string) {
  if (path.startsWith("shared/")) return path;
  const match = /^workspaces\/([^/]+)(\/.*)$/.exec(path);
  if (!match) return undefined;
  const keys = new Set([context.workspaceKey, ...context.inventory.flatMap(({ path }) => {
    const key = /^workspaces\/([^/]+)\//.exec(path)?.[1];
    return key && chatMemoryPathAllowed(path, context.workspaceKey) ? [key] : [];
  })]);
  const key = [...keys].find((candidate) => opaqueMemoryWorkspaceKey(ownerId, candidate) === match[1]);
  return key ? `workspaces/${key}${match[2]}` : undefined;
}
