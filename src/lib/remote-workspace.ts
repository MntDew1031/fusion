import "server-only";

import path from "node:path";
import type { Attributes, Client, FileEntryWithStats, SFTPWrapper } from "ssh2";
import type { EditorFile } from "@/lib/editor-types";
import type { StoredServerConnection } from "@/lib/server-connections";
import { validatedTerminalCommand } from "@/lib/terminal-policy";
import { getSftp, remotePath, sftpRealpath, withSshClient } from "@/lib/ssh-client";
import { safeWorkspaceRoot } from "@/lib/workspace-root";

const IGNORED = new Set([".git", ".next", ".turbo", "build", "coverage", "dist", "node_modules"]);
const MAX_FILES = 80;
const MAX_DIRECTORIES = 400;
const MAX_FILE_BYTES = 250_000;
const MAX_TOTAL_BYTES = 1_500_000;
const MAX_DEPTH = 8;

function safeRelativePath(input: string) {
  const normalized = input.trim().replaceAll("\\", "/").replace(/^\.\//, "").replace(/\/+$/, "");
  if (!normalized || normalized.startsWith("/") || normalized.includes("\0") || normalized.split("/").some((segment) => !segment || segment === "." || segment === "..")) {
    throw new Error("Remote workspace paths must remain inside the configured root.");
  }
  return normalized;
}

function languageForPath(filePath: string) {
  const extension = path.posix.extname(filePath).slice(1).toLowerCase();
  const languages: Record<string, string> = {
    css: "css", go: "go", html: "html", js: "javascript", json: "json", jsx: "javascript",
    md: "markdown", py: "python", rs: "rust", sh: "shell", ts: "typescript", tsx: "typescript",
    yaml: "yaml", yml: "yaml",
  };
  return languages[extension] ?? "plaintext";
}

function readdir(sftp: SFTPWrapper, target: string) {
  return new Promise<FileEntryWithStats[]>((resolve, reject) => sftp.readdir(target, (error, list) => error ? reject(error) : resolve(list)));
}

function readFile(sftp: SFTPWrapper, target: string) {
  return new Promise<Buffer>((resolve, reject) => sftp.readFile(target, (error, data) => error ? reject(error) : resolve(data)));
}

function stat(sftp: SFTPWrapper, target: string) {
  return new Promise<Attributes>((resolve, reject) => sftp.stat(target, (error, attributes) => error ? reject(error) : resolve(attributes)));
}

function writeFile(sftp: SFTPWrapper, target: string, content: string | Buffer) {
  return new Promise<void>((resolve, reject) => sftp.writeFile(target, content, { encoding: "utf8", mode: 0o600 }, (error) => error ? reject(error) : resolve()));
}

function unlink(sftp: SFTPWrapper, target: string) {
  return new Promise<void>((resolve, reject) => sftp.unlink(target, (error) => error ? reject(error) : resolve()));
}

function rmdir(sftp: SFTPWrapper, target: string) {
  return new Promise<void>((resolve, reject) => sftp.rmdir(target, (error) => error ? reject(error) : resolve()));
}

async function pathExists(sftp: SFTPWrapper, target: string) {
  try { await stat(sftp, target); return true; }
  catch { return false; }
}

function mkdir(sftp: SFTPWrapper, target: string) {
  return new Promise<void>((resolve, reject) => sftp.mkdir(target, { mode: 0o700 }, (error) => error ? reject(error) : resolve()));
}

function rename(sftp: SFTPWrapper, source: string, destination: string) {
  return new Promise<void>((resolve, reject) => sftp.rename(source, destination, (error) => error ? reject(error) : resolve()));
}

function assertInsideRoot(root: string, target: string) {
  if (target !== root && !target.startsWith(`${root}/`)) throw new Error("Remote path escaped the configured workspace root.");
}

async function resolvedRemoteWorkspaceRoot(sftp: SFTPWrapper, connection: StoredServerConnection, input?: string) {
  const baseRoot = await sftpRealpath(sftp, connection.rootPath);
  const relativeRoot = safeWorkspaceRoot(input);
  const root = relativeRoot === "." ? baseRoot : await sftpRealpath(sftp, remotePath(baseRoot, relativeRoot));
  assertInsideRoot(baseRoot, root);
  return { relativeRoot, root };
}

async function mkdirRecursive(sftp: SFTPWrapper, root: string, relative: string) {
  const segments = safeRelativePath(relative).split("/");
  let current = root;
  for (const segment of segments) {
    current = path.posix.join(current, segment);
    try {
      await stat(sftp, current);
      assertInsideRoot(root, await sftpRealpath(sftp, current));
    } catch (error) {
      if (error instanceof Error && /escaped the configured workspace root/.test(error.message)) throw error;
      await mkdir(sftp, current);
    }
  }
}

async function collectRemoteFiles(
  sftp: SFTPWrapper,
  root: string,
  directory = ".",
  depth = 0,
  files: string[] = [],
  directories: string[] = [],
) {
  if (depth > MAX_DEPTH || files.length >= MAX_FILES) return files;
  const entries = await readdir(sftp, remotePath(root, directory));
  for (const entry of entries) {
    if (files.length >= MAX_FILES) break;
    if (IGNORED.has(entry.filename) || entry.filename === "." || entry.filename === "..") continue;
    const relative = directory === "." ? entry.filename : `${directory}/${entry.filename}`;
    if (entry.attrs.isDirectory()) {
      if (directories.length < MAX_DIRECTORIES) directories.push(relative);
      await collectRemoteFiles(sftp, root, relative, depth + 1, files, directories);
    } else if (entry.attrs.isFile()) files.push(relative);
  }
  return files;
}

export async function loadRemoteWorkspace(connection: StoredServerConnection, workspaceRootInput = ".") {
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { relativeRoot, root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const rootEntries = await readdir(sftp, root);
    const gitRepository = rootEntries.some((entry) => entry.filename === ".git" && entry.attrs.isDirectory());
    let gitBranch: string | null = null;
    if (gitRepository) {
      try {
        const head = (await readFile(sftp, path.posix.join(root, ".git/HEAD"))).toString("utf8").trim();
        gitBranch = head.startsWith("ref: refs/heads/") ? head.slice("ref: refs/heads/".length) : head.slice(0, 12) || null;
      } catch { /* Unusual Git layouts can expose .git without a readable HEAD. */ }
    }
    const directories: string[] = [];
    const candidates = await collectRemoteFiles(sftp, root, ".", 0, [], directories);
    const files: EditorFile[] = [];
    let totalBytes = 0;
    for (const candidate of candidates) {
      const entry = await readdir(sftp, path.posix.dirname(remotePath(root, candidate)));
      const attrs = entry.find((item) => item.filename === path.posix.basename(candidate))?.attrs;
      if (!attrs || attrs.size > MAX_FILE_BYTES || totalBytes + attrs.size > MAX_TOTAL_BYTES) continue;
      const content = await readFile(sftp, remotePath(root, candidate));
      if (content.includes(0)) continue;
      files.push({ path: candidate, language: languageForPath(candidate), content: content.toString("utf8"), version: 1 });
      totalBytes += attrs.size;
    }
    return {
      enabled: true,
      connectionId: connection.id,
      connectionKind: "ssh" as const,
      workspaceRoot: relativeRoot,
      label: connection.label,
      mountLabel: `${connection.username}@${connection.host}:${root}`,
      files,
      directories,
      git: { repository: gitRepository, branch: gitBranch },
    };
  });
}

