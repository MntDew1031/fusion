import { z } from "zod";
import { buildMemoryGalaxy } from "../../../src/lib/memory-galaxy";

export const MEMORY_GALAXY_LIMITS = Object.freeze({ requestFrameBytes: 65_536, responseFrameBytes: 262_144,
  inputBytes: 134_217_728, outputBytes: 67_108_864, inputChunkBytes: 32_768, outputChunkBytes: 98_304,
  inputChunks: 4_096, outputChunks: 683, deadlineMs: 120_000 });
const MAX_NODES = 32_768;
const MAX_NOTES = 10_000;
const MAX_EDGES = 131_072;
const MAX_CONTENT = 67_108_864;
const MAX_NOTE = 2_097_152;
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
const count = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);
const omissionReason = z.enum(["documentLimit", "byteLimit", "fileTooLarge", "invalidUTF8"]);
export type MemoryGalaxyOmissionReason = z.infer<typeof omissionReason>;
const layout = z.enum(["fusion", "markdown"]);
const skipped = z.object({ hiddenEntries: count, nodeModules: count, symlinks: count,
  hardLinkedMarkdown: count, nonMarkdownFiles: count, unsupportedEntries: count }).strict();

function exactPath(path: string, directory: boolean) {
  const parts = path.split("/");
  return Buffer.byteLength(path) <= 4_096 && parts.length <= 64
    && parts.every(part => part && part !== "." && part !== ".." && !part.startsWith(".")
      && part !== "node_modules" && !/[\\\u0000-\u001f\u007f-\u009f]/u.test(part)
      && !/\p{Cf}/u.test(part) && Buffer.byteLength(part) <= 255)
    && (directory || /\.(?:md|txt|json|ya?ml)$/i.test(parts.at(-1)!));
}
const notePath = z.string().refine(path => exactPath(path, false));
const directoryPath = z.string().refine(path => exactPath(path, true));
const note = z.object({ path: notePath, size: count, updatedAt: count }).strict();
const document = note.extend({ content: z.string() }).strict();
const omitted = z.object({ documentLimit: count, byteLimit: count, fileTooLarge: count, invalidUTF8: count }).strict();
const parse = z.object({ eligibleDocuments: count, parsedDocuments: count, parsedUTF8Bytes: count,
  readUTF8Bytes: count, omitted }).strict();
const snapshotSchema = z.object({ version: z.literal(2), snapshotId: uuid, generatedAt: count, layout, skipped,
  inventory: z.array(note).max(MAX_NOTES), directories: z.array(directoryPath).max(MAX_NODES),
  documents: z.array(document).max(MAX_NOTES), parse,
  parseOmissions: z.array(z.object({ path: notePath, reason: omissionReason }).strict()).max(MAX_NOTES) }).strict();
export type MemoryGalaxySnapshotV2 = z.infer<typeof snapshotSchema>;

function byteOrder(left: string, right: string) { return Buffer.compare(Buffer.from(left), Buffer.from(right)); }
function orderedUnique(paths: string[]) {
  return paths.every((path, index) => index === 0 || byteOrder(paths[index - 1]!, path) < 0);
}

// The scanner only guards lexical structure and duplicate decoded keys; JSON.parse remains the value-grammar authority.
export function parseMemoryGalaxyJSON(bytes: Uint8Array): unknown {
  const text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
  let index = 0;
  const whitespace = () => { while (/\s/u.test(text[index] ?? "") && index < text.length) index++; };
  function stringToken() {
    const start = index++;
    while (index < text.length) {
      const char = text[index++];
      if (char === '"') return JSON.parse(text.slice(start, index)) as string;
      if (char === "\\") index++;
    }
    throw new Error("Invalid JSON string.");
  }
  function value(depth: number): void {
    if (depth > 16) throw new Error("JSON depth exceeded.");
    whitespace();
    const first = text[index];
    if (first === '"') { stringToken(); return; }
    if (first === "{" || first === "[") {
      if (depth >= 16) throw new Error("JSON depth exceeded.");
      index++;
      const object = first === "{";
      const keys = new Set<string>();
      whitespace();
      if (text[index] === (object ? "}" : "]")) { index++; return; }
      while (index < text.length) {
        whitespace();
        if (object) {
          if (text[index] !== '"') throw new Error("Invalid object key.");
          const key = stringToken().normalize("NFC");
          if (keys.has(key)) throw new Error("Duplicate JSON key.");
          keys.add(key);
          whitespace();
          if (text[index++] !== ":") throw new Error("Invalid object separator.");
        }
        value(depth + 1);
        whitespace();
        const separator = text[index++];
        if (separator === (object ? "}" : "]")) return;
        if (separator !== ",") throw new Error("Invalid JSON separator.");
      }
      throw new Error("Unclosed JSON collection.");
    }
    while (index < text.length && !/[\s,\]}]/u.test(text[index]!)) index++;
    if (index === 0) throw new Error("Invalid JSON value.");
  }
  value(0);
  whitespace();
  if (index !== text.length) throw new Error("Trailing JSON bytes.");
  return JSON.parse(text) as unknown;
}

