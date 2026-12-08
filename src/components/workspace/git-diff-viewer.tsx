"use client";

import { useState } from "react";
import { LineWindowControls } from "@/components/line-window-controls";
import { projectLineWindow } from "@/lib/line-window";

export interface GitDiffPayload {
  path: string;
  scope: "working" | "staged";
  diff: string;
  truncated: boolean;
}

export function GitDiffViewer({ payload }: { payload: GitDiffPayload }) {
  const [requestedPage, setRequestedPage] = useState(0);
  const [copied, setCopied] = useState(false);
  const lines = payload.diff.split("\n");
  const projection = projectLineWindow(lines, requestedPage);
  const copyAll = async () => {
    await navigator.clipboard.writeText(payload.diff);
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1_500);
  };
  return (
    <div className="source-control-diff" role="region" aria-label={`${payload.scope} diff for ${payload.path}`} tabIndex={0}>
      {projection.items.map((line, index) => {
        const kind = line.startsWith("+") && !line.startsWith("+++")
          ? "add"
          : line.startsWith("-") && !line.startsWith("---")
            ? "remove"
            : line.startsWith("@@")
              ? "hunk"
              : line.startsWith("diff ") || line.startsWith("index ") || line.startsWith("---") || line.startsWith("+++")
                ? "meta"
                : "context";
        return <div className={`source-diff-line source-diff-${kind}`} key={`${projection.startIndex + index}:${line}`}><span>{projection.startIndex + index + 1}</span><code>{line || " "}</code></div>;
      })}
      {payload.truncated && <div className="source-diff-truncated">Diff truncated at Fusion&apos;s 400 KB response boundary.</div>}
      <LineWindowControls
        projection={projection}
        label={`${payload.scope} diff for ${payload.path}`}
        copied={copied}
        onCopyAll={() => void copyAll()}
        onPrevious={() => setRequestedPage(Math.max(0, projection.pageIndex - 1))}
        onNext={() => setRequestedPage(Math.min(projection.pageCount - 1, projection.pageIndex + 1))}
      />
    </div>
  );
}
