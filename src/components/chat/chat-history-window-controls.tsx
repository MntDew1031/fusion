"use client";

import { History } from "lucide-react";

export interface ChatHistoryWindowControlsProps {
  readonly hiddenMessageCount: number;
  readonly revealStep: number;
  readonly approvalSafetyExpansionCount: number;
  readonly onRevealEarlier: () => void;
  readonly onRevealAll: () => void;
}

export function ChatHistoryWindowControls({
  hiddenMessageCount,
  revealStep,
  approvalSafetyExpansionCount,
  onRevealEarlier,
  onRevealAll,
}: ChatHistoryWindowControlsProps) {
  if (hiddenMessageCount <= 0) return null;
  const nextRevealCount = Math.min(hiddenMessageCount, revealStep);
  const noun = hiddenMessageCount === 1 ? "turn" : "turns";

  return (
    <section
      className="message-history-window"
      aria-label={`${hiddenMessageCount} earlier conversation ${noun} hidden for performance`}
    >
      <div className="message-history-window-copy">
        <History size={15} aria-hidden="true" />
        <span>
          <strong>{hiddenMessageCount} earlier {noun}</strong>
          <small>
            Hidden for performance. Reveal all to include the full conversation in page search.
            {approvalSafetyExpansionCount > 0 ? " Pending approvals remain visible." : ""}
          </small>
        </span>
      </div>
      <div className="message-history-window-actions">
        <button type="button" onClick={onRevealEarlier}>
          Show {nextRevealCount} earlier
        </button>
        <button type="button" onClick={onRevealAll}>
          Show all
        </button>
      </div>
    </section>
  );
}
