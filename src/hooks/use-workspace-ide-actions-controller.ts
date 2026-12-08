"use client";

import type { OnMount } from "@monaco-editor/react";
import {
  useCallback,
  useEffect,
  useMemo,
  type ChangeEvent,
  type Dispatch,
  type RefObject,
  type SetStateAction,
} from "react";
import type { WorkspaceFileDialogHostHandle } from "@/components/workspace/workspace-file-dialog-host";
import type {
  WorkspaceUploadDialogHostHandle,
  WorkspaceUploadPreview,
} from "@/components/workspace/workspace-upload-dialog-host";
import {
  directoryAncestors,
  languageForPath,
  normalizedWorkspacePath,
  parentDirectory,
  type WorkspaceTreeSelection,
} from "@/components/workspace/ide-workspace-utils";
import type { ServerWorkspaceDescriptor } from "@/hooks/use-workspace-connection-controller";
import type { WorkspaceCheckpoint } from "@/hooks/use-workspace-recovery-controller";
import type { DocumentCloseProjection } from "@/hooks/use-workspace-document-controller";
import type { EditorFile, EditorSnapshot, FileChange } from "@/lib/editor-types";
import type { EditorProblem } from "@/lib/editor-problems";
import type { WorkspacePreference } from "@/lib/workspace-config";
import { setWorkspacePaneOpen, type WorkspaceLayout } from "@/lib/workspace-layout";

type ActiveMobilePane = "ide" | "chat" | "browser" | "ide-secondary" | "chat-secondary";
type CaptureCheckpoint = (
  label: string,
  source: WorkspaceCheckpoint["source"],
  files: readonly EditorFile[],
  activePath: string,
) => WorkspaceCheckpoint | undefined;

interface WorkspaceIdeActionsControllerOptions {
  readonly files: readonly EditorFile[];
  readonly activePath: string;
  readonly activeFile: EditorFile;
  readonly hasActiveFile: boolean;
  readonly problems: readonly EditorProblem[];
  readonly availableWorkspaceFolders: readonly string[];
  readonly workspaceFolders: readonly string[];
  readonly selectedFolder: string;
  readonly selectedTreeEntry: WorkspaceTreeSelection;
  readonly workspacePreference: WorkspacePreference;
  readonly serverWorkspace: ServerWorkspaceDescriptor;
  readonly editorRef: RefObject<Parameters<OnMount>[0] | null>;
  readonly pendingProblemRef: RefObject<EditorProblem | null>;
  readonly fileDialogRef: RefObject<WorkspaceFileDialogHostHandle | null>;
  readonly uploadDialogRef: RefObject<WorkspaceUploadDialogHostHandle | null>;
  readonly setFiles: Dispatch<SetStateAction<EditorFile[]>>;
  readonly setActivePath: Dispatch<SetStateAction<string>>;
  readonly setOpenPaths: Dispatch<SetStateAction<string[]>>;
  readonly setWorkspaceFolders: Dispatch<SetStateAction<string[]>>;
  readonly setExpandedFolders: Dispatch<SetStateAction<string[]>>;
  readonly setSelectedFolder: Dispatch<SetStateAction<string>>;
  readonly setSelectedTreeEntry: Dispatch<SetStateAction<WorkspaceTreeSelection>>;
  readonly setActiveView: (view: "chat") => void;
  readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
  readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly setActiveMobilePane: Dispatch<SetStateAction<ActiveMobilePane>>;
  readonly setProblemsOpen: Dispatch<SetStateAction<boolean>>;
  readonly setTerminalOpen: Dispatch<SetStateAction<boolean>>;
  readonly setCursor: Dispatch<SetStateAction<{ line: number; column: number }>>;
  readonly openDocument: (path: string) => void;
  readonly closeDocument: (path: string) => DocumentCloseProjection;
  readonly updateDocument: (path: string, content: string) => void;
  readonly configureWorkspaceMonaco: (monaco: Parameters<OnMount>[1]) => void;
  readonly writeServerFile: (file: EditorFile, overwrite: boolean) => Promise<void>;
  readonly writeServerFileBundle: (
    changes: readonly FileChange[],
    expectedByPath?: ReadonlyMap<string, string>,
  ) => Promise<string | null>;
  readonly writeServerFolder: (path: string) => Promise<void>;
  readonly renameServerPath: (path: string, newPath: string) => Promise<void>;
  readonly deleteServerPath: (path: string, kind: "file" | "directory", recursive: boolean) => Promise<void>;
  readonly loadServerWorkspaceSnapshot: () => Promise<unknown>;
  readonly captureCheckpoint: CaptureCheckpoint;
  readonly recordActivity: (amount?: number) => void;
  readonly showNotice: (message: string) => void;
  readonly synchronizeFiles: (files: EditorFile[]) => void;
  readonly synchronizeActivePath: (path: string) => void;
  readonly synchronizeSelection: (selection: EditorSnapshot["selection"]) => void;
}

