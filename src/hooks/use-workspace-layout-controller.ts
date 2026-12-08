"use client";

import {
  useCallback,
  useState,
  type Dispatch,
  type KeyboardEventHandler,
  type PointerEventHandler,
  type SetStateAction,
} from "react";
import {
  DEFAULT_WORKSPACE_LAYOUT,
  applyWorkspaceLayoutPreset,
  isCodeWorkspacePane,
  moveWorkspacePane,
  moveWorkspacePaneTo,
  resizeWorkspaceBoundary,
  setWorkspacePaneOpen,
  visibleWorkspacePanes,
  withoutCodeWorkspacePanes,
  type WorkspaceLayout,
  type WorkspacePaneKind,
} from "@/lib/workspace-layout";

const PHONE_PANE_QUERY = "(max-width: 790px)";

function renderWorkspaceLayoutPreview(surface: HTMLElement, layout: WorkspaceLayout) {
  for (const pane of Array.from(surface.querySelectorAll<HTMLElement>("[data-pane-kind]"))) {
    const kind = pane.dataset.paneKind as WorkspacePaneKind | undefined;
    if (!kind) continue;
    pane.style.order = String(layout.order.indexOf(kind));
    pane.style.flexBasis = `${layout.sizes[kind]}%`;
  }
  const boundaries = Array.from(surface.querySelectorAll<HTMLElement>("[data-pane-boundary]"));
  const visible = visibleWorkspacePanes(layout);
  for (const [index, handle] of boundaries.entries()) {
    const boundary = visible.slice(0, index + 1).reduce((sum, kind) => sum + layout.sizes[kind], 0);
    handle.style.left = `${boundary}%`;
  }
}

export interface UseWorkspaceLayoutControllerOptions {
  readonly codeWorkspaceEnabled?: boolean;
  readonly onLayoutCommitted?: (layout: WorkspaceLayout) => void;
  readonly onActivatePane?: (kind: WorkspacePaneKind) => void;
  readonly onOpenSecondaryChat?: () => void;
}

export interface WorkspaceLayoutController {
  readonly layout: WorkspaceLayout;
  readonly setLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly visiblePanes: WorkspacePaneKind[];
  readonly chatOpen: boolean;
  readonly menuOpen: boolean;
  readonly setMenuOpen: Dispatch<SetStateAction<boolean>>;
  readonly draggedPane: WorkspacePaneKind | null;
  readonly setDraggedPane: Dispatch<SetStateAction<WorkspacePaneKind | null>>;
  readonly activeMobilePane: WorkspacePaneKind;
  readonly setActiveMobilePane: Dispatch<SetStateAction<WorkspacePaneKind>>;
  readonly restoreLayout: (layout: WorkspaceLayout) => void;
  readonly commitLayout: (layout: WorkspaceLayout) => void;
  readonly choosePreset: (panes: WorkspacePaneKind[]) => void;
  readonly togglePane: (kind: WorkspacePaneKind) => void;
  readonly closePane: (kind: WorkspacePaneKind) => void;
  readonly movePane: (kind: WorkspacePaneKind, direction: -1 | 1) => void;
  readonly movePaneTo: (source: WorkspacePaneKind, target: WorkspacePaneKind) => void;
  readonly startBoundaryResize: (boundaryIndex: number) => PointerEventHandler<HTMLButtonElement>;
  readonly resizeBoundaryWithKeyboard: (boundaryIndex: number) => KeyboardEventHandler<HTMLButtonElement>;
}

/**
 * Owns the ephemeral pane arrangement controls. Pane contents retain their own
 * subscriptions and transports; this controller only commits typed layout
 * projections and direct-manipulation state.
 */
