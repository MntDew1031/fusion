export const RENDER_DIAGNOSTIC_SURFACES = [
  "workspace-root",
  "primary-ide-activity",
  "primary-ide-explorer",
  "primary-ide-source-control",
  "primary-ide-header",
  "primary-ide-problems",
  "primary-ide-status",
  "primary-ide-terminal",
  "primary-editor",
  "primary-chat",
  "secondary-editor",
  "secondary-chat",
  "browser",
] as const;

export type RenderDiagnosticSurface = typeof RENDER_DIAGNOSTIC_SURFACES[number];

export interface RenderCommitEntry {
  readonly commits: number;
  readonly lastCommittedAt: number;
}

export interface RenderCommitDiagnostics {
  readonly version: 1;
  readonly startedAt: number;
  readonly totalCommits: number;
  readonly surfaces: Partial<Record<RenderDiagnosticSurface, RenderCommitEntry>>;
}

export function createRenderCommitDiagnostics(startedAt: number): RenderCommitDiagnostics {
  return {
    version: 1,
    startedAt,
    totalCommits: 0,
    surfaces: {},
  };
}

export function recordRenderCommit(
  current: RenderCommitDiagnostics,
  surface: RenderDiagnosticSurface,
  committedAt: number,
): RenderCommitDiagnostics {
  const previous = current.surfaces[surface];
  return {
    ...current,
    totalCommits: current.totalCommits + 1,
    surfaces: {
      ...current.surfaces,
      [surface]: {
        commits: (previous?.commits ?? 0) + 1,
        lastCommittedAt: committedAt,
      },
    },
  };
}

declare global {
  interface Window {
    __FUSION_RENDER_COMMITS__?: RenderCommitDiagnostics;
  }
}

export function recordBrowserRenderCommit(surface: RenderDiagnosticSurface) {
  if (typeof window === "undefined") return;
  const now = typeof performance !== "undefined" ? performance.now() : Date.now();
  const current = window.__FUSION_RENDER_COMMITS__ ?? createRenderCommitDiagnostics(now);
  window.__FUSION_RENDER_COMMITS__ = recordRenderCommit(current, surface, now);
}