export function useWorkspaceIdeActionsController({
  files,
  activePath,
  activeFile,
  hasActiveFile,
  problems,
  availableWorkspaceFolders,
  workspaceFolders,
  selectedFolder,
  selectedTreeEntry,
  workspacePreference,
  serverWorkspace,
  editorRef,
  pendingProblemRef,
  fileDialogRef,
  uploadDialogRef,
  setFiles,
  setActivePath,
  setOpenPaths,
  setWorkspaceFolders,
  setExpandedFolders,
  setSelectedFolder,
  setSelectedTreeEntry,
  setActiveView,
  setIdeOpen,
  setWorkspaceLayout,
  setActiveMobilePane,
  setProblemsOpen,
  setTerminalOpen,
  setCursor,
  openDocument,
  closeDocument,
  updateDocument,
  configureWorkspaceMonaco,
  writeServerFile,
  writeServerFileBundle,
  writeServerFolder,
  renameServerPath,
  deleteServerPath,
  loadServerWorkspaceSnapshot,
  captureCheckpoint,
  recordActivity,
  showNotice,
  synchronizeFiles,
  synchronizeActivePath,
  synchronizeSelection,
}: WorkspaceIdeActionsControllerOptions) {
  const problemCounts = useMemo(() => ({
    errors: problems.filter((problem) => problem.severity === "error").length,
    warnings: problems.filter((problem) => problem.severity === "warning").length,
    total: problems.length,
  }), [problems]);

  const openFile = useCallback((path: string) => {
    openDocument(path);
    setSelectedTreeEntry({ kind: "file", path });
    const parent = parentDirectory(path);
    setSelectedFolder(parent);
    if (parent) {
      setExpandedFolders((current) => [
        ...new Set([...current, ...directoryAncestors(`${parent}/placeholder`)]),
      ]);
    }
  }, [openDocument, setExpandedFolders, setSelectedFolder, setSelectedTreeEntry]);

  const openProblemsPanel = useCallback(() => {
    setActiveView("chat");
    setIdeOpen(true);
    setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    setActiveMobilePane("ide");
    setTerminalOpen(false);
    setProblemsOpen(true);
  }, [setActiveMobilePane, setActiveView, setIdeOpen, setProblemsOpen, setTerminalOpen, setWorkspaceLayout]);

  const openProblem = useCallback((problem: EditorProblem) => {
    if (activePath === problem.path && editorRef.current) {
      editorRef.current.setSelection({
        startLineNumber: problem.line,
        startColumn: problem.column,
        endLineNumber: problem.endLine,
        endColumn: problem.endColumn,
      });
      editorRef.current.revealLineInCenter(problem.line);
      editorRef.current.focus();
      return;
    }
    pendingProblemRef.current = problem;
    openFile(problem.path);
  }, [activePath, editorRef, openFile, pendingProblemRef]);

  const openDirectTerminal = useCallback(() => {
    setActiveView("chat");
    setIdeOpen(true);
    setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    setActiveMobilePane("ide");
    setProblemsOpen(false);
    setTerminalOpen(true);
  }, [setActiveMobilePane, setActiveView, setIdeOpen, setProblemsOpen, setTerminalOpen, setWorkspaceLayout]);

  const toggleDirectTerminal = useCallback(() => {
    setProblemsOpen(false);
    setTerminalOpen((open) => !open);
  }, [setProblemsOpen, setTerminalOpen]);

  const toggleFolder = useCallback((path: string) => {
    setSelectedTreeEntry({ kind: "directory", path });
    setSelectedFolder(path);
    setExpandedFolders((current) => current.includes(path)
      ? current.filter((directory) => directory !== path)
      : [...current, path]);
  }, [setExpandedFolders, setSelectedFolder, setSelectedTreeEntry]);

  const beginRename = useCallback(() => {
    if (!selectedTreeEntry.path) return;
    fileDialogRef.current?.openRename(selectedTreeEntry);
  }, [fileDialogRef, selectedTreeEntry]);

  const beginDelete = useCallback(() => {
    if (!selectedTreeEntry.path) return;
    fileDialogRef.current?.openDelete(selectedTreeEntry);
  }, [fileDialogRef, selectedTreeEntry]);

  useEffect(() => {
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      const target = event.target;
      if (event.key !== "F2" || target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement) return;
      event.preventDefault();
      beginRename();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [beginRename]);

  const renameWorkspaceEntry = useCallback(async (target: WorkspaceTreeSelection, nextPath: string) => {
    const source = normalizedWorkspacePath(target.path);
    const destination = normalizedWorkspacePath(nextPath);
    if (!destination || destination.startsWith("/") || destination.split("/").includes("..")) {
      return "Use a relative path inside the active workspace.";
    }
    if (source === destination) return null;
    if (target.kind === "directory" && destination.startsWith(`${source}/`)) {
      return "A folder cannot be moved inside itself.";
    }
    if (files.some((file) => file.path === destination) || availableWorkspaceFolders.includes(destination)) {
      return "That workspace path already exists.";
    }

    const remap = (value: string) => value === source
      ? destination
      : value.startsWith(`${source}/`)
        ? `${destination}${value.slice(source.length)}`
        : value;

    try {
      if (workspacePreference.mode === "server") await renameServerPath(source, destination);
      const nextFiles = files.map((file) => {
        const path = remap(file.path);
        return path === file.path ? file : { ...file, path, language: languageForPath(path), version: file.version + 1 };
      });
      const nextActivePath = remap(activePath);
      setFiles(nextFiles);
      setWorkspaceFolders((current) => [...new Set(current.map(remap))]);
      setExpandedFolders((current) => [...new Set(current.map(remap))]);
      setOpenPaths((current) => [...new Set(current.map(remap))]);
      setActivePath(nextActivePath);
      setSelectedFolder(target.kind === "directory" ? destination : parentDirectory(destination));
      setSelectedTreeEntry({ kind: target.kind, path: destination });
      synchronizeFiles(nextFiles);
      synchronizeActivePath(nextActivePath);
      recordActivity();
      showNotice(`Renamed ${source} to ${destination}.`);
      return null;
    } catch (error) {
      return error instanceof Error ? error.message : "Workspace path could not be renamed.";
    }
  }, [activePath, availableWorkspaceFolders, files, recordActivity, renameServerPath, setActivePath, setExpandedFolders, setFiles, setOpenPaths, setSelectedFolder, setSelectedTreeEntry, setWorkspaceFolders, showNotice, synchronizeActivePath, synchronizeFiles, workspacePreference.mode]);

  const deleteWorkspaceEntry = useCallback(async (target: WorkspaceTreeSelection) => {
    const path = normalizedWorkspacePath(target.path);
    if (!path || path.startsWith("/") || path.split("/").includes("..")) {
      return "Use a relative path inside the active workspace.";
    }
    const removes = (candidate: string) => candidate === path
      || (target.kind === "directory" && candidate.startsWith(`${path}/`));
    try {
      if (workspacePreference.mode === "server") {
        await deleteServerPath(path, target.kind, target.kind === "directory");
      } else {
        captureCheckpoint(`Before deleting ${path}`, "manual", files, activePath);
      }
      const nextFiles = files.filter((file) => !removes(file.path));
      const nextActivePath = removes(activePath) ? nextFiles[0]?.path ?? "" : activePath;
      setFiles(nextFiles);
      setWorkspaceFolders((current) => current.filter((folder) => !removes(folder)));
      setExpandedFolders((current) => current.filter((folder) => !removes(folder)));
      setOpenPaths((current) => current.filter((openPath) => !removes(openPath)));
      setActivePath(nextActivePath);
      setSelectedFolder(parentDirectory(path));
      setSelectedTreeEntry({ kind: "file", path: nextActivePath });
      synchronizeFiles(nextFiles);
      synchronizeActivePath(nextActivePath);
      synchronizeSelection(null);
      recordActivity();
      showNotice(`Deleted ${path} from ${workspacePreference.mode === "server" ? serverWorkspace.label : "the browser workspace"}.`);
      return null;
    } catch (error) {
      return error instanceof Error ? error.message : "Workspace path could not be deleted.";
    }
  }, [activePath, captureCheckpoint, deleteServerPath, files, recordActivity, serverWorkspace.label, setActivePath, setExpandedFolders, setFiles, setOpenPaths, setSelectedFolder, setSelectedTreeEntry, setWorkspaceFolders, showNotice, synchronizeActivePath, synchronizeFiles, synchronizeSelection, workspacePreference.mode]);

  const closeFile = useCallback((path: string) => {
    const projection = closeDocument(path);
    if (path === activePath && projection.activePath) openFile(projection.activePath);
    if (!projection.activePath) {
      synchronizeActivePath("");
      synchronizeSelection(null);
    }
  }, [activePath, closeDocument, openFile, synchronizeActivePath, synchronizeSelection]);

  const updateWorkspaceFile = useCallback((path: string, content: string) => {
    updateDocument(path, content);
  }, [updateDocument]);

  const updateActiveFile = useCallback((content: string) => {
    if (!hasActiveFile) return;
    updateWorkspaceFile(activeFile.path, content);
  }, [activeFile.path, hasActiveFile, updateWorkspaceFile]);

  const handleMount = useCallback<OnMount>((editor, monaco) => {
    editorRef.current = editor;
    configureWorkspaceMonaco(monaco);
    editor.onDidChangeCursorSelection(({ selection }) => {
      setCursor({ line: selection.positionLineNumber, column: selection.positionColumn });
      synchronizeSelection({
        startLineNumber: selection.startLineNumber,
        startColumn: selection.startColumn,
        endLineNumber: selection.endLineNumber,
        endColumn: selection.endColumn,
        selectedText: editor.getModel()?.getValueInRange(selection) ?? "",
      });
    });
    const pendingProblem = pendingProblemRef.current;
    if (pendingProblem && decodeURIComponent(editor.getModel()?.uri.path ?? "").replace(/^\/+/, "") === pendingProblem.path) {
      editor.setSelection({
        startLineNumber: pendingProblem.line,
        startColumn: pendingProblem.column,
        endLineNumber: pendingProblem.endLine,
        endColumn: pendingProblem.endColumn,
      });
      editor.revealLineInCenter(pendingProblem.line);
      pendingProblemRef.current = null;
    }
    editor.focus();
  }, [configureWorkspaceMonaco, editorRef, pendingProblemRef, setCursor, synchronizeSelection]);

  const createFile = useCallback(() => {
    fileDialogRef.current?.openCreateFile(`${selectedFolder ? `${selectedFolder}/` : ""}new-file.ts`);
  }, [fileDialogRef, selectedFolder]);

  const createFolder = useCallback(() => {
    fileDialogRef.current?.openCreateFolder(`${selectedFolder ? `${selectedFolder}/` : ""}new-folder`);
  }, [fileDialogRef, selectedFolder]);

  const createWorkspaceFile = useCallback(async (nextPath: string) => {
    const path = normalizedWorkspacePath(nextPath);
    if (!path || path.startsWith("/") || path.split("/").includes("..")) {
      return "Use a relative path inside the active workspace.";
    }
    if (files.some((file) => file.path === path)) {
      return "That file already exists. Open it from the Explorer instead.";
    }
    const nextFile: EditorFile = { path, language: languageForPath(path), content: "", version: 2 };
    try {
      if (workspacePreference.mode === "server") await writeServerFile(nextFile, false);
      setFiles((current) => {
        const next = [...current, nextFile];
        synchronizeFiles(next);
        return next;
      });
      openFile(path);
      const parent = parentDirectory(path);
      if (parent) {
        setSelectedFolder(parent);
        setExpandedFolders((current) => [...new Set([...current, ...directoryAncestors(`${parent}/placeholder`)])]);
      }
      recordActivity();
      showNotice(`${path} created in ${workspacePreference.mode === "server" ? serverWorkspace.label : "the browser workspace"}.`);
      return null;
    } catch (error) {
      return error instanceof Error ? error.message : "File could not be created.";
    }
  }, [files, openFile, recordActivity, serverWorkspace.label, setExpandedFolders, setFiles, setSelectedFolder, showNotice, synchronizeFiles, workspacePreference.mode, writeServerFile]);

  const createWorkspaceFolder = useCallback(async (nextPath: string) => {
    const path = normalizedWorkspacePath(nextPath);
    if (!path || path.startsWith("/") || path.split("/").includes("..")) {
      return "Use a relative folder path inside the active workspace.";
    }
    if (availableWorkspaceFolders.includes(path) || files.some((file) => file.path === path)) {
      return "That workspace path already exists.";
    }
    try {
      if (workspacePreference.mode === "server") await writeServerFolder(path);
      setWorkspaceFolders((current) => [...new Set([...current, path])]);
      setExpandedFolders((current) => [...new Set([...current, ...directoryAncestors(`${path}/placeholder`)])]);
      setSelectedFolder(path);
      recordActivity();
      showNotice(`${path} created in ${workspacePreference.mode === "server" ? serverWorkspace.label : "the browser workspace"}.`);
      return null;
    } catch (error) {
      return error instanceof Error ? error.message : "Folder could not be created.";
    }
  }, [availableWorkspaceFolders, files, recordActivity, serverWorkspace.label, setExpandedFolders, setSelectedFolder, setWorkspaceFolders, showNotice, workspacePreference.mode, writeServerFolder]);

  const stageWorkspaceUpload = useCallback(async (event: ChangeEvent<HTMLInputElement>) => {
    const selected = Array.from(event.target.files ?? []);
    event.target.value = "";
    if (selected.length === 0) return;

    const existingPaths = new Set(files.map((file) => file.path));
    const stagedPaths = new Set<string>();
    const stagedFiles: EditorFile[] = [];
    const stagedFolders = new Set<string>();
    const skipped: string[] = [];
    let totalBytes = 0;

    for (const source of selected) {
      const rawPath = source.webkitRelativePath || source.name;
      const uploadPath = normalizedWorkspacePath(rawPath);
      if (!uploadPath || uploadPath.startsWith("/") || uploadPath.split("/").includes("..")) {
        skipped.push(`${rawPath || source.name}: unsafe path`);
        continue;
      }
      if (source.size > 250_000 || totalBytes + source.size > 1_500_000) {
        skipped.push(`${uploadPath}: exceeds workspace import limits`);
        continue;
      }
      if (!existingPaths.has(uploadPath) && !stagedPaths.has(uploadPath) && existingPaths.size + stagedPaths.size >= 80) {
        skipped.push(`${uploadPath}: 80-file workspace limit reached`);
        continue;
      }
      const content = await source.text();
      if (content.includes("\0")) {
        skipped.push(`${uploadPath}: binary files are not supported`);
        continue;
      }
      totalBytes += source.size;
      stagedPaths.add(uploadPath);
      directoryAncestors(uploadPath).forEach((folder) => stagedFolders.add(folder));
      const existing = files.find((file) => file.path === uploadPath);
      stagedFiles.push({
        path: uploadPath,
        language: languageForPath(uploadPath),
        content,
        version: (existing?.version ?? 0) + 1,
      });
    }

    if (stagedFiles.length === 0) {
      showNotice(skipped[0] ?? "No supported text files were selected.");
      return;
    }
    uploadDialogRef.current?.open({
      files: stagedFiles,
      folders: [...stagedFolders],
      conflicts: stagedFiles.filter((file) => existingPaths.has(file.path)).length,
      skipped,
      sourceLabel: selected.some((file) => file.webkitRelativePath) ? "folder" : "files",
    });
  }, [files, showNotice, uploadDialogRef]);

  const applyWorkspaceUpload = useCallback(async (upload: WorkspaceUploadPreview) => {
    try {
      if (workspacePreference.mode === "server") {
        const existingPaths = new Set(files.map((file) => file.path));
        await writeServerFileBundle(upload.files.map((file) => ({
          path: file.path,
          language: file.language,
          content: file.content,
          mode: existingPaths.has(file.path) ? "overwrite" as const : "create" as const,
          explanation: "Uploaded explicitly from this device.",
        })));
        await loadServerWorkspaceSnapshot();
      } else {
        captureCheckpoint("Before laptop upload", "import", files, activePath);
        const merged = new Map(files.map((file) => [file.path, file]));
        upload.files.forEach((file) => merged.set(file.path, file));
        const nextFiles = [...merged.values()].sort((left, right) => left.path.localeCompare(right.path));
        const nextFolders = [...new Set([...workspaceFolders, ...upload.folders])];
        const nextActivePath = upload.files[0].path;
        setFiles(nextFiles);
        setWorkspaceFolders(nextFolders);
        setExpandedFolders((current) => [...new Set([...current, ...upload.folders.filter((folder) => folder.split("/").length <= 2)])]);
        setActivePath(nextActivePath);
        setOpenPaths((current) => [...new Set([...current, nextActivePath])]);
        setSelectedTreeEntry({ kind: "file", path: nextActivePath });
        setSelectedFolder(parentDirectory(nextActivePath));
        synchronizeFiles(nextFiles);
        synchronizeActivePath(nextActivePath);
        synchronizeSelection(null);
      }
      setIdeOpen(true);
      recordActivity();
      showNotice(`Uploaded ${upload.files.length} ${upload.files.length === 1 ? "file" : "files"} to ${workspacePreference.mode === "server" ? serverWorkspace.label : "the browser workspace"}.`);
      return null;
    } catch (error) {
      return error instanceof Error ? error.message : "The workspace upload could not be completed.";
    }
  }, [activePath, captureCheckpoint, files, loadServerWorkspaceSnapshot, recordActivity, serverWorkspace.label, setActivePath, setExpandedFolders, setFiles, setIdeOpen, setOpenPaths, setSelectedFolder, setSelectedTreeEntry, setWorkspaceFolders, showNotice, synchronizeActivePath, synchronizeFiles, synchronizeSelection, workspaceFolders, workspacePreference.mode, writeServerFileBundle]);

  return {
    problemCounts,
    openFile,
    openProblemsPanel,
    openProblem,
    openDirectTerminal,
    toggleDirectTerminal,
    toggleFolder,
    beginRename,
    beginDelete,
    renameWorkspaceEntry,
    deleteWorkspaceEntry,
    closeFile,
    updateWorkspaceFile,
    updateActiveFile,
    handleMount,
    createFile,
    createFolder,
    createWorkspaceFile,
    createWorkspaceFolder,
    stageWorkspaceUpload,
    applyWorkspaceUpload,
  };
}
