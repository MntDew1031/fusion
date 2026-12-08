import type { MemoryVaultFileSummary, MemoryWorkspaceSummary } from "@/lib/memory-vault-types";
import type {
  MemoryGalaxyEdge,
  MemoryGalaxyNode,
  MemoryGalaxyPayload,
  MemoryGalaxyScope,
  MemoryGalaxySourceDocument,
  MemoryNoteProvenance,
  MemoryNoteReference,
} from "@/lib/memory-galaxy-types";

function folderId(folderPath: string) {
  return `folder:${folderPath}`;
}

function noteId(notePath: string) {
  return `note:${notePath}`;
}

function pathParent(filePath: string) {
  const index = filePath.lastIndexOf("/");
  return index < 0 ? "" : filePath.slice(0, index);
}

function pathLabel(filePath: string) {
  return filePath.slice(filePath.lastIndexOf("/") + 1);
}

function scopeForPath(filePath: string): { scope: MemoryGalaxyScope; workspaceKey?: string } {
  if (filePath === "shared" || filePath.startsWith("shared/")) return { scope: "shared" };
  if (filePath === "handoffs" || filePath.startsWith("handoffs/")) return { scope: "handoffs" };
  const workspace = /^workspaces\/([^/]+)/.exec(filePath)?.[1];
  return { scope: "workspace", workspaceKey: workspace };
}

function safeDecode(value: string) {
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

function normalizeReference(value: string) {
  const decoded = safeDecode(value.trim().replace(/^<|>$/g, ""));
  return decoded.split("#", 1)[0].split("?", 1)[0].replaceAll("\\", "/").replace(/^\.\//, "").trim();
}

function referenceCandidates(sourcePath: string, rawTarget: string) {
  const target = normalizeReference(rawTarget);
  if (!target || /^(?:[a-z]+:|\/)/i.test(target)) return [];
  const withExtension = /\.[a-z0-9]+$/i.test(target) ? target : `${target}.md`;
  const sourceFolder = pathParent(sourcePath);
  const relativeParts = `${sourceFolder}/${withExtension}`.split("/");
  const resolved: string[] = [];
  for (const part of relativeParts) {
    if (!part || part === ".") continue;
    if (part === "..") resolved.pop();
    else resolved.push(part);
  }
  return [...new Set([resolved.join("/"), withExtension])];
}

function* extractReferenceTargets(content: string): Generator<string> {
  // Keep the legacy wiki-first order while each scan consumes inspected delimiters.
  let cursor = 0;
  while (cursor < content.length) {
    const open = content.indexOf("[[", cursor);
    if (open < 0) break;
    const close = content.indexOf("]", open + 2);
    if (close < 0) break;
    cursor = close + (content[close + 1] === "]" ? 2 : 1);
    if (content[close + 1] !== "]" || close === open + 2) continue;
    let end = close;
    for (let index = open + 2; index < close; index++) {
      if (content[index] === "|") { end = index; break; }
    }
    if (end > open + 2) yield content.slice(open + 2, end);
  }

  cursor = 0;
  while (cursor < content.length) {
    const open = content.indexOf("[", cursor);
    if (open < 0) break;
    const close = content.indexOf("]", open + 1);
    if (close < 0) break;
    if (content[close + 1] !== "(") { cursor = close + 1; continue; }
    const targetClose = content.indexOf(")", close + 2);
    if (targetClose < 0) break;
    cursor = targetClose + 1;
    if (targetClose > close + 2) yield content.slice(close + 2, targetClose);
  }
}

function withoutMarkdownCode(content: string) {
  const ranges: { start: number; end: number }[] = [];
  let fence: { marker: string; length: number } | undefined;
  let inlineOpen = -1, inlineLength = 0;
  for (let lineStart = 0; lineStart < content.length;) {
    const newline = content.indexOf("\n", lineStart);
    const lineEnd = newline < 0 ? content.length : newline;
    const line = content.slice(lineStart, lineEnd);
    if (!fence && !line.trim()) inlineOpen = -1;
    const marker = /^ {0,3}(`{3,}|~{3,})/.exec(line)?.[1];
    if (fence) {
      ranges.push({ start: lineStart, end: lineEnd });
      if (marker?.[0] === fence.marker && marker.length >= fence.length
        && !line.slice(line.indexOf(marker) + marker.length).trim()) fence = undefined;
    } else if (marker && (marker[0] === "~" || !line.slice(line.indexOf(marker) + marker.length).includes("`"))) {
      fence = { marker: marker[0]!, length: marker.length };
      inlineOpen = -1;
      ranges.push({ start: lineStart, end: lineEnd });
    } else {
      for (let index = lineStart; index < lineEnd;) {
        if (content[index] !== "`") { index++; continue; }
        let start = index;
        while (index < lineEnd && content[index] === "`") index++;
        if (inlineOpen < 0) {
          let slashes = 0;
          for (let previous = start - 1; previous >= lineStart && content[previous] === "\\"; previous--) slashes++;
          if (slashes % 2) start++;
        }
        const length = index - start;
        if (!length) continue;
        if (inlineOpen < 0) { inlineOpen = start; inlineLength = length; }
        else if (length === inlineLength) {
          ranges.push({ start: inlineOpen, end: index });
          inlineOpen = -1;
        }
      }
    }
    lineStart = newline < 0 ? content.length : newline + 1;
  }
  if (!ranges.length) return content;
  const pieces: string[] = [];
  let cursor = 0;
  for (const range of ranges) {
    pieces.push(content.slice(cursor, range.start), " ".repeat(range.end - range.start));
    cursor = range.end;
  }
  pieces.push(content.slice(cursor));
  return pieces.join("");
}

function excerptFor(content: string) {
  return content
    .replace(/^---[\s\S]*?---\s*/m, "")
    .replace(/!?(?:\[\[|\[)([^\]]]+)(?:\]\]|\]\([^)]*\))/g, "$1")
    .replace(/^#{1,6}\s+/gm, "")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 240);
}