export function decodeMemoryGalaxySnapshotV2(bytes: Uint8Array): MemoryGalaxySnapshotV2 {
  if (bytes.byteLength > MEMORY_GALAXY_LIMITS.inputBytes) throw new Error("tooLarge");
  const candidate = parseMemoryGalaxyJSON(bytes);
  if (candidate && typeof candidate === "object" && "inventory" in candidate && "directories" in candidate
    && Array.isArray(candidate.inventory) && Array.isArray(candidate.directories)
    && (candidate.inventory.length > MAX_NOTES || candidate.inventory.length + candidate.directories.length > MAX_NODES)) throw new Error("tooLarge");
  const snapshot = snapshotSchema.parse(candidate);
  const { inventory, directories, documents, parse: counts, parseOmissions } = snapshot;
  if (snapshot.layout === "markdown" && inventory.some(item => !/\.md$/i.test(item.path))) throw new Error("invalidSnapshot");
  if (inventory.length + directories.length > MAX_NODES || !orderedUnique(inventory.map(n => n.path))
    || !orderedUnique(directories) || !orderedUnique(documents.map(n => n.path))
    || !orderedUnique(parseOmissions.map(n => n.path)) || counts.eligibleDocuments !== inventory.length
    || counts.parsedDocuments !== documents.length || counts.parsedUTF8Bytes > counts.readUTF8Bytes
    || counts.omitted.documentLimit || counts.omitted.byteLimit) throw new Error("invalidSnapshot");
  if (counts.readUTF8Bytes > MAX_CONTENT || counts.parsedUTF8Bytes > MAX_CONTENT) throw new Error("tooLarge");
  const inventoryByPath = new Map(inventory.map(item => [item.path, item]));
  const documentsByPath = new Map(documents.map(item => [item.path, item]));
  const omissionByPath = new Map(parseOmissions.map(item => [item.path, item.reason]));
  const folders = new Set(directories);
  if (inventoryByPath.size !== inventory.length || documentsByPath.size !== documents.length
    || omissionByPath.size !== parseOmissions.length || documents.length + parseOmissions.length !== inventory.length
    || directories.some(path => !path || (path.includes("/") && !folders.has(path.slice(0, path.lastIndexOf("/")))))
    || inventory.some(item => item.path.includes("/") && !folders.has(item.path.slice(0, item.path.lastIndexOf("/"))))) throw new Error("invalidSnapshot");
  let parsedBytes = 0, readBytes = 0;
  const reasons = { documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0 };
  for (const item of inventory) {
    const document = documentsByPath.get(item.path), reason = omissionByPath.get(item.path);
    if (document) {
      if (reason || document.size !== item.size || document.updatedAt !== item.updatedAt || item.size > MAX_NOTE
        || item.size !== Buffer.byteLength(document.content)) throw new Error("invalidSnapshot");
      parsedBytes += item.size; readBytes += item.size;
    } else {
      if (!reason || reason === "documentLimit" || reason === "byteLimit"
        || (reason === "fileTooLarge") !== (item.size > MAX_NOTE)) throw new Error("invalidSnapshot");
      reasons[reason]++;
      if (reason === "invalidUTF8") readBytes += item.size;
    }
    if (readBytes > MAX_CONTENT) throw new Error("tooLarge");
  }
  if (parsedBytes !== counts.parsedUTF8Bytes || readBytes !== counts.readUTF8Bytes
    || Object.entries(reasons).some(([reason, number]) => number !== counts.omitted[reason as MemoryGalaxyOmissionReason])) throw new Error("invalidSnapshot");
  return snapshot;
}

