import { lstat, readdir, realpath } from "node:fs/promises";
import path from "node:path";
import { editorFileSchema, type EditorFile } from "./editor-types";
import {
  HostedCheckpointStore,
  HostedWorkspaceConflict,
  HOSTED_CHECKPOINT_DIRECTORY,
  type HostedCheckpointChange,
  type HostedCheckpointScope,
  type HostedFileState,
} from "./hosted-checkpoint-store";

const missing: HostedFileState = { kind: "missing" };
const directory: HostedFileState = { kind: "directory" };
const maxEntries = 500;
const maxFileBytes = 250_000;
const maxBytes = 1_500_000;
const protectedName = /^(?:\.git|\.aws|\.azure|\.config|\.docker|\.gnupg|\.kube|\.ssh|\.env(?:\..*)?|\.netrc|\.npmrc|\.pypirc|\.git-credentials|\.gitconfig|\.yarnrc(?:\.yml)?|kubeconfig(?:\..*)?|authorized_keys|id_(?:rsa|ed25519|ecdsa).*|(?:credentials?|secrets?|service[-_]?account|htpasswd)(?:[._-].*)?|.+\.(?:key|pem|pfx|p12|jks|kdbx|keystore))$/i;
const credentialMaterial = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|sk-(?:proj-|or-v1-)?[A-Za-z0-9_-]{16,}|xox[baprs]-[A-Za-z0-9-]{12,}|(?:AKIA|ASIA)[A-Z0-9]{16})\b|(?:password|passwd|api[-_ ]?key|(?:access|auth|refresh)[-_ ]?token|client[-_ ]?secret|private[-_ ]?key)["']?\s*[:=]\s*["']?[A-Za-z0-9+/_~!@#$%&*-]{8,}|\bauthorization["']?\s*[:=]\s*["']?(?:basic|bearer)\s+\S+|\b(?:https?|ssh):\/\/[^\s/@:]+:[^\s/@]+@/i;
const skippedDirectories = new Set([".agents", ".codex", ".next", ".turbo", "build", "coverage", "dist", "node_modules"]);

type FileEdit = { file: EditorFile; overwrite: boolean; expectedContent?: string };
export type HostedWorkspaceMutation =
  | { action: "write"; file: EditorFile; overwrite: boolean }
  | { action: "write-bundle"; changes: FileEdit[] }
  | { action: "mkdir"; path: string }
  | { action: "rename"; path: string; newPath: string }
  | { action: "delete"; path: string; kind: "file" | "directory"; recursive: boolean }
  | { action: "restore"; checkpointId: string };

export class HostedWorkspaceInputError extends Error {}

function isProtectedName(segment: string) {
  return segment.toLowerCase() === HOSTED_CHECKPOINT_DIRECTORY || protectedName.test(segment);
}

function allowedPath(input: string) {
  const relative = input.trim().replaceAll("\\", "/").replace(/^\.\//, "").replace(/\/+$/, "");
  if (relative.length > 240 || relative.split("/").some((segment) =>
    !segment || segment === "." || segment === ".." || /[\u0000-\u001f:]/.test(segment)
    || /[. ]$/.test(segment) || isProtectedName(segment)
  )) {
    throw new HostedWorkspaceInputError("Choose a relative workspace path outside protected files.");
  }
  return relative;
}

function captureEligible(state: HostedFileState) {
  if (state.kind === "file" && (state.bytes.length > maxFileBytes
    || credentialMaterial.test(state.bytes.toString("utf8"))
    || credentialMaterial.test(state.bytes.toString("utf16le")))) {
    throw new HostedWorkspaceInputError("This file exceeds the checkpoint limit or contains protected credential material.");
  }
  return state;
}

async function readForCheckpoint(scope: HostedCheckpointScope, relative: string) {
  return captureEligible(await scope.read(allowedPath(relative)));
}

async function addParents(scope: HostedCheckpointScope, relative: string, plan: Map<string, HostedCheckpointChange>) {
  const segments = relative.split("/");
  segments.pop();
  let current = "";
  for (const segment of segments) {
    current = current ? `${current}/${segment}` : segment;
    const before = plan.get(current)?.after ?? await readForCheckpoint(scope, current);
    if (before.kind === "file") throw new HostedWorkspaceConflict("A file occupies the requested workspace directory.");
    if (before.kind === "missing") plan.set(current, { path: current, before, after: directory });
  }
}

async function tree(scope: HostedCheckpointScope, relative: string, state: HostedFileState, entries: Map<string, HostedFileState>, budget: { bytes: number }) {
  if (state.kind === "file") budget.bytes += state.bytes.length;
  if (entries.size >= maxEntries || budget.bytes > maxBytes) {
    throw new HostedWorkspaceInputError("The workspace operation is too large to checkpoint safely.");
  }
  entries.set(relative, state);
  if (state.kind !== "directory") return;
  for (const entry of await readdir(path.join(/* turbopackIgnore: true */ scope.root, relative))) {
    const child = `${relative}/${entry}`;
    await tree(scope, child, await readForCheckpoint(scope, child), entries, budget);
  }
}

function validatePlan(plan: ReadonlyMap<string, HostedCheckpointChange>) {
  let bytes = 0;
  for (const { before, after } of plan.values()) {
    if (before.kind === "file") bytes += before.bytes.length;
    if (after.kind === "file") bytes += after.bytes.length;
  }
  if (plan.size > maxEntries || bytes > maxBytes * 2) {
    throw new HostedWorkspaceInputError("The workspace operation is too large to checkpoint safely.");
  }
}

async function editFiles(scope: HostedCheckpointScope, edits: readonly FileEdit[]) {
  const plan = new Map<string, HostedCheckpointChange>();
  const paths: string[] = [];
  for (const { file, overwrite, expectedContent } of edits) {
    const relative = allowedPath(file.path);
    await addParents(scope, relative, plan);
    if (plan.has(relative)) throw new HostedWorkspaceInputError("A bundle cannot target the same path twice or use a file as a parent.");
    const before = await readForCheckpoint(scope, relative);
    if ((overwrite ? before.kind !== "file" : before.kind !== "missing")
      || (expectedContent !== undefined && before.kind === "file" && !before.bytes.equals(Buffer.from(expectedContent)))) {
      throw new HostedWorkspaceConflict("A workspace file changed since it was loaded. Refresh before applying the edit.");
    }
    const mode = before.kind === "file" ? before.mode : process.platform === "win32" ? 0o666 : 0o600;
    const after = captureEligible({ kind: "file", bytes: Buffer.from(file.content), mode });
    paths.push(relative);
    plan.set(relative, { path: relative, before, after });
  }
  validatePlan(plan);
  const checkpoint = await scope.commit(edits.length === 1 ? "File edit" : "File bundle", [...plan.values()]);
  return { checkpoint, paths, saved: true, atomic: true };
}

export async function mutateHostedWorkspace(scope: HostedCheckpointScope, mutation: HostedWorkspaceMutation) {
  if (process.env.FUSION_WORKSPACE_READ_ONLY === "true") {
    throw new HostedWorkspaceInputError("This workspace is read-only.");
  }
  if (mutation.action === "restore") {
    const checkpoint = await scope.restore(mutation.checkpointId);
    if (!checkpoint) return null;
    return { checkpoint };
  }
  if (mutation.action === "write-bundle") return editFiles(scope, mutation.changes);
  if (mutation.action === "write") {
    const result = await editFiles(scope, [mutation]);
    return { path: result.paths[0], saved: result.saved, checkpoint: result.checkpoint };
  }

  const relative = allowedPath(mutation.path);
  const before = await readForCheckpoint(scope, relative);
  const plan = new Map<string, HostedCheckpointChange>();
  if (mutation.action === "mkdir") {
    if (before.kind !== "missing") throw new HostedWorkspaceConflict("That workspace path already exists.");
    await addParents(scope, relative, plan);
    plan.set(relative, { path: relative, before, after: directory });
    const checkpoint = await scope.commit("Create folder", [...plan.values()]);
    return { path: relative, created: true, checkpoint };
  }

  if (before.kind === "missing") throw new HostedWorkspaceConflict("That workspace path no longer exists.");
  if (mutation.action === "delete" && before.kind !== mutation.kind) {
    throw new HostedWorkspaceConflict("The workspace path changed kind. Refresh before deleting it.");
  }
  if (mutation.action === "delete" && before.kind === "directory" && !mutation.recursive
    && (await readdir(path.join(/* turbopackIgnore: true */ scope.root, relative))).length) {
    throw new HostedWorkspaceConflict("The folder is not empty. Confirm a recursive delete.");
  }
  const entries = new Map<string, HostedFileState>();

  if (mutation.action === "rename") {
    const destination = allowedPath(mutation.newPath);
    if (relative === destination) return { source: relative, path: destination, renamed: false };
    if (destination.startsWith(`${relative}/`) || relative.startsWith(`${destination}/`)) {
      throw new HostedWorkspaceInputError("A folder cannot be moved into itself or over an ancestor.");
    }
    if ((await readForCheckpoint(scope, destination)).kind !== "missing") {
      throw new HostedWorkspaceConflict("That workspace path already exists.");
    }
    await addParents(scope, destination, plan);
    await tree(scope, relative, before, entries, { bytes: 0 });
    for (const [source, state] of entries) {
      const target = allowedPath(destination + source.slice(relative.length));
      plan.set(source, { path: source, before: state, after: missing });
      plan.set(target, { path: target, before: missing, after: state });
    }
    validatePlan(plan);
    const checkpoint = await scope.commit("Move workspace path", [...plan.values()]);
    return { source: relative, path: destination, renamed: true, checkpoint };
  }

  await tree(scope, relative, before, entries, { bytes: 0 });
  for (const [target, state] of entries) plan.set(target, { path: target, before: state, after: missing });
  validatePlan(plan);
  const checkpoint = await scope.commit("Delete workspace path", [...plan.values()]);
  return { path: relative, kind: before.kind, deleted: true, recursive: before.kind === "directory" && mutation.recursive, checkpoint };
}

export async function hostedWorkspaceSnapshots(scope: HostedCheckpointScope, paths: readonly string[]) {
  return Promise.all(paths.map(async (input) => {
    const path = allowedPath(input);
    const state = await readForCheckpoint(scope, path);
    return { path, exists: state.kind === "file", currentContent: state.kind === "file" ? state.bytes.toString("utf8") : "" };
  }));
}

export async function loadHostedWorkspace(scope: HostedCheckpointScope, workspaceRoot: string) {
  const files: EditorFile[] = [];
  const directories: string[] = [];
  let bytes = 0;
  let visited = 0;
  async function visit(relative: string, depth: number) {
    if (depth > 8) return;
    for (const entry of await readdir(path.join(/* turbopackIgnore: true */ scope.root, relative), { withFileTypes: true })) {
      if (++visited > maxEntries || files.length >= 80 || bytes >= maxBytes) break;
      if (isProtectedName(entry.name) || skippedDirectories.has(entry.name)) continue;
      const child = relative ? `${relative}/${entry.name}` : entry.name;
      try {
        allowedPath(child);
        const stats = await lstat(path.join(/* turbopackIgnore: true */ scope.root, child));
        if (stats.isDirectory()) {
          directories.push(child);
          await visit(child, depth + 1);
        } else if (stats.isFile() && stats.nlink === 1 && stats.size <= maxFileBytes && bytes + stats.size <= maxBytes) {
          const state = await readForCheckpoint(scope, child);
          if (state.kind !== "file") continue;
          const content = state.bytes.toString("utf8");
          if (content.includes("\0") || !Buffer.from(content).equals(state.bytes)) continue;
          const file = editorFileSchema.safeParse({ path: child, language: hostedFileLanguage(child), content, version: 1 });
          if (!file.success) continue;
          files.push(file.data);
          bytes += state.bytes.length;
        }
      } catch (error) {
        if (!(error instanceof HostedWorkspaceInputError)) throw error;
      }
    }
  }
  await visit("", 0);
  return {
    enabled: true,
    label: process.env.FUSION_WORKSPACE_LABEL?.trim() || "Hosted workspace",
    workspaceRoot,
    files,
    directories,
    git: { repository: false, branch: null },
    hostedCheckpoints: await scope.list(),
  };
}

function hostedFileLanguage(file: string) {
  const byExtension: Record<string, string> = {
    css: "css", go: "go", html: "html", js: "javascript", json: "json",
    jsx: "javascript", md: "markdown", py: "python", rs: "rust", sh: "shell",
    ts: "typescript", tsx: "typescript", yaml: "yaml", yml: "yaml",
  };
  return byExtension[path.extname(file).slice(1).toLowerCase()] ?? "plaintext";
}

let store: Promise<HostedCheckpointStore> | undefined;

export async function hostedWorkspaceStore() {
  const root = process.env.FUSION_WORKSPACE_ROOT;
  if (!root) throw new Error("The hosted workspace is not configured.");
  return store ??= realpath(/* turbopackIgnore: true */ root).then((resolved) => new HostedCheckpointStore(resolved));
}