function ensureFolder(
  nodes: Map<string, MemoryGalaxyNode>,
  addEdge: (edge: MemoryGalaxyEdge) => void,
  folderPath: string,
  workspaceLabels: Map<string, string>,
  nativeMarkdown = false,
) {
  if (!folderPath || nodes.has(folderId(folderPath))) return;
  const parentPath = pathParent(folderPath);
  if (parentPath) ensureFolder(nodes, addEdge, parentPath, workspaceLabels, nativeMarkdown);
  const { scope, workspaceKey } = scopeForPath(folderPath);
  const isScope = !nativeMarkdown && (folderPath === "shared" || folderPath === "handoffs" || folderPath === "workspaces");
  const isWorkspace = !nativeMarkdown && /^workspaces\/[^/]+$/.test(folderPath);
  const label = nativeMarkdown ? pathLabel(folderPath) : folderPath === "shared"
    ? "Shared"
    : folderPath === "handoffs"
      ? "Handoffs"
      : folderPath === "workspaces"
        ? "Workspaces"
        : isWorkspace && workspaceKey
          ? workspaceLabels.get(workspaceKey) ?? workspaceKey
          : pathLabel(folderPath);
  const id = folderId(folderPath);
  const parentId = parentPath ? folderId(parentPath) : undefined;
  nodes.set(id, {
    id,
    kind: isScope ? "scope" : isWorkspace ? "workspace" : "folder",
    scope,
    label,
    path: folderPath,
    parentId,
    workspaceKey,
    referenceCount: 0,
  });
  if (parentId) {
    const edge: MemoryGalaxyEdge = { id: `hierarchy:${parentId}:${id}`, source: parentId, target: id, kind: "hierarchy" };
    addEdge(edge);
  }
}

function nativeReferenceCandidates(sourcePath: string, rawTarget: string): string[] {
  const target = normalizeReference(rawTarget);
  if (!target || /^(?:[a-z][a-z0-9+.-]*:|\/)/i.test(target)
    || /\.(?:png|jpe?g|gif|webp|svg|bmp|tiff?|heic|avif|ico|pdf|canvas|json|txt|csv|xml|ya?ml|toml|css|html?|js|jsx|ts|tsx|py|sh|zip|tar|gz|mp[34]|mov|wav|ogg|webm|epub)$/i.test(target)) return [];
  const path = /\.md$/i.test(target) ? target : `${target}.md`;
  const sourceParts = pathParent(sourcePath).split("/").filter(Boolean);
  const resolve = (parts: string[]) => {
    for (const part of path.split("/")) {
      if (!part || part === ".") continue;
      if (part === "..") {
        if (!parts.length) return undefined;
        parts.pop();
      } else parts.push(part);
    }
    return parts.join("/");
  };
  const relative = resolve([...sourceParts]);
  const root = resolve([]);
  return [...new Set([relative, root].filter((candidate): candidate is string => Boolean(candidate)))];
}

