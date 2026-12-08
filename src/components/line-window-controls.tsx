"use client";

import { ChevronLeft, ChevronRight, Copy } from "lucide-react";
import type { LineWindowProjection } from "@/lib/line-window";

interface LineWindowControlsProps {
  readonly projection: LineWindowProjection<unknown>;
  readonly label: string;
  readonly unit?: string;
  readonly onPrevious: () => void;
  readonly onNext: () => void;
  readonly onCopyAll?: () => void;
  readonly copied?: boolean;
  readonly decisionAppliesToAll?: boolean;
}

export function LineWindowControls({
  projection,
  label,
  unit = "lines",
  onPrevious,
  onNext,
  onCopyAll,
  copied = false,
  decisionAppliesToAll = false,
}: LineWindowControlsProps) {
  if (projection.pageCount <= 1 && !onCopyAll) return null;
  const first = projection.totalItems === 0 ? 0 : projection.startIndex + 1;

  return (
    <footer className="line-window-controls" aria-label={`${label} window controls`}>
      <span role="status" aria-live="polite">
        <strong>{unit} {first}–{projection.endIndex}</strong>
        <small>of {projection.totalItems}</small>
      </span>
      <div>
        {onCopyAll && (
          <button type="button" onClick={onCopyAll} aria-label={`Copy all ${projection.totalItems} ${unit}`}>
            <Copy size={13} aria-hidden="true" /> {copied ? "Copied" : "Copy all"}
          </button>
        )}
        {projection.pageCount > 1 && (
          <>
            <button type="button" onClick={onPrevious} disabled={!projection.canPrevious} aria-label={`Show previous ${unit}`}>
              <ChevronLeft size={14} aria-hidden="true" /> Previous
            </button>
            <button type="button" onClick={onNext} disabled={!projection.canNext} aria-label={`Show next ${unit}`}>
              Next <ChevronRight size={14} aria-hidden="true" />
            </button>
          </>
        )}
      </div>
      {projection.pageCount > 1 && (
        <small className="line-window-disclosure">
          Only this window is mounted for responsive selection.{decisionAppliesToAll ? " The hunk decision applies to every line." : " Copy all preserves the complete source."}
        </small>
      )}
    </footer>
  );
}
