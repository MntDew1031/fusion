"use client";

import { useCallback, useMemo, useState } from "react";
import type { EditorFile } from "@/lib/editor-types";

export interface DocumentCloseProjection {
  readonly openPaths: readonly string[];
  readonly activePath: string;
}

export function projectDocumentClose(
  openPaths: readonly string[],
  activePath: string,
  closingPath: string,
): DocumentCloseProjection {
  const index = openPaths.indexOf(closingPath);
  if (index < 0) return { openPaths, activePath };
  const nextOpenPaths = openPaths.filter((path) => path !== closingPath);
  if (closingPath !== activePath) return { openPaths: nextOpenPaths, activePath };
  return {
    openPaths: nextOpenPaths,
    activePath: nextOpenPaths[Math.min(index, nextOpenPaths.length - 1)] ?? "",
  };
}

export function useWorkspaceDocumentController(initialFiles: readonly EditorFile[]) {
  const fallbackFile = initialFiles[0];
  const [files, setFiles] = useState<EditorFile[]>([...initialFiles]);
  const [activePath, setActivePath] = useState(fallbackFile?.path ?? "");
  const [openPaths, setOpenPaths] = useState<string[]>(fallbackFile ? [fallbackFile.path] : []);

  const selectedActiveFile = files.find((file) => file.path === activePath) ?? null;
  const activeFile = selectedActiveFile ?? fallbackFile;
  const openFiles = useMemo(
    () => openPaths
      .map((path) => files.find((file) => file.path === path))
      .filter((file): file is EditorFile => Boolean(file)),
    [files, openPaths],
  );

  const openDocument = useCallback((path: string) => {
    setActivePath(path);
    setOpenPaths((current) => (current.includes(path) ? current : [...current, path]));
  }, []);

  const closeDocument = useCallback((path: string) => {
    const projection = projectDocumentClose(openPaths, activePath, path);
    setOpenPaths([...projection.openPaths]);
    setActivePath(projection.activePath);
    return projection;
  }, [activePath, openPaths]);

  const updateDocument = useCallback((path: string, content: string) => {
    setFiles((current) => current.map((file) => (
      file.path === path ? { ...file, content, version: file.version + 1 } : file
    )));
  }, []);

  return {
    files,
    setFiles,
    activePath,
    setActivePath,
    openPaths,
    setOpenPaths,
    activeFile,
    hasActiveFile: selectedActiveFile !== null,
    openFiles,
    changedFiles: files.filter((file) => file.version > 1).length,
    openDocument,
    closeDocument,
    updateDocument,
  };
}
