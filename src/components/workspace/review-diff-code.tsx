"use client";

import { useMemo, useState } from "react";
import { LineWindowControls } from "@/components/line-window-controls";
import { projectLineWindow } from "@/lib/line-window";
import {
  buildSideBySideRows,
  type ReviewDiffHunk,
  type ReviewDiffLine,
  type ReviewDiffSideBySideRow,
} from "@/lib/review-patch";

export type ReviewDiffViewMode = "inline" | "split";

function rawHunkText(lines: readonly ReviewDiffLine[]) {
  return lines.map((line) => `${line.kind === "add" ? "+" : line.kind === "remove" ? "-" : " "}${line.text}`).join("\n");
}

export function ReviewDiffCode({
  hunk,
  viewMode,
  ariaLabel,
}: {
  readonly hunk: ReviewDiffHunk;
  readonly viewMode: ReviewDiffViewMode;
  readonly ariaLabel: string;
}) {
  const [windowState, setWindowState] = useState<{ mode: ReviewDiffViewMode; page: number }>({ mode: viewMode, page: 0 });
  const [copied, setCopied] = useState(false);
  const requestedPage = windowState.mode === viewMode ? windowState.page : 0;
  const splitRows = useMemo(() => buildSideBySideRows(hunk.lines), [hunk.lines]);
  const projection = viewMode === "inline"
    ? projectLineWindow<ReviewDiffLine>(hunk.lines, requestedPage)
    : projectLineWindow<ReviewDiffSideBySideRow>(splitRows, requestedPage);

  const setPage = (page: number) => setWindowState({ mode: viewMode, page });
  const copyAll = async () => {
    await navigator.clipboard.writeText(rawHunkText(hunk.lines));
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1_500);
  };

  return (
    <div className={`approval-diff-code is-${viewMode}`} role="region" aria-label={ariaLabel} tabIndex={0}>
      {viewMode === "inline" ? (projection.items as readonly ReviewDiffLine[]).map((line, index) => (
        <div className={`diff-line diff-${line.kind}`} key={`${line.kind}-${line.oldLine ?? "n"}-${line.newLine ?? "n"}-${projection.startIndex + index}`}>
          <span>{line.oldLine ?? ""}</span><span>{line.newLine ?? ""}</span><b aria-hidden="true">{line.kind === "add" ? "+" : line.kind === "remove" ? "−" : " "}</b><code>{line.text || " "}</code>
        </div>
      )) : (
        <div className="diff-split-grid">
          <div className="diff-split-heading">Current</div><div className="diff-split-heading">Proposed</div>
          {(projection.items as readonly ReviewDiffSideBySideRow[]).flatMap((row, index) => [
            <div className={`diff-split-cell diff-${row.before.kind}`} data-side="Current" key={`before-${projection.startIndex + index}`}><span>{row.before.line ?? ""}</span><b aria-hidden="true">{row.before.kind === "remove" ? "−" : " "}</b><code>{row.before.text || " "}</code></div>,
            <div className={`diff-split-cell diff-${row.proposed.kind}`} data-side="Proposed" key={`proposed-${projection.startIndex + index}`}><span>{row.proposed.line ?? ""}</span><b aria-hidden="true">{row.proposed.kind === "add" ? "+" : " "}</b><code>{row.proposed.text || " "}</code></div>,
          ])}
        </div>
      )}
      {hunk.previewNote && <div className="diff-truncated">{hunk.previewNote}</div>}
      <LineWindowControls
        projection={projection}
        label={ariaLabel}
        unit={viewMode === "split" ? "rows" : "lines"}
        copied={copied}
        onCopyAll={() => void copyAll()}
        onPrevious={() => setPage(Math.max(0, projection.pageIndex - 1))}
        onNext={() => setPage(Math.min(projection.pageCount - 1, projection.pageIndex + 1))}
        decisionAppliesToAll
      />
    </div>
  );
}
