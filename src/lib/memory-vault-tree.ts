import type { MemoryVaultFileSummary, MemoryWorkspaceSummary } from "@/lib/memory-vault-types";

export type MemoryVaultTreeNode = {
  id: string;
  kind: "folder" | "file";
  label: string;
  path?: string;
  writePrefix?: string;
  workspaceKey?: string;
  summary?: MemoryVaultFileSummary;
  children: MemoryVaultTreeNode[];
};

function folder(id: string, label: string, writePrefix?: string, workspaceKey?: string): MemoryVaultTreeNode {
  return { id, kind: "folder", label, writePrefix, workspaceKey, children: [] };
}

function addPath(root: MemoryVaultTreeNode, relativeParts: string[], summary: MemoryVaultFileSummary) {
  let parent = root;
  relativeParts.forEach((part, index) => {
    if (index === relativeParts.length - 1) {
      parent.children.push({ id: summary.path, kind: "file", label: part, path: summary.path, summary, children: [] });
      return;
    }
    const prefix = `${parent.writePrefix}/${part}`;
    let child = parent.children.find((candidate) => candidate.kind === "folder" && candidate.label === part);
    if (!child) {
      child = folder(`${parent.id}/${part}`, part, prefix, parent.workspaceKey);
      parent.children.push(child);
    }
    parent = child;
  });
}

function ensureDirectory(root: MemoryVaultTreeNode, relativeParts: string[]) {
  let parent = root;
  for (const part of relativeParts) {
    const prefix = `${parent.writePrefix}/${part}`;
    let child = parent.children.find((candidate) => candidate.kind === "folder" && candidate.label === part);
    if (!child) {
      child = folder(`${parent.id}/${part}`, part, prefix, parent.workspaceKey);
      parent.children.push(child);
    }
    parent = child;
  }
}

function sortTree(node: MemoryVaultTreeNode) {
  node.children.sort((left, right) => {
    if (left.kind !== right.kind) return left.kind === "folder" ? -1 : 1;
    return left.label.localeCompare(right.label, undefined, { numeric: true, sensitivity: "base" });
  });
  node.children.forEach(sortTree);
}

export function buildMemoryVaultTree(
  inventory: MemoryVaultFileSummary[],
  directories: string[],
  workspaces: MemoryWorkspaceSummary[],
  query = "",
  groupByServer = false,
) {
  const shared = folder("shared", "Shared", "shared");
  const workspaceRoot = folder("workspaces", "Workspaces");
  const handoffs = folder("handoffs", "Handoffs", "handoffs");
  const serverNodes = new Map<string, MemoryVaultTreeNode>();
  const workspaceNodes = new Map(workspaces.map((workspace) => {
    const prefix = `workspaces/${workspace.key}`;
    const node = folder(prefix, workspace.branchLabel ?? workspace.label, prefix, workspace.key);
    if (groupByServer && workspace.serverId && workspace.serverLabel) {
      const id = workspace.serverId;
      const group = serverNodes.get(id) ?? folder(`workspaces/${id}`, workspace.serverLabel);
      serverNodes.set(id, group);
      if (id === workspace.key) {
        group.writePrefix = prefix;
        group.workspaceKey = id;
        return [id, group] as const;
      }
      group.children.push(node);
    } else {
      workspaceRoot.children.push(node);
    }
    return [workspace.key, node] as const;
  }));
  const roots = groupByServer
    ? [shared, ...[...serverNodes.values()].sort((a, b) => a.label.localeCompare(b.label))]
    : [shared, workspaceRoot, handoffs];
  const needle = query.trim().toLowerCase();

  for (const directory of directories) {
    if (directory.startsWith("shared/")) ensureDirectory(shared, directory.slice(7).split("/"));
    else if (directory.startsWith("handoffs/")) ensureDirectory(handoffs, directory.slice(9).split("/"));
    else {
      const match = /^workspaces\/([^/]+)\/(.+)$/.exec(directory);
      const workspace = match ? workspaceNodes.get(match[1]) : undefined;
      if (workspace && match) ensureDirectory(workspace, match[2].split("/"));
    }
  }
  for (const summary of inventory) {
    if (needle && !summary.path.toLowerCase().includes(needle)) continue;
    if (summary.path.startsWith("shared/")) addPath(shared, summary.path.slice(7).split("/"), summary);
    else if (summary.path.startsWith("handoffs/")) addPath(handoffs, summary.path.slice(9).split("/"), summary);
    else {
      const match = /^workspaces\/([^/]+)\/(.+)$/.exec(summary.path);
      const workspace = match ? workspaceNodes.get(match[1]) : undefined;
      if (workspace && match) addPath(workspace, match[2].split("/"), summary);
    }
  }
  roots.forEach(sortTree);
  return roots;
}
