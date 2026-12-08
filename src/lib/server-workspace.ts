import path from "node:path";
import { realpath } from "node:fs/promises";
import type { EditorFile } from "@/lib/editor-types";
import {
  fusionFilesystem,
  fusionWorkspaceRoot,
  hasHostedWorkspaceStore,
  serverWorkspaceEnabled,
} from "@/mastra/workspace";
import { safeWorkspaceRoot } from "@/lib/workspace-root";

const IGNORED = new Set([
  ".fusion-hosted-v1",
  ".agents",
  ".codex",
  ".git",
  ".next",
  ".turbo",
  "dist",
  "build",
  "coverage",
  "node_modules",
]);
const MAX_FILES = 80;
const MAX_DIRECTORIES = 400;
const MAX_FILE_BYTES = 250_000;
const MAX_TOTAL_BYTES = 1_500_000;
const MAX_DEPTH = 8;

function safePath(input: string) {
  const normalized = input
    .trim()
    .replaceAll("\\", "/")
    .replace(/^\.\//, "")
    .replace(/\/+$/, "");
  const segments = normalized.split("/");
  if (
    !normalized ||
    normalized.startsWith("/") ||
    normalized.includes("\0") ||
    segments.some((segment) => !segment || segment === "." || segment === ".." || segment.toLowerCase() === ".fusion-hosted-v1")
  ) {
    throw new Error("Workspace paths must be relative and remain inside the configured root.");
  }
  return normalized;
}

function languageForPath(filePath: string) {
  const extension = path.extname(filePath).slice(1).toLowerCase();
  const languages: Record<string, string> = {
    css: "css", go: "go", html: "html", js: "javascript", json: "json",
    jsx: "javascript", md: "markdown", py: "python", rs: "rust", sh: "shell",
    ts: "typescript", tsx: "typescript", yaml: "yaml", yml: "yaml",
  };
  return languages[extension] ?? "plaintext";
}

async function collectWorkspaceFiles(
  workspaceRoot: string,
  directory = ".",
  depth = 0,
  files: string[] = [],
  directories: string[] = [],
): Promise<string[]> {
  if (depth > MAX_DEPTH || files.length >= MAX_FILES) return files;

  const targetDirectory = workspaceRoot === "."
    ? directory
    : directory === "."
      ? workspaceRoot
      : `${workspaceRoot}/${directory}`;
  const entries = await fusionFilesystem.readdir(targetDirectory);
  for (const entry of entries) {
    if (files.length >= MAX_FILES) break;
    if (IGNORED.has(entry.name.toLowerCase())) continue;

    const relativePath = directory === "." ? entry.name : `${directory}/${entry.name}`;
    if (entry.type === "directory") {
      if (directories.length < MAX_DIRECTORIES) {
        directories.push(relativePath.replaceAll("\\", "/"));
      }
      await collectWorkspaceFiles(workspaceRoot, relativePath, depth + 1, files, directories);
    } else {
      files.push(relativePath.replaceAll("\\", "/"));
    }
  }

  return files;
}

async function resolvedServerWorkspaceRoot(input?: string) {
  if (!serverWorkspaceEnabled()) throw new Error("The server workspace is not configured.");
  if (hasHostedWorkspaceStore()) throw new Error("This volume requires authenticated hosted workspace access.");
  const relativeRoot = safeWorkspaceRoot(input);
  const [baseRoot, selectedRoot] = await Promise.all([
    realpath(fusionWorkspaceRoot),
    realpath(path.resolve(fusionWorkspaceRoot, relativeRoot)),
  ]);
  if (selectedRoot !== baseRoot && !selectedRoot.startsWith(`${baseRoot}${path.sep}`)) {
    throw new Error("The selected workspace root escaped the configured workspace.");
  }
  return { relativeRoot, selectedRoot };
}

function rootedPath(workspaceRoot: string, input: string) {
  const relative = safePath(input);
  return workspaceRoot === "." ? relative : `${workspaceRoot}/${relative}`;
}

export async function loadServerWorkspace(workspaceRootInput = ".") {
  if (!serverWorkspaceEnabled()) {
    return { enabled: false, label: "Not configured", files: [] as EditorFile[] };
  }
  await fusionFilesystem.init();
  const { relativeRoot, selectedRoot } = await resolvedServerWorkspaceRoot(workspaceRootInput);
  const gitPath = relativeRoot === "." ? ".git" : `${relativeRoot}/.git`;
  const gitRepository = await fusionFilesystem.exists(gitPath);
  let gitBranch: string | null = null;
  if (gitRepository) {
    try {
      const head = await fusionFilesystem.readFile(`${gitPath}/HEAD`, { encoding: "utf8" });
      if (typeof head === "string") {
        const normalizedHead = head.trim();
        gitBranch = normalizedHead.startsWith("ref: refs/heads/")
          ? normalizedHead.slice("ref: refs/heads/".length)
          : normalizedHead.slice(0, 12) || null;
      }
    } catch {
      // Worktrees and unusual Git layouts can expose .git without a readable HEAD.
    }
  }
  const directories: string[] = [];
  const candidates = await collectWorkspaceFiles(relativeRoot, ".", 0, [], directories);
  const files: EditorFile[] = [];
  let totalBytes = 0;

  for (const candidate of candidates) {
    const filePath = safePath(candidate);
    const targetPath = rootedPath(relativeRoot, filePath);
    const stat = await fusionFilesystem.stat(targetPath);
    if (stat.size > MAX_FILE_BYTES || totalBytes + stat.size > MAX_TOTAL_BYTES) continue;
    const content = await fusionFilesystem.readFile(targetPath, { encoding: "utf8" });
    if (typeof content !== "string" || content.includes("\0")) continue;
    files.push({ path: filePath, language: languageForPath(filePath), content, version: 1 });
    totalBytes += stat.size;
  }

  return {
    enabled: true,
    label: mountedWorkspaceLabel(selectedRoot, relativeRoot),
    workspaceRoot: relativeRoot,
    files,
    directories,
    git: { repository: gitRepository, branch: gitBranch },
  };
}

/**
 * The operator-facing name for a mounted workspace.
 *
 * `FUSION_WORKSPACE_LABEL` is documented in the deploy manifests and was
 * already honored by the Memory Vault surface, but the workspace surface used
 * the directory basename — so the same mount appeared under two different names
 * depending on where you looked. A managed worktree keeps its own directory
 * name, since that is what distinguishes it from the base repository.
 */
export function mountedWorkspaceLabel(selectedRoot: string, relativeRoot: string) {
  if (relativeRoot !== ".") return path.basename(selectedRoot) || "worktree";
  return process.env.FUSION_WORKSPACE_LABEL?.trim() || path.basename(selectedRoot) || "server workspace";
}

export async function writeServerWorkspaceFile(file: EditorFile, overwrite: boolean, workspaceRootInput = ".") {
  if (!serverWorkspaceEnabled()) throw new Error("The server workspace is not configured.");
  const { relativeRoot } = await resolvedServerWorkspaceRoot(workspaceRootInput);
  const filePath = rootedPath(relativeRoot, file.path);
  await fusionFilesystem.init();
  await fusionFilesystem.writeFile(filePath, file.content, {
    recursive: true,
    overwrite,
  });
  return { path: filePath, saved: true };
}

export async function readServerWorkspaceFileSnapshots(
  paths: readonly string[],
  workspaceRootInput = ".",
) {
  if (!serverWorkspaceEnabled()) throw new Error("The server workspace is not configured.");
  await fusionFilesystem.init();
  const { relativeRoot } = await resolvedServerWorkspaceRoot(workspaceRootInput);
  return Promise.all(paths.map(async (input) => {
    const relativePath = safePath(input);
    const filePath = rootedPath(relativeRoot, relativePath);
    const exists = await fusionFilesystem.exists(filePath);
    if (!exists) return { path: relativePath, exists: false, currentContent: "" };
    const currentContent = await fusionFilesystem.readFile(filePath, { encoding: "utf8" });
    return { path: relativePath, exists: true, currentContent: currentContent.toString() };
  }));
}

export async function writeServerWorkspaceFilesAtomically(
  changes: Array<{ file: EditorFile; overwrite: boolean; expectedContent?: string }>,
  workspaceRootInput = ".",
) {
  if (!serverWorkspaceEnabled()) throw new Error("The server workspace is not configured.");
  if (changes.length < 1 || changes.length > MAX_FILES) {
    throw new Error(`A workspace bundle must contain between 1 and ${MAX_FILES} files.`);
  }
  await fusionFilesystem.init();
  const { relativeRoot } = await resolvedServerWorkspaceRoot(workspaceRootInput);

  const transactionId = globalThis.crypto.randomUUID().replaceAll("-", "").slice(0, 16);
  const prepared = changes.map((change, index) => {
    const relativePath = safePath(change.file.path);
    const filePath = rootedPath(relativeRoot, relativePath);
    const parent = path.posix.dirname(filePath);
    const name = path.posix.basename(filePath);
    const prefix = parent === "." ? "" : `${parent}/`;
    return {
      ...change,
      relativePath,
      filePath,
      stagedPath: `${prefix}.${name}.fusion-${transactionId}-${index}.stage`,
      backupPath: `${prefix}.${name}.fusion-${transactionId}-${index}.backup`,
      commitAttempted: false,
    };
  });
  if (new Set(prepared.map((change) => change.filePath)).size !== prepared.length) {
    throw new Error("A workspace bundle cannot contain the same path more than once.");
  }

  try {
    for (const change of prepared) {
      const exists = await fusionFilesystem.exists(change.filePath);
      if (change.overwrite && !exists) throw new Error(`${change.filePath} no longer exists. Refresh the workspace before applying this bundle.`);
      if (!change.overwrite && exists) throw new Error(`${change.filePath} now exists. Refresh the workspace before applying this bundle.`);
      if (change.overwrite && change.expectedContent !== undefined) {
        const currentContent = await fusionFilesystem.readFile(change.filePath, { encoding: "utf8" });
        if (currentContent.toString() !== change.expectedContent) {
          throw new Error(`${change.filePath} changed after Fusion prepared the review. Refresh before applying this bundle.`);
        }
      }
      const parent = path.posix.dirname(change.filePath);
      if (parent !== ".") await fusionFilesystem.mkdir(parent, { recursive: true });
      await fusionFilesystem.writeFile(change.stagedPath, change.file.content, { recursive: true, overwrite: false });
      if (exists) await fusionFilesystem.copyFile(change.filePath, change.backupPath, { overwrite: false });
    }

    for (const change of prepared) {
      const exists = await fusionFilesystem.exists(change.filePath);
      if (change.overwrite && !exists) throw new Error(`${change.filePath} disappeared before the bundle could commit.`);
      if (!change.overwrite && exists) throw new Error(`${change.filePath} appeared before the bundle could commit.`);
      if (change.overwrite && change.expectedContent !== undefined) {
        const currentContent = await fusionFilesystem.readFile(change.filePath, { encoding: "utf8" });
        if (currentContent.toString() !== change.expectedContent) throw new Error(`${change.filePath} changed before the bundle could commit.`);
      }
      change.commitAttempted = true;
      await fusionFilesystem.moveFile(change.stagedPath, change.filePath, { overwrite: change.overwrite });
    }
  } catch (error) {
    for (const change of [...prepared].reverse()) {
      try {
        const backupExists = await fusionFilesystem.exists(change.backupPath);
        if (backupExists) {
          if (await fusionFilesystem.exists(change.filePath)) await fusionFilesystem.deleteFile(change.filePath, { force: true });
          await fusionFilesystem.moveFile(change.backupPath, change.filePath, { overwrite: true });
        } else if (!change.overwrite && change.commitAttempted && await fusionFilesystem.exists(change.filePath)) {
          await fusionFilesystem.deleteFile(change.filePath, { force: true });
        }
      } catch {
        // Continue restoring the remaining files and report the original failure.
      }
    }
    throw error;
  } finally {
    for (const change of prepared) {
      await fusionFilesystem.deleteFile(change.stagedPath, { force: true }).catch(() => undefined);
      await fusionFilesystem.deleteFile(change.backupPath, { force: true }).catch(() => undefined);
    }
  }

  return { saved: true, paths: prepared.map((change) => change.relativePath), atomic: true };
}

export async function createServerWorkspaceDirectory(inputPath: string, workspaceRootInput = ".") {
  if (!serverWorkspaceEnabled()) throw new Error("The server workspace is not configured.");
  const { relativeRoot } = await resolvedServerWorkspaceRoot(workspaceRootInput);
  const relativePath = safePath(inputPath);
  const directoryPath = rootedPath(relativeRoot, relativePath);
  await fusionFilesystem.init();
  if (await fusionFilesystem.exists(directoryPath)) {
    throw new Error("That workspace path already exists.");
  }
  await fusionFilesystem.mkdir(directoryPath, { recursive: true });
  return { path: relativePath, created: true };
}

export async function renameServerWorkspacePath(sourceInput: string, destinationInput: string, workspaceRootInput = ".") {
  if (!serverWorkspaceEnabled()) throw new Error("The server workspace is not configured.");
  const { relativeRoot } = await resolvedServerWorkspaceRoot(workspaceRootInput);
  const relativeSource = safePath(sourceInput);
  const relativeDestination = safePath(destinationInput);
  if (relativeSource === relativeDestination) return { source: relativeSource, path: relativeDestination, renamed: false };
  if (relativeDestination.startsWith(`${relativeSource}/`)) {
    throw new Error("A folder cannot be moved inside itself.");
  }
  const source = rootedPath(relativeRoot, relativeSource);
  const destination = rootedPath(relativeRoot, relativeDestination);
  await fusionFilesystem.init();
  if (!(await fusionFilesystem.exists(source))) throw new Error("The workspace path no longer exists.");
  if (await fusionFilesystem.exists(destination)) throw new Error("That workspace path already exists.");
  await fusionFilesystem.moveFile(source, destination, { overwrite: false });
  return { source: relativeSource, path: relativeDestination, renamed: true };
}

export async function deleteServerWorkspacePath(
  inputPath: string,
  expectedKind: "file" | "directory",
  recursive: boolean,
  workspaceRootInput = ".",
) {
  if (!serverWorkspaceEnabled()) throw new Error("The server workspace is not configured.");
  const { relativeRoot } = await resolvedServerWorkspaceRoot(workspaceRootInput);
  const relativePath = safePath(inputPath);
  if (relativePath.split("/").includes(".git")) {
    throw new Error("Fusion will not delete repository metadata through the workspace explorer.");
  }
  const target = rootedPath(relativeRoot, relativePath);
  await fusionFilesystem.init();
  const current = await fusionFilesystem.stat(target);
  if (current.type !== expectedKind) {
    throw new Error(`The workspace path is a ${current.type}, not a ${expectedKind}. Refresh before deleting it.`);
  }
  if (current.type === "directory") {
    await fusionFilesystem.rmdir(target, { recursive, force: false });
  } else {
    await fusionFilesystem.deleteFile(target, { force: false });
  }
  return { path: relativePath, kind: current.type, deleted: true, recursive: current.type === "directory" && recursive };
}