export function buildNativeMemoryGalaxyV2(snapshot: MemoryGalaxySnapshotV2, signal?: AbortSignal): MemoryGalaxyResultV2 {
  const checkCancelled = () => { if (signal?.aborted) throw new Error("cancelled"); };
  const checkpoint = (count: number) => { checkCancelled(); if (count > MAX_EDGES) throw new Error("tooLarge"); };
  checkCancelled();
  let unresolvedLinks = 0;
  const graph = buildMemoryGalaxy({ inventory: snapshot.inventory, directories: snapshot.directories,
    documents: snapshot.documents, workspaces: [], nativeMarkdown: snapshot.layout === "markdown",
    unresolvedReference: () => { unresolvedLinks++; }, edgeBudget: checkpoint, checkpoint: checkCancelled,
    omitExcerpts: true });
  const physical = new Set(snapshot.directories);
  const parseState = new Map<string, "parsed" | MemoryGalaxyOmissionReason>(snapshot.documents.map(item => [item.path, "parsed"]));
  for (const item of snapshot.parseOmissions) parseState.set(item.path, item.reason);
  const nodes = graph.nodes.filter(node => node.kind === "note" || physical.has(node.path)).map(node => {
    const rest = { ...node };
    delete rest.excerpt;
    const base = snapshot.layout === "markdown" ? { ...rest, scope: "vault" as const, kind: node.kind === "note" ? "note" as const : "folder" as const,
      parentId: node.parentId, workspaceKey: undefined } : rest;
    if (node.kind !== "note") return base;
    return { ...base, parseState: parseState.get(node.path)! };
  });
  const nodeIDs = new Set(nodes.map(node => node.id));
  const nodeByID = new Map(nodes.map(node => [node.id, node]));
  const edges = graph.edges.filter(edge => nodeIDs.has(edge.source) && nodeIDs.has(edge.target));
  if (nodes.length !== snapshot.inventory.length + snapshot.directories.length || edges.length > MAX_EDGES
    || nodes.some(node => node.parentId && !nodeIDs.has(node.parentId))
    || edges.some(edge => edge.kind === "hierarchy" && nodeByID.get(edge.target)?.parentId !== edge.source)) throw new Error("invalidSnapshot");
  checkCancelled();
  return { version: 2, snapshotId: snapshot.snapshotId, generatedAt: snapshot.generatedAt, layout: snapshot.layout,
    skipped: snapshot.skipped, unresolvedLinks,
    status: snapshot.parse.parsedDocuments === snapshot.inventory.length ? "complete" : "partial",
    parse: snapshot.parse, inventoryComplete: true, noteCount: snapshot.inventory.length,
    folderCount: snapshot.directories.length, nodes, edges };
}

const resultNode = z.object({ id: z.string(), kind: z.enum(["scope", "workspace", "folder", "note"]),
  scope: z.enum(["shared", "handoffs", "workspace", "vault"]), label: z.string(), path: z.string(),
  parentId: z.string().optional(), workspaceKey: z.string().optional(), size: count.optional(),
  updatedAt: count.optional(), referenceCount: count, parseState: z.union([z.literal("parsed"), omissionReason]).optional() }).strict();
const resultEdge = z.object({ id: z.string(), source: z.string(), target: z.string(), kind: z.enum(["hierarchy", "reference"]) }).strict();
const resultSchema = z.object({ version: z.literal(2), snapshotId: uuid, generatedAt: count, layout, skipped, unresolvedLinks: count,
  status: z.enum(["complete", "partial"]), parse, inventoryComplete: z.literal(true), noteCount: count,
  folderCount: count, nodes: z.array(resultNode).max(MAX_NODES), edges: z.array(resultEdge).max(MAX_EDGES) }).strict();