export async function writeRemoteWorkspaceFile(connection: StoredServerConnection, file: EditorFile, overwrite: boolean, workspaceRootInput = ".") {
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const relative = safeRelativePath(file.path);
    const parent = path.posix.dirname(relative);
    if (parent !== ".") await mkdirRecursive(sftp, root, parent);
    const target = remotePath(root, relative);
    assertInsideRoot(root, target);
    if (!overwrite) {
      try { await stat(sftp, target); throw new Error("That remote workspace path already exists."); }
      catch (error) { if (error instanceof Error && /already exists/.test(error.message)) throw error; }
    } else {
      try { assertInsideRoot(root, await sftpRealpath(sftp, target)); }
      catch (error) {
        if (error instanceof Error && /escaped the configured workspace root/.test(error.message)) throw error;
      }
    }
    await writeFile(sftp, target, file.content);
    return { path: relative, saved: true };
  });
}

export async function readRemoteWorkspaceFileSnapshots(
  connection: StoredServerConnection,
  paths: readonly string[],
  workspaceRootInput = ".",
) {
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const snapshots: Array<{ path: string; exists: boolean; currentContent: string }> = [];
    for (const input of paths) {
      const relative = safeRelativePath(input);
      const target = remotePath(root, relative);
      assertInsideRoot(root, target);
      const exists = await pathExists(sftp, target);
      if (!exists) {
        snapshots.push({ path: relative, exists: false, currentContent: "" });
        continue;
      }
      assertInsideRoot(root, await sftpRealpath(sftp, target));
      const currentContent = (await readFile(sftp, target)).toString("utf8");
      snapshots.push({ path: relative, exists: true, currentContent });
    }
    return snapshots;
  });
}

