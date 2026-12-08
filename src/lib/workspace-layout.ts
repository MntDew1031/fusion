export const WORKSPACE_PANE_KINDS = ["ide", "chat", "browser", "ide-secondary", "chat-secondary"] as const;

export type WorkspacePaneKind = (typeof WORKSPACE_PANE_KINDS)[number];

export type WorkspaceLayout = {
  version: 2;
  order: WorkspacePaneKind[];
  open: Record<WorkspacePaneKind, boolean>;
  sizes: Record<WorkspacePaneKind, number>;
};

export type WorkspacePanePresentation = {
  panes: Array<{
    kind: WorkspacePaneKind;
    order: number;
    size: number;
  }>;
  boundaries: Array<{
    index: number;
    percent: number;
    left: WorkspacePaneKind;
    right: WorkspacePaneKind;
  }>;
};

export const DEFAULT_WORKSPACE_LAYOUT: WorkspaceLayout = {
  version: 2,
  order: ["ide", "chat", "browser", "ide-secondary", "chat-secondary"],
  open: { chat: true, ide: false, browser: false, "ide-secondary": false, "chat-secondary": false },
  sizes: { chat: 100, ide: 0, browser: 0, "ide-secondary": 0, "chat-secondary": 0 },
};

const MIN_PANE_SIZE = 18;

function isPaneKind(value: unknown): value is WorkspacePaneKind {
  return typeof value === "string" && WORKSPACE_PANE_KINDS.includes(value as WorkspacePaneKind);
}

function completeOrder(value: unknown): WorkspacePaneKind[] {
  const supplied = Array.isArray(value) ? value.filter(isPaneKind) : [];
  return [...new Set([...supplied, ...WORKSPACE_PANE_KINDS])];
}

export function visibleWorkspacePanes(layout: WorkspaceLayout) {
  return layout.order.filter((kind) => layout.open[kind]);
}

export function workspacePanePresentation(layout: WorkspaceLayout): WorkspacePanePresentation {
  const visible = visibleWorkspacePanes(layout);
  let boundary = 0;
  return {
    panes: visible.map((kind) => ({
      kind,
      order: layout.order.indexOf(kind),
      size: layout.sizes[kind],
    })),
    boundaries: visible.slice(0, -1).map((left, index) => {
      boundary += layout.sizes[left];
      return {
        index,
        percent: boundary,
        left,
        right: visible[index + 1],
      };
    }),
  };
}

export function rebalanceWorkspaceLayout(layout: WorkspaceLayout): WorkspaceLayout {
  const visible = visibleWorkspacePanes(layout);
  if (visible.length === 0) {
    return rebalanceWorkspaceLayout({ ...layout, open: { ...layout.open, chat: true } });
  }
  if (visible.length === 1) {
    return {
      ...layout,
      sizes: { chat: 0, ide: 0, browser: 0, "ide-secondary": 0, "chat-secondary": 0, [visible[0]]: 100 },
    };
  }

  const currentTotal = visible.reduce((sum, kind) => sum + Math.max(0, layout.sizes[kind] ?? 0), 0);
  const equal = 100 / visible.length;
  const sizes = { chat: 0, ide: 0, browser: 0, "ide-secondary": 0, "chat-secondary": 0 } satisfies Record<WorkspacePaneKind, number>;
  for (const kind of visible) sizes[kind] = currentTotal > 0 ? (Math.max(0, layout.sizes[kind]) / currentTotal) * 100 : equal;

  // A saved one-pane layout has zero-sized newly opened panes. Give those panes
  // a useful share, then normalize again without losing deliberate resizing.
  if (visible.some((kind) => sizes[kind] < MIN_PANE_SIZE)) {
    for (const kind of visible) sizes[kind] = equal;
  }
  const normalizedTotal = visible.reduce((sum, kind) => sum + sizes[kind], 0);
  for (const kind of visible) sizes[kind] = (sizes[kind] / normalizedTotal) * 100;
  return { ...layout, sizes };
}