export type MemoryGalaxyResultV2 = z.infer<typeof resultSchema>;
export function decodeMemoryGalaxyResultV2(bytes: Uint8Array): MemoryGalaxyResultV2 {
  if (bytes.byteLength > MEMORY_GALAXY_LIMITS.outputBytes) throw new Error("tooLarge");
  const candidate = parseMemoryGalaxyJSON(bytes);
  if (candidate && typeof candidate === "object" && "nodes" in candidate && "edges" in candidate
    && Array.isArray(candidate.nodes) && Array.isArray(candidate.edges)
    && (candidate.nodes.length > MAX_NODES || candidate.edges.length > MAX_EDGES)) throw new Error("tooLarge");
  const result = resultSchema.parse(candidate);
  const notes = result.nodes.filter(node => node.kind === "note");
  const folders = result.nodes.filter(node => node.kind !== "note");
  const nodes = new Map(result.nodes.map(node => [node.id, node]));
  const expectedHierarchy = new Set(result.nodes.filter(node => node.parentId)
    .map(node => `hierarchy:${node.parentId}:${node.id}`));
  const observedHierarchy = new Set(result.edges.filter(edge => edge.kind === "hierarchy").map(edge => edge.id));
  const referenceCounts = new Map<string, number>();
  for (const edge of result.edges) if (edge.kind === "reference") {
    referenceCounts.set(edge.source, (referenceCounts.get(edge.source) ?? 0) + 1);
    referenceCounts.set(edge.target, (referenceCounts.get(edge.target) ?? 0) + 1);
  }
  if (notes.length !== result.noteCount || folders.length !== result.folderCount || nodes.size !== result.nodes.length
    || new Set(result.nodes.map(node => node.path)).size !== result.nodes.length
    || new Set(result.edges.map(edge => edge.id)).size !== result.edges.length
    || result.parse.eligibleDocuments !== result.noteCount
    || result.parse.parsedDocuments + Object.values(result.parse.omitted).reduce((a, b) => a + b, 0) !== result.noteCount
    || result.status !== (result.parse.parsedDocuments === result.noteCount ? "complete" : "partial")
    || notes.filter(node => node.parseState === "parsed").length !== result.parse.parsedDocuments
    || Object.entries(result.parse.omitted).some(([reason, number]) => notes.filter(node => node.parseState === reason).length !== number)
    || notes.some(node => !exactPath(node.path, false) || !node.parseState || node.id !== `note:${node.path}`
      || node.size === undefined || node.updatedAt === undefined)
    || folders.some(node => !exactPath(node.path, true) || node.parseState || node.id !== `folder:${node.path}`
      || node.size !== undefined || node.updatedAt !== undefined
      || result.layout === "markdown" && (node.kind !== "folder" || node.scope !== "vault"))
    || result.nodes.some(node => node.referenceCount !== (referenceCounts.get(node.id) ?? 0)
      || result.layout === "markdown" && node.scope !== "vault"
      || (node.parentId !== undefined && node.parentId !== `folder:${node.path.slice(0, node.path.lastIndexOf("/"))}`))
    || expectedHierarchy.size !== observedHierarchy.size || [...expectedHierarchy].some(id => !observedHierarchy.has(id))
    || result.edges.some(edge => !nodes.has(edge.source) || !nodes.has(edge.target)
      || edge.id !== `${edge.kind}:${edge.source}:${edge.target}`
      || (edge.kind === "hierarchy" ? nodes.get(edge.target)?.parentId !== edge.source
        : edge.source === edge.target || nodes.get(edge.source)?.kind !== "note" || nodes.get(edge.target)?.kind !== "note"))) throw new Error("invalidSnapshot");
  return result;
}

export class BoundedMemoryGalaxyFrameDecoder {
  #pending = Buffer.alloc(0);
  #length: number | null = null;
  readonly maximumBytes: number;
  constructor(maximumBytes: number = MEMORY_GALAXY_LIMITS.requestFrameBytes) { this.maximumBytes = maximumBytes; }
  feed(chunk: Uint8Array): Buffer[] {
    let remaining = Buffer.from(chunk);
    const frames: Buffer[] = [];
    while (remaining.length) {
      if (this.#length === null) {
        const needed = 4 - this.#pending.length;
        this.#pending = Buffer.concat([this.#pending, remaining.subarray(0, needed)]);
        remaining = remaining.subarray(Math.min(needed, remaining.length));
        if (this.#pending.length < 4) break;
        this.#length = this.#pending.readUInt32BE(0);
        this.#pending = Buffer.alloc(0);
        if (this.#length === 0 || this.#length > this.maximumBytes) throw new Error("frame-too-large");
      }
      const needed = this.#length - this.#pending.length;
      this.#pending = Buffer.concat([this.#pending, remaining.subarray(0, needed)]);
      remaining = remaining.subarray(Math.min(needed, remaining.length));
      if (this.#pending.length === this.#length) {
        frames.push(this.#pending);
        this.#pending = Buffer.alloc(0);
        this.#length = null;
      }
    }
    return frames;
  }
  end() { if (this.#pending.length || this.#length !== null) throw new Error("incomplete-frame"); }
}