export function buildMemoryGalaxy<T extends Pick<MemoryVaultFileSummary, "path" | "size" | "updatedAt">>(input: {
  inventory: T[];
  directories: string[];
  workspaces: MemoryWorkspaceSummary[];
  documents: MemoryGalaxySourceDocument[];
  truncated?: boolean;
  edgeBudget?: (count: number) => void;
  checkpoint?: () => void;
  nativeMarkdown?: boolean;
  unresolvedReference?: (reason: "missing" | "ambiguous" | "unsafe") => void;
  omitExcerpts?: boolean;
}): MemoryGalaxyPayload {
  const nodes = new Map<string, MemoryGalaxyNode>();
  const edges = new Map<string, MemoryGalaxyEdge>();
  const addEdge = (edge: MemoryGalaxyEdge) => {
    if (edges.has(edge.id)) return;
    input.edgeBudget?.(edges.size + 1);
    edges.set(edge.id, edge);
  };
  const workspaceLabels = new Map(input.workspaces.map((workspace) => [workspace.key, workspace.label]));
  if (!input.nativeMarkdown) {
    ["shared", "workspaces", "handoffs"].forEach((root) => ensureFolder(nodes, addEdge, root, workspaceLabels));
    input.workspaces.forEach((workspace) => ensureFolder(nodes, addEdge, `workspaces/${workspace.key}`, workspaceLabels));
  }
  input.directories.forEach((directory) => ensureFolder(nodes, addEdge, directory, workspaceLabels, input.nativeMarkdown));

  const documentsByPath = new Map(input.documents.map((document) => [document.path, document]));
  for (const summary of input.inventory) {
    input.checkpoint?.();
    const parentPath = pathParent(summary.path);
    ensureFolder(nodes, addEdge, parentPath, workspaceLabels, input.nativeMarkdown);
    const { scope, workspaceKey } = scopeForPath(summary.path);
    const id = noteId(summary.path);
    const parentId = parentPath || !input.nativeMarkdown ? folderId(parentPath) : undefined;
    const source = documentsByPath.get(summary.path);
    nodes.set(id, {
      id,
      kind: "note",
      scope,
      label: pathLabel(summary.path).replace(/\.[^.]+$/, ""),
      path: summary.path,
      parentId,
      workspaceKey,
      size: summary.size,
      updatedAt: summary.updatedAt,
      excerpt: source && !input.omitExcerpts ? excerptFor(source.content) : undefined,
      referenceCount: 0,
    });
    if (parentId) {
      const edge: MemoryGalaxyEdge = { id: `hierarchy:${parentId}:${id}`, source: parentId, target: id, kind: "hierarchy" };
      addEdge(edge);
    }
  }

  if (input.nativeMarkdown) {
    // macOS may expose decomposed names; normalize lookup keys, never path identities.
    const fold = (value: string) => value.normalize("NFC").toLocaleLowerCase("en-US");
    const exactPaths = new Map(input.inventory.map((item) => [item.path, item.path]));
    const foldedPaths = new Map<string, string[]>();
    const foldedNames = new Map<string, string[]>();
    const exactSuffixes = new Map<string, string | null>();
    const foldedSuffixes = new Map<string, string | null>();
    for (const item of input.inventory) {
      const folded = fold(item.path);
      if (foldedPaths.has(folded)) foldedPaths.get(folded)!.push(item.path);
      else foldedPaths.set(folded, [item.path]);
      const name = fold(pathLabel(item.path));
      if (foldedNames.has(name)) foldedNames.get(name)!.push(item.path);
      else foldedNames.set(name, [item.path]);
      for (let slash = item.path.indexOf("/"); slash >= 0; slash = item.path.indexOf("/", slash + 1)) {
        const exactSuffix = item.path.slice(slash + 1);
        if (exactSuffixes.has(exactSuffix) && exactSuffixes.get(exactSuffix) !== item.path) exactSuffixes.set(exactSuffix, null);
        else if (!exactSuffixes.has(exactSuffix)) exactSuffixes.set(exactSuffix, item.path);
        const suffix = fold(exactSuffix);
        if (foldedSuffixes.has(suffix) && foldedSuffixes.get(suffix) !== item.path) foldedSuffixes.set(suffix, null);
        else if (!foldedSuffixes.has(suffix)) foldedSuffixes.set(suffix, item.path);
      }
    }
    for (const document of input.documents) {
      input.checkpoint?.();
      for (const rawTarget of extractReferenceTargets(withoutMarkdownCode(document.content))) {
        input.checkpoint?.();
        const candidates = nativeReferenceCandidates(document.path, rawTarget);
        if (!candidates.length) {
          if (normalizeReference(rawTarget).startsWith("..")) input.unresolvedReference?.("unsafe");
          continue;
        }
        let resolved = candidates.map(candidate => exactPaths.get(candidate)).find(Boolean);
        let ambiguous = false;
        if (!resolved) {
          const matches = candidates.map(candidate => foldedPaths.get(fold(candidate)) ?? [])
            .find(paths => paths.length > 0);
          if (matches?.length === 1) resolved = matches[0];
          else if (matches && matches.length > 1) ambiguous = true;
          else if (!matches?.length) {
            const target = normalizeReference(rawTarget);
            if (target.includes("/") && !target.split("/").includes("..")) {
              const suffix = candidates.at(-1)!;
              if (exactSuffixes.get(suffix) === null || foldedSuffixes.get(fold(suffix)) === null) ambiguous = true;
              resolved = exactSuffixes.get(suffix) ?? foldedSuffixes.get(fold(suffix)) ?? undefined;
            }
          }
          if (!resolved && !matches?.length) {
            const filename = fold(pathLabel(candidates[0]!));
            const names = foldedNames.get(filename) ?? [];
            if (names.length === 1) resolved = names[0];
            else if (names.length > 1) ambiguous = true;
          }
        }
        if (!resolved) { input.unresolvedReference?.(ambiguous ? "ambiguous" : "missing"); continue; }
        if (resolved === document.path) continue;
        const source = noteId(document.path), target = noteId(resolved);
        const id = `reference:${source}:${target}`;
        addEdge({ id, source, target, kind: "reference" });
      }
    }
  } else {
  const exactPaths = new Map(input.inventory.map((document) => [document.path.toLowerCase(), document.path]));
  const stems = new Map<string, string[]>();
  input.inventory.forEach((document) => {
    const stem = pathLabel(document.path).replace(/\.[^.]+$/, "").toLowerCase();
    stems.set(stem, [...(stems.get(stem) ?? []), document.path]);
  });
  for (const document of input.documents) {
    input.checkpoint?.();
    for (const rawTarget of extractReferenceTargets(document.content)) {
      input.checkpoint?.();
      let resolved = referenceCandidates(document.path, rawTarget)
        .map((candidate) => exactPaths.get(candidate.toLowerCase()))
        .find(Boolean);
      if (!resolved) {
        const stem = pathLabel(normalizeReference(rawTarget)).replace(/\.[^.]+$/, "").toLowerCase();
        const matches = stems.get(stem) ?? [];
        if (matches.length === 1) resolved = matches[0];
      }
      if (!resolved || resolved === document.path) continue;
      const source = noteId(document.path);
      const target = noteId(resolved);
      if (!nodes.has(source) || !nodes.has(target)) continue;
      const id = `reference:${source}:${target}`;
      addEdge({ id, source, target, kind: "reference" });
    }
  }
  }

  const referenceCounts = new Map<string, number>();
  for (const edge of edges.values()) {
    if (edge.kind !== "reference") continue;
    referenceCounts.set(edge.source, (referenceCounts.get(edge.source) ?? 0) + 1);
    referenceCounts.set(edge.target, (referenceCounts.get(edge.target) ?? 0) + 1);
  }
  for (const [id, node] of nodes) nodes.set(id, { ...node, referenceCount: referenceCounts.get(id) ?? 0 });

  return {
    nodes: [...nodes.values()],
    edges: [...edges.values()],
    generatedAt: Date.now(),
    parsedDocuments: input.documents.length,
    truncated: Boolean(input.truncated),
  };
}