export async function writeRemoteWorkspaceFilesAtomically(
  connection: StoredServerConnection,
  changes: Array<{ file: EditorFile; overwrite: boolean; expectedContent?: string }>,
  workspaceRootInput = ".",
) {
  if (changes.length < 1 || changes.length > MAX_FILES) {
    throw new Error(`A workspace bundle must contain between 1 and ${MAX_FILES} files.`);
  }
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const transactionId = globalThis.crypto.randomUUID().replaceAll("-", "").slice(0, 16);
    const prepared = changes.map((change, index) => {
      const relative = safeRelativePath(change.file.path);
      const parent = path.posix.dirname(relative);
      const name = path.posix.basename(relative);
      const prefix = parent === "." ? "" : `${parent}/`;
      return {
        ...change,
        relative,
        target: remotePath(root, relative),
        staged: remotePath(root, `${prefix}.${name}.fusion-${transactionId}-${index}.stage`),
        backup: remotePath(root, `${prefix}.${name}.fusion-${transactionId}-${index}.backup`),
        commitAttempted: false,
      };
    });
    if (new Set(prepared.map((change) => change.relative)).size !== prepared.length) {
      throw new Error("A workspace bundle cannot contain the same path more than once.");
    }

    try {
      for (const change of prepared) {
        const parent = path.posix.dirname(change.relative);
        if (parent !== ".") await mkdirRecursive(sftp, root, parent);
        assertInsideRoot(root, change.target);
        assertInsideRoot(root, change.staged);
        assertInsideRoot(root, change.backup);
        const exists = await pathExists(sftp, change.target);
        if (change.overwrite && !exists) throw new Error(`${change.relative} no longer exists. Refresh the workspace before applying this bundle.`);
        if (!change.overwrite && exists) throw new Error(`${change.relative} now exists. Refresh the workspace before applying this bundle.`);
        if (exists) assertInsideRoot(root, await sftpRealpath(sftp, change.target));
        if (change.overwrite && change.expectedContent !== undefined) {
          const currentContent = (await readFile(sftp, change.target)).toString("utf8");
          if (currentContent !== change.expectedContent) {
            throw new Error(`${change.relative} changed after Fusion prepared the review. Refresh before applying this bundle.`);
          }
        }
        await writeFile(sftp, change.staged, change.file.content);
      }

      for (const change of prepared) {
        const exists = await pathExists(sftp, change.target);
        if (change.overwrite && !exists) throw new Error(`${change.relative} disappeared before the bundle could commit.`);
        if (!change.overwrite && exists) throw new Error(`${change.relative} appeared before the bundle could commit.`);
        if (change.overwrite && change.expectedContent !== undefined) {
          const currentContent = (await readFile(sftp, change.target)).toString("utf8");
          if (currentContent !== change.expectedContent) throw new Error(`${change.relative} changed before the bundle could commit.`);
        }
        if (change.overwrite) {
          await rename(sftp, change.target, change.backup);
        }
        change.commitAttempted = true;
        await rename(sftp, change.staged, change.target);
      }
    } catch (error) {
      for (const change of [...prepared].reverse()) {
        try {
          const backupExists = await pathExists(sftp, change.backup);
          if (backupExists) {
            if (await pathExists(sftp, change.target)) await unlink(sftp, change.target);
            await rename(sftp, change.backup, change.target);
          } else if (!change.overwrite && change.commitAttempted && await pathExists(sftp, change.target)) {
            await unlink(sftp, change.target);
          }
        } catch {
          // Continue restoring the remaining files and report the original failure.
        }
      }
      throw error;
    } finally {
      for (const change of prepared) {
        if (await pathExists(sftp, change.staged).catch(() => false)) await unlink(sftp, change.staged).catch(() => undefined);
        if (await pathExists(sftp, change.backup).catch(() => false)) await unlink(sftp, change.backup).catch(() => undefined);
      }
    }

    return { saved: true, paths: prepared.map((change) => change.relative), atomic: true };
  });
}

