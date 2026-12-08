"use client";

import { useEffect, type Dispatch, type SetStateAction } from "react";

const COMPACT_WORKSPACE_QUERY = "(max-width: 1040px)";

export function useCompactWorkspaceChrome(
  setAppSidebarOpen: Dispatch<SetStateAction<boolean>>,
  setExplorerOpen: Dispatch<SetStateAction<boolean>>,
) {
  useEffect(() => {
    const compactWorkspace = window.matchMedia(COMPACT_WORKSPACE_QUERY);
    const collapseTransientChrome = () => {
      if (!compactWorkspace.matches) return;
      setAppSidebarOpen(false);
      setExplorerOpen(false);
    };

    collapseTransientChrome();
    compactWorkspace.addEventListener("change", collapseTransientChrome);
    // Chromium normally emits the media-query change event, but embedded and
    // automated viewports are not required to. Resize is a cheap, reliable
    // fallback and the state setters are no-ops once chrome is collapsed.
    window.addEventListener("resize", collapseTransientChrome, { passive: true });
    return () => {
      compactWorkspace.removeEventListener("change", collapseTransientChrome);
      window.removeEventListener("resize", collapseTransientChrome);
    };
  }, [setAppSidebarOpen, setExplorerOpen]);
}
