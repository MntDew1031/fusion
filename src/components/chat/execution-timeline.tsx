"use client";

import {
  BrainCircuit,
  Check,
  ChevronRight,
  CircleAlert,
  CircleStop,
  FileText,
  LoaderCircle,
  ShieldAlert,
  Wrench,
} from "lucide-react";
import type { UIMessage } from "ai";
import { useMemo, useState } from "react";
import {
  projectExecutionTimeline,
  type ExecutionTimelineEntry,
  type ExecutionTimelineRuntime,
  type ExecutionTimelineStep,
} from "@/lib/chat-execution-timeline";
import { normalizeChatMessageMetadata, type ToolExecutionPhase } from "@/lib/chat-ui-types";
import { toolExecutionRetryLabel } from "@/lib/tool-execution-receipt";

export interface ExecutionTimelineProps {
  readonly message: UIMessage;
  readonly runtime?: boolean | ExecutionTimelineRuntime;
}

function phaseLabel(phase: ToolExecutionPhase) {
  if (phase === "running") return "Running";
  if (phase === "reconnecting") return "Reconnecting";
  if (phase === "approval") return "Approval needed";
  if (phase === "stopped") return "Stopped";
  if (phase === "timeout") return "Timed out";
  if (phase === "failed") return "Failed";
  if (phase === "denied") return "Rejected";
  if (phase === "queued") return "Queued";
  return "Complete";
}

function PhaseIcon({ phase }: { readonly phase: ToolExecutionPhase }) {
  if (phase === "running" || phase === "reconnecting" || phase === "queued") return <LoaderCircle className="spin" size={12} />;
  if (phase === "approval") return <ShieldAlert size={12} />;
  if (phase === "stopped") return <CircleStop size={12} />;
  if (phase === "failed" || phase === "denied" || phase === "timeout") return <CircleAlert size={12} />;
  return <Check size={12} />;
}

function EntryIcon({ entry }: { readonly entry: ExecutionTimelineEntry }) {
  if (entry.kind === "reasoning") return <BrainCircuit size={12} />;
  if (entry.kind === "response") return <FileText size={12} />;
  return <Wrench size={12} />;
}

function StepRow({ step }: { readonly step: ExecutionTimelineStep }) {
  return (
    <li className={`execution-step is-${step.phase}`}>
      <div className="execution-step-heading">
        <span><PhaseIcon phase={step.phase} /></span>
        <strong>Step {step.index}</strong>
        <em>{phaseLabel(step.phase)}</em>
      </div>
      <ol>
        {step.entries.map((entry) => (
          <li className={`execution-entry is-${entry.phase}`} key={entry.id}>
            <EntryIcon entry={entry} />
            <span>
              <strong>{entry.label}</strong>
              <span>
                <small>{entry.detail}</small>
                {entry.receipt?.terminal && <code>{entry.receipt.id} · {toolExecutionRetryLabel(entry.receipt.retry)}</code>}
              </span>
            </span>
          </li>
        ))}
      </ol>
    </li>
  );
}

export function ExecutionTimeline({ message, runtime = false }: ExecutionTimelineProps) {
  const streaming = typeof runtime === "boolean" ? runtime : Boolean(runtime.streaming);
  const timeline = useMemo(() => projectExecutionTimeline(message, runtime), [message, runtime]);
  const [open, setOpen] = useState(streaming);

  const metadata = message.role === "assistant" && !streaming ? normalizeChatMessageMetadata(message.metadata) : undefined;
  const startedAt = metadata?.startedAt ?? metadata?.createdAt;
  const elapsed = startedAt && metadata?.completedAt
    ? Date.parse(metadata.completedAt) - Date.parse(startedAt)
    : -1;
  const seconds = Math.max(1, Math.round(elapsed / 1000));
  const duration = seconds < 60 ? `${seconds}s` : `${Math.floor(seconds / 60)}m ${seconds % 60}s`;
  if (!timeline.shouldRender && elapsed < 0) return null;

  return (
    <details
      className={`execution-timeline is-${timeline.phase}`}
      open={open}
      onToggle={(event) => setOpen(event.currentTarget.open)}
    >
      <summary>
        <span className="execution-timeline-icon"><PhaseIcon phase={timeline.phase} /></span>
        <span>
          <strong>{elapsed >= 0 ? `Worked for ${duration}` : "Run timeline"}</strong>
          {timeline.shouldRender && <small>{timeline.steps.length} steps · {timeline.toolCount} tools</small>}
        </span>
        <em>{phaseLabel(timeline.phase)}</em>
        <ChevronRight className="execution-timeline-chevron" size={14} />
      </summary>
      {timeline.steps.length ? <ol className="execution-step-list">
        {timeline.steps.map((step) => <StepRow step={step} key={step.id} />)}
      </ol> : <p className="execution-timeline-state">{phaseLabel(timeline.phase)}</p>}
    </details>
  );
}