export async function createRemoteWorkspaceDirectory(connection: StoredServerConnection, input: string, workspaceRootInput = ".") {
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const relative = safeRelativePath(input);
    try { await stat(sftp, remotePath(root, relative)); throw new Error("That remote workspace path already exists."); }
    catch (error) { if (error instanceof Error && /already exists/.test(error.message)) throw error; }
    await mkdirRecursive(sftp, root, relative);
    return { path: relative, created: true };
  });
}

export async function renameRemoteWorkspacePath(connection: StoredServerConnection, sourceInput: string, destinationInput: string, workspaceRootInput = ".") {
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const source = safeRelativePath(sourceInput);
    const destination = safeRelativePath(destinationInput);
    const realSource = await sftpRealpath(sftp, remotePath(root, source));
    assertInsideRoot(root, realSource);
    const destinationParent = path.posix.dirname(destination);
    if (destinationParent !== ".") await mkdirRecursive(sftp, root, destinationParent);
    await rename(sftp, realSource, remotePath(root, destination));
    return { source, path: destination, renamed: true };
  });
}

async function deleteRemoteDirectory(
  sftp: SFTPWrapper,
  root: string,
  target: string,
  recursive: boolean,
  budget: { remaining: number },
): Promise<void> {
  if (!recursive) {
    await rmdir(sftp, target);
    return;
  }
  const entries = await readdir(sftp, target);
  for (const entry of entries) {
    if (entry.filename === "." || entry.filename === "..") continue;
    budget.remaining -= 1;
    if (budget.remaining < 0) throw new Error("The remote delete exceeds Fusion's 500-entry safety limit.");
    const child = path.posix.join(target, entry.filename);
    assertInsideRoot(root, child);
    if (entry.attrs.isDirectory()) await deleteRemoteDirectory(sftp, root, child, true, budget);
    else await unlink(sftp, child);
  }
  await rmdir(sftp, target);
}

export async function deleteRemoteWorkspacePath(
  connection: StoredServerConnection,
  inputPath: string,
  expectedKind: "file" | "directory",
  recursive: boolean,
  workspaceRootInput = ".",
) {
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const relative = safeRelativePath(inputPath);
    if (relative.split("/").includes(".git")) {
      throw new Error("Fusion will not delete repository metadata through the workspace explorer.");
    }
    const target = remotePath(root, relative);
    assertInsideRoot(root, target);
    const current = await stat(sftp, target);
    const fileType = current.mode & 0o170000;
    const kind = fileType === 0o040000 ? "directory" : fileType === 0o100000 ? "file" : null;
    if (!kind) throw new Error("Fusion can only delete regular workspace files or directories.");
    if (kind !== expectedKind) {
      throw new Error(`The remote workspace path is a ${kind}, not a ${expectedKind}. Refresh before deleting it.`);
    }
    if (kind === "directory") {
      await deleteRemoteDirectory(sftp, root, target, recursive, { remaining: 500 });
    } else {
      await unlink(sftp, target);
    }
    return { path: relative, kind, deleted: true, recursive: kind === "directory" && recursive };
  });
}

function shellQuote(value: string) {
  return `'${value.replaceAll("'", `'"'"'`)}'`;
}

function execRemote(client: Client, command: string, cwd: string) {
  return new Promise<{ command: string; exitCode: number; stdout: string; stderr: string }>((resolve, reject) => {
    client.exec(`cd ${shellQuote(cwd)} && ${command}`, (error, stream) => {
      if (error) { reject(error); return; }
      let stdout = "";
      let stderr = "";
      let exitCode = 1;
      stream.on("data", (chunk: Buffer) => { if (stdout.length < 512_000) stdout += chunk.toString("utf8"); });
      stream.stderr.on("data", (chunk: Buffer) => { if (stderr.length < 512_000) stderr += chunk.toString("utf8"); });
      stream.on("exit", (code: number | null) => { exitCode = code ?? 1; });
      stream.on("close", () => resolve({ command, exitCode, stdout, stderr }));
    });
  });
}

export async function runRemoteTerminalCommand(connection: StoredServerConnection, commandLine: string, cwd = ".", workspaceRootInput = ".") {
  const { executable, args } = validatedTerminalCommand(commandLine);
  const relativeCwd = cwd === "." ? "." : safeRelativePath(cwd);
  const command = [executable, ...args].map(shellQuote).join(" ");
  return withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const { root } = await resolvedRemoteWorkspaceRoot(sftp, connection, workspaceRootInput);
    const resolvedCwd = await sftpRealpath(sftp, remotePath(root, relativeCwd));
    assertInsideRoot(root, resolvedCwd);
    return execRemote(client, command, resolvedCwd);
  });
}
