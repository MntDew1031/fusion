import "server-only";

import { createHash } from "node:crypto";
import { lstat, readdir, rm } from "node:fs/promises";
import path from "node:path";
import { atomicVaultWrite, readVaultFile, safeVaultTarget, syncDirectory } from "@/lib/memory-vault-journal";
import { memoryVaultConfigSchema, memoryVaultRevisionSchema, memoryWorkspaceKeySchema } from "@/lib/memory-vault-types";

// Used on a staged owner tree and its retained migration snapshots under the owner lock.
export async function scrubMemoryWorkspaceTree(root: string, keys: string[], validateOnly = false) {
  const workspaces = new Set(keys.map((key) => memoryWorkspaceKeySchema.parse(key)));
  if (!workspaces.size || [...workspaces].some((key) => /^browser-browser$/i.test(key) || /^server-mounted(?:-|$)/i.test(key))) {
    throw new Error("Only disconnected memory workspaces can be purged.");
  }
  await safeVaultTarget(root, "shared");
  const belongs = (relative: string) => workspaces.has(/^workspaces\/([^/]+)(?:\/|$)/.exec(relative)?.[1] ?? "");
  const removals = new Set<string>();
  const configs = new Map<string, string>();
  async function inspect(directory: string) {
    const aliases = new Set<string>();
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      const alias = entry.name.normalize("NFC").toLowerCase();
      if (aliases.has(alias)) throw new Error("Memory Vault contains ambiguous paths.");
      aliases.add(alias);
      const relative = path.relative(root, path.join(directory, entry.name)).split(path.sep).join("/");
      const target = await safeVaultTarget(root, relative);
      const stat = await lstat(target);
      if (stat.isDirectory()) {
        if (/^workspaces\/[^/]+$/.test(relative) && belongs(relative)) removals.add(relative);
        await inspect(target);
        continue;
      }
      if (!stat.isFile() || stat.nlink !== 1) throw new Error("Memory Vault contains an unsafe path.");
      const history = /^\.fusion\/history\/([^/]+)\/[^/]+\.json$/.exec(relative);
      const configPath = /^\.fusion\/workspaces\/([^/]+)\.json$/.exec(relative);
      if (!history && !configPath) continue;
      const content = await readVaultFile(target);
      if (content === null) throw new Error("Memory Vault changed during deletion.");
      if (history) {
        const revision = memoryVaultRevisionSchema.parse(JSON.parse(content));
        if (createHash("sha256").update(revision.path).digest("hex") !== history[1]) throw new Error("Memory history path does not match its folder.");
        if (belongs(revision.path)) removals.add(`.fusion/history/${history[1]}`);
      } else if (workspaces.has(configPath![1])) {
        removals.add(relative);
      } else {
        const config = memoryVaultConfigSchema.parse(JSON.parse(content));
        const selectedPaths = config.selectedPaths.filter((selected) => !belongs(selected));
        const defaultWriteFolder = config.defaultWriteFolder && belongs(config.defaultWriteFolder) ? undefined : config.defaultWriteFolder;
        if (selectedPaths.length !== config.selectedPaths.length || defaultWriteFolder !== config.defaultWriteFolder) {
          configs.set(relative, JSON.stringify({ ...config, selectedPaths, defaultWriteFolder }, null, 2));
        }
      }
    }
  }
  await inspect(root);

  if (validateOnly) return;
  for (const relative of removals) {
    const target = await safeVaultTarget(root, relative);
    await rm(target, { recursive: true, force: true });
    await syncDirectory(path.dirname(target));
  }
  for (const [relative, content] of configs) await atomicVaultWrite(await safeVaultTarget(root, relative), content);
}
