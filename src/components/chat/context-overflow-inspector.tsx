"use client";

import { FileCode2, FileMinus2, MessageSquareText, Paperclip, RotateCcw, X } from "lucide-react";
import { useEffect, useRef } from "react";
import type { ContextContribution } from "@/lib/context-contributions";
import { formatAttachmentBytes } from "@/lib/chat-attachment-types";
import type { resolveModelContext } from "@/lib/provider-model";

export interface ContextOverflowInspectorProps {
  readonly open: boolean;
  readonly contributions: readonly ContextContribution[];
  readonly estimatedContextTokens: number;
  readonly modelContext: ReturnType<typeof resolveModelContext>;
  readonly onOpenChange: (open: boolean) => void;
  readonly onContributionAction: (contribution: ContextContribution) => void;
}

function contributionIcon(kind: ContextContribution["kind"]) {
  if (kind === "conversation") return <MessageSquareText size={14} />;
  if (kind === "attachment") return <Paperclip size={14} />;
  return <FileCode2 size={14} />;
}

function actionLabel(contribution: ContextContribution) {
  if (contribution.action === "restore") return `Restore ${contribution.label} to prompt context`;
  if (contribution.action === "remove") return `Remove attachment ${contribution.label}`;
  return `Exclude ${contribution.label} from prompt context`;
}

export function ContextOverflowInspector({
  open,
  contributions,
  estimatedContextTokens,
  modelContext,
  onOpenChange,
  onContributionAction,
}: ContextOverflowInspectorProps) {
  const closeButtonRef = useRef<HTMLButtonElement>(null);
  const included = contributions.filter((contribution) => contribution.included);
  const excluded = contributions.filter((contribution) => !contribution.included);
  const { inputBudgetTokens, contextWindowTokens, replyReserveTokens, source } = modelContext;

  useEffect(() => {
    if (open) closeButtonRef.current?.focus();
  }, [open]);

  if (!open) return null;

  return (
    <>
      <button
        type="button"
        className="context-inspector-dismiss"
        aria-label="Close context inspector"
        onClick={() => onOpenChange(false)}
      />
      <section
        className="context-inspector"
        role="dialog"
        aria-modal="true"
        aria-labelledby="context-inspector-title"
        onKeyDown={(event) => {
          if (event.key === "Escape") onOpenChange(false);
        }}
      >
        <header>
          <span>
            <strong id="context-inspector-title">Prompt context</strong>
            <small>Inspect every contribution before the request is sent.</small>
          </span>
          <button
            ref={closeButtonRef}
            type="button"
            aria-label="Close context inspector"
            onClick={() => onOpenChange(false)}
          >
            <X size={14} />
          </button>
        </header>
        <div className="context-inspector-total" aria-label={`${estimatedContextTokens} estimated tokens used out of ${inputBudgetTokens}`}>
          <span><strong>{estimatedContextTokens.toLocaleString()}</strong> estimated tokens</span>
          <small>of {inputBudgetTokens.toLocaleString()} available</small>
        </div>
        <p className="context-inspector-budget">
          {contextWindowTokens.toLocaleString()} context window{source === "override" ? " · Set by you" : source === "unknown" ? " · Unknown size" : ""}
          {" · "}{replyReserveTokens.toLocaleString()} reserved for the reply
        </p>
        <div className="context-inspector-list" aria-label="Included prompt context">
          {included.map((contribution) => (
            <article key={contribution.id}>
              <i>{contributionIcon(contribution.kind)}</i>
              <span>
                <strong>{contribution.label}</strong>
                <small>{contribution.detail}</small>
              </span>
              <output>
                <strong>{formatAttachmentBytes(contribution.contributedBytes)}</strong>
                <small>~{contribution.estimatedTokens.toLocaleString()} tokens</small>
              </output>
              {contribution.action && (
                <button
                  type="button"
                  aria-label={actionLabel(contribution)}
                  title={actionLabel(contribution)}
                  onClick={() => onContributionAction(contribution)}
                >
                  <FileMinus2 size={14} />
                </button>
              )}
            </article>
          ))}
        </div>
        {excluded.length > 0 && (
          <div className="context-inspector-excluded">
            <strong>Excluded from this prompt</strong>
            {excluded.map((contribution) => (
              <button
                type="button"
                key={contribution.id}
                onClick={() => onContributionAction(contribution)}
              >
                <span>{contribution.label}<small>{formatAttachmentBytes(contribution.sourceBytes)}</small></span>
                <span><RotateCcw size={13} /> Restore</span>
              </button>
            ))}
          </div>
        )}
        <footer>Removing a file here never deletes it from the workspace.</footer>
      </section>
    </>
  );
}