function referenceForNode(node: MemoryGalaxyNode): MemoryNoteReference {
  return {
    path: node.path,
    label: node.label,
    workspaceKey: node.workspaceKey,
    excerpt: node.excerpt,
    size: node.size,
    updatedAt: node.updatedAt,
  };
}

export function memoryNoteProvenance(graph: MemoryGalaxyPayload, notePath: string): MemoryNoteProvenance {
  const id = noteId(notePath);
  const nodes = new Map(graph.nodes.map((node) => [node.id, node]));
  const incoming = new Map<string, MemoryNoteReference>();
  const outgoing = new Map<string, MemoryNoteReference>();

  for (const edge of graph.edges) {
    if (edge.kind !== "reference") continue;
    if (edge.source === id) {
      const target = nodes.get(edge.target);
      if (target?.kind === "note") outgoing.set(target.path, referenceForNode(target));
    }
    if (edge.target === id) {
      const source = nodes.get(edge.source);
      if (source?.kind === "note") incoming.set(source.path, referenceForNode(source));
    }
  }

  const byPath = (left: MemoryNoteReference, right: MemoryNoteReference) => left.path.localeCompare(right.path);
  return {
    path: notePath,
    incoming: [...incoming.values()].sort(byPath),
    outgoing: [...outgoing.values()].sort(byPath),
    parsedDocuments: graph.parsedDocuments,
    truncated: graph.truncated,
  };
}