export function parseWorkspaceLayout(value: unknown): WorkspaceLayout {
  if (!value || typeof value !== "object") return DEFAULT_WORKSPACE_LAYOUT;
  const candidate = value as Partial<WorkspaceLayout>;
  const sourceOpen = (candidate.open && typeof candidate.open === "object" ? candidate.open : {}) as Partial<Record<WorkspacePaneKind, boolean>>;
  const sourceSizes = (candidate.sizes && typeof candidate.sizes === "object" ? candidate.sizes : {}) as Partial<Record<WorkspacePaneKind, number>>;
  const open = {
    chat: Boolean(sourceOpen.chat),
    ide: Boolean(sourceOpen.ide),
    browser: Boolean(sourceOpen.browser),
    "ide-secondary": Boolean(sourceOpen["ide-secondary"]),
    "chat-secondary": Boolean(sourceOpen["chat-secondary"]),
  };
  const sizes = {
    chat: Number.isFinite(sourceSizes.chat) ? Math.max(0, Number(sourceSizes.chat)) : 0,
    ide: Number.isFinite(sourceSizes.ide) ? Math.max(0, Number(sourceSizes.ide)) : 0,
    browser: Number.isFinite(sourceSizes.browser) ? Math.max(0, Number(sourceSizes.browser)) : 0,
    "ide-secondary": Number.isFinite(sourceSizes["ide-secondary"]) ? Math.max(0, Number(sourceSizes["ide-secondary"])) : 0,
    "chat-secondary": Number.isFinite(sourceSizes["chat-secondary"]) ? Math.max(0, Number(sourceSizes["chat-secondary"])) : 0,
  };
  return rebalanceWorkspaceLayout({ version: 2, order: completeOrder(candidate.order), open, sizes });
}

export function setWorkspacePaneOpen(layout: WorkspaceLayout, kind: WorkspacePaneKind, open: boolean) {
  const next = { ...layout, open: { ...layout.open, [kind]: open } };
  if (!open && visibleWorkspacePanes(next).length === 0) next.open.chat = true;
  return rebalanceWorkspaceLayout(next);
}

export function applyWorkspaceLayoutPreset(layout: WorkspaceLayout, panes: WorkspacePaneKind[]) {
  const selected = new Set(panes.length ? panes : ["chat"]);
  const open = Object.fromEntries(WORKSPACE_PANE_KINDS.map((kind) => [kind, selected.has(kind)])) as Record<WorkspacePaneKind, boolean>;
  return rebalanceWorkspaceLayout({ ...layout, open, sizes: { chat: 0, ide: 0, browser: 0, "ide-secondary": 0, "chat-secondary": 0 } });
}

export function isCodeWorkspacePane(kind: WorkspacePaneKind): boolean {
  return kind === "ide" || kind === "ide-secondary";
}

export function withoutCodeWorkspacePanes(layout: WorkspaceLayout): WorkspaceLayout {
  if (!layout.open.ide && !layout.open["ide-secondary"]) return layout;
  return setWorkspacePaneOpen(setWorkspacePaneOpen(layout, "ide", false), "ide-secondary", false);
}

export function moveWorkspacePane(layout: WorkspaceLayout, kind: WorkspacePaneKind, direction: -1 | 1) {
  const order = [...layout.order];
  const index = order.indexOf(kind);
  const destination = index + direction;
  if (index < 0 || destination < 0 || destination >= order.length) return layout;
  [order[index], order[destination]] = [order[destination], order[index]];
  return { ...layout, order };
}

export function moveWorkspacePaneTo(layout: WorkspaceLayout, kind: WorkspacePaneKind, target: WorkspacePaneKind) {
  if (kind === target) return layout;
  const order = layout.order.filter((candidate) => candidate !== kind);
  const targetIndex = order.indexOf(target);
  if (targetIndex < 0) return layout;
  order.splice(targetIndex, 0, kind);
  return { ...layout, order };
}

export function resizeWorkspaceBoundary(layout: WorkspaceLayout, boundaryIndex: number, boundaryPercent: number) {
  const visible = visibleWorkspacePanes(layout);
  const left = visible[boundaryIndex];
  const right = visible[boundaryIndex + 1];
  if (!left || !right) return layout;
  const before = visible.slice(0, boundaryIndex).reduce((sum, kind) => sum + layout.sizes[kind], 0);
  const pairTotal = layout.sizes[left] + layout.sizes[right];
  const nextLeft = Math.min(pairTotal - MIN_PANE_SIZE, Math.max(MIN_PANE_SIZE, boundaryPercent - before));
  return {
    ...layout,
    sizes: { ...layout.sizes, [left]: nextLeft, [right]: pairTotal - nextLeft },
  };
}