export function useWorkspaceLayoutController({
  codeWorkspaceEnabled = true,
  onLayoutCommitted,
  onActivatePane,
  onOpenSecondaryChat,
}: UseWorkspaceLayoutControllerOptions = {}): WorkspaceLayoutController {
  const [layout, setStoredLayout] = useState<WorkspaceLayout>(DEFAULT_WORKSPACE_LAYOUT);
  const [menuOpen, setMenuOpen] = useState(false);
  const [draggedPane, setDraggedPane] = useState<WorkspacePaneKind | null>(null);
  const [activeMobilePane, setActiveMobilePane] = useState<WorkspacePaneKind>("chat");

  const allowedLayout = useCallback((next: WorkspaceLayout) => (
    codeWorkspaceEnabled ? next : withoutCodeWorkspacePanes(next)
  ), [codeWorkspaceEnabled]);
  const setLayout = useCallback<Dispatch<SetStateAction<WorkspaceLayout>>>((update) => {
    setStoredLayout((current) => allowedLayout(typeof update === "function" ? update(current) : update));
  }, [allowedLayout]);
  const commitLayout = useCallback((next: WorkspaceLayout) => {
    const allowed = allowedLayout(next);
    setStoredLayout(allowed);
    onLayoutCommitted?.(allowed);
  }, [allowedLayout, onLayoutCommitted]);

  const restoreLayout = useCallback((next: WorkspaceLayout) => {
    const allowed = allowedLayout(next);
    commitLayout(allowed);
    setActiveMobilePane(allowed.open.chat ? "chat" : visibleWorkspacePanes(allowed)[0] ?? "chat");
  }, [allowedLayout, commitLayout]);

  const choosePreset = useCallback((panes: WorkspacePaneKind[]) => {
    const allowed = codeWorkspaceEnabled ? panes : panes.filter((pane) => !isCodeWorkspacePane(pane));
    if (allowed.includes("chat-secondary")) onOpenSecondaryChat?.();
    commitLayout(applyWorkspaceLayoutPreset(layout, allowed));
    const activePane = allowed[0] ?? "chat";
    setActiveMobilePane(activePane);
    onActivatePane?.(activePane);
    setMenuOpen(false);
  }, [codeWorkspaceEnabled, commitLayout, layout, onActivatePane, onOpenSecondaryChat]);

  const togglePane = useCallback((kind: WorkspacePaneKind) => {
    if (!codeWorkspaceEnabled && isCodeWorkspacePane(kind)) return;
    if (window.matchMedia(PHONE_PANE_QUERY).matches) {
      if (!layout.open[kind]) {
        if (kind === "chat-secondary") onOpenSecondaryChat?.();
        commitLayout(setWorkspacePaneOpen(layout, kind, true));
      }
      setActiveMobilePane(kind);
      onActivatePane?.(kind);
      return;
    }
    const opening = !layout.open[kind];
    if (opening && kind === "chat-secondary") onOpenSecondaryChat?.();
    const next = setWorkspacePaneOpen(layout, kind, opening);
    commitLayout(next);
    const activePane = opening ? kind : visibleWorkspacePanes(next)[0] ?? "chat";
    setActiveMobilePane(activePane);
    onActivatePane?.(activePane);
  }, [codeWorkspaceEnabled, commitLayout, layout, onActivatePane, onOpenSecondaryChat]);

  const closePane = useCallback((kind: WorkspacePaneKind) => {
    if (!layout.open[kind]) return;
    const next = setWorkspacePaneOpen(layout, kind, false);
    commitLayout(next);
    const activePane = activeMobilePane === kind
      ? visibleWorkspacePanes(next)[0] ?? "chat"
      : activeMobilePane;
    setActiveMobilePane(activePane);
    onActivatePane?.(activePane);
  }, [activeMobilePane, commitLayout, layout, onActivatePane]);

  const movePane = useCallback((kind: WorkspacePaneKind, direction: -1 | 1) => {
    setLayout((current) => {
      if (codeWorkspaceEnabled) return moveWorkspacePane(current, kind, direction);
      const order = current.order.filter((pane) => !isCodeWorkspacePane(pane));
      const index = order.indexOf(kind);
      const target = index < 0 ? undefined : order[index + direction];
      if (!target) return current;
      const reordered = [...current.order];
      const sourceIndex = reordered.indexOf(kind);
      const targetIndex = reordered.indexOf(target);
      [reordered[sourceIndex], reordered[targetIndex]] = [target, kind];
      return { ...current, order: reordered };
    });
  }, [codeWorkspaceEnabled, setLayout]);

  const movePaneToTarget = useCallback((source: WorkspacePaneKind, target: WorkspacePaneKind) => {
    if (!codeWorkspaceEnabled && (isCodeWorkspacePane(source) || isCodeWorkspacePane(target))) return;
    setLayout((current) => moveWorkspacePaneTo(current, source, target));
  }, [codeWorkspaceEnabled, setLayout]);

  const startBoundaryResize = useCallback((boundaryIndex: number): PointerEventHandler<HTMLButtonElement> => (event) => {
    if (window.matchMedia(PHONE_PANE_QUERY).matches) return;
    const surface = event.currentTarget.parentElement;
    if (!surface) return;
    event.preventDefault();
    const bounds = surface.getBoundingClientRect();
    if (bounds.width <= 0) return;
    const handle = event.currentTarget;
    const pointerId = event.pointerId;
    handle.setPointerCapture(pointerId);
    let draftLayout = layout;
    let animationFrame: number | null = null;
    const paintDraft = () => {
      animationFrame = null;
      renderWorkspaceLayoutPreview(surface, draftLayout);
    };
    const onMove = (moveEvent: PointerEvent) => {
      const percent = ((moveEvent.clientX - bounds.left) / bounds.width) * 100;
      draftLayout = resizeWorkspaceBoundary(draftLayout, boundaryIndex, percent);
      if (animationFrame === null) animationFrame = window.requestAnimationFrame(paintDraft);
    };
    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onUp);
      if (animationFrame !== null) window.cancelAnimationFrame(animationFrame);
      renderWorkspaceLayoutPreview(surface, draftLayout);
      commitLayout(draftLayout);
      if (handle.hasPointerCapture(pointerId)) handle.releasePointerCapture(pointerId);
    };
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp, { once: true });
    window.addEventListener("pointercancel", onUp, { once: true });
  }, [commitLayout, layout]);

  const resizeBoundaryWithKeyboard = useCallback((boundaryIndex: number): KeyboardEventHandler<HTMLButtonElement> => (event) => {
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight" && event.key !== "Enter") return;
    event.preventDefault();
    const visible = visibleWorkspacePanes(layout);
    const currentBoundary = visible.slice(0, boundaryIndex + 1).reduce((sum, kind) => sum + layout.sizes[kind], 0);
    const nextBoundary = event.key === "Enter"
      ? (boundaryIndex + 1) * (100 / visible.length)
      : currentBoundary + (event.key === "ArrowRight" ? 2 : -2);
    commitLayout(resizeWorkspaceBoundary(layout, boundaryIndex, nextBoundary));
  }, [commitLayout, layout]);

  return {
    layout,
    setLayout,
    visiblePanes: visibleWorkspacePanes(layout),
    chatOpen: layout.open.chat,
    menuOpen,
    setMenuOpen,
    draggedPane,
    setDraggedPane,
    activeMobilePane,
    setActiveMobilePane,
    restoreLayout,
    commitLayout,
    choosePreset,
    togglePane,
    closePane,
    movePane,
    movePaneTo: movePaneToTarget,
    startBoundaryResize,
    resizeBoundaryWithKeyboard,
  };
}
