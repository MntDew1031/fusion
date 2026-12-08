import { isReasoningUIPart, isTextUIPart, isToolUIPart, type UIMessage } from "ai";
import { projectChatMessageParts } from "@/lib/chat-message-parts";
import { toolArgumentPreview, toolExecutionState, type ToolExecutionPhase } from "@/lib/chat-ui-types";
import { toolExecutionReceipt, type ToolExecutionReceipt } from "@/lib/tool-execution-receipt";

export type ExecutionTimelineEntryKind = "reasoning" | "tool" | "response";
export type ExecutionTimelineEventKind =
  | "step-start"
  | "reasoning"
  | "tool-input"
  | "approval-requested"
  | "approval-responded"
  | "tool-output"
  | "tool-denied"
  | "tool-error"
  | "response"
  | "reconnect"
  | "stopped"
  | "timeout"
  | "error"
  | "final";

export interface ExecutionTimelineRuntime {
  readonly streaming?: boolean;
  readonly reconnecting?: boolean;
  readonly stopped?: boolean;
  readonly timedOut?: boolean;
  readonly error?: string | null;
}

export interface ExecutionTimelineEvent {
  readonly id: string;
  readonly kind: ExecutionTimelineEventKind;
  readonly phase: ToolExecutionPhase;
  readonly step: number;
  readonly partIndex?: number;
  readonly toolCallId?: string;
  readonly detail: string;
}

export interface ExecutionTimelineEntry {
  readonly id: string;
  readonly kind: ExecutionTimelineEntryKind;
  readonly label: string;
  readonly detail: string;
  readonly phase: ToolExecutionPhase;
  readonly receipt?: ToolExecutionReceipt;
}

export interface ExecutionTimelineStep {
  readonly id: string;
  readonly index: number;
  readonly phase: ToolExecutionPhase;
  readonly entries: readonly ExecutionTimelineEntry[];
}

export interface ExecutionTimeline {
  readonly events: readonly ExecutionTimelineEvent[];
  readonly steps: readonly ExecutionTimelineStep[];
  readonly toolCount: number;
  readonly phase: ToolExecutionPhase;
  readonly active: boolean;
  readonly shouldRender: boolean;
}

function readableToolName(part: UIMessage["parts"][number]) {
  if (!isToolUIPart(part)) return "Tool";
  const raw = part.type === "dynamic-tool" ? part.toolName : part.type.slice("tool-".length);
  const words = raw
    .replace(/^Mastra_/, "")
    .replaceAll("_", " ")
    .replaceAll(/([a-z])([A-Z])/g, "$1 $2")
    .trim()
    .toLowerCase();
  return words.replace(/^./, (letter) => letter.toUpperCase()) || "Tool";
}

function aggregatePhase(phases: readonly ToolExecutionPhase[], streaming: boolean): ToolExecutionPhase {
  if (phases.includes("failed")) return "failed";
  if (phases.includes("timeout")) return "timeout";
  if (phases.includes("approval")) return "approval";
  if (phases.includes("reconnecting")) return "reconnecting";
  if (phases.includes("running") || streaming) return "running";
  if (phases.includes("stopped")) return "stopped";
  if (phases.includes("denied")) return "denied";
  if (phases.includes("queued")) return "queued";
  return "complete";
}

function runtimeOptions(runtime: boolean | ExecutionTimelineRuntime): ExecutionTimelineRuntime {
  return typeof runtime === "boolean" ? { streaming: runtime } : runtime;
}

function toolEventKind(state: string): ExecutionTimelineEventKind {
  if (state === "approval-requested") return "approval-requested";
  if (state === "approval-responded") return "approval-responded";
  if (state === "output-available") return "tool-output";
  if (state === "output-error") return "tool-error";
  if (state === "output-denied") return "tool-denied";
  return "tool-input";
}

function terminalEvent(
  messageId: string,
  step: number,
  runtime: ExecutionTimelineRuntime,
  projectedPhase: ToolExecutionPhase,
): ExecutionTimelineEvent | null {
  if (runtime.error) return { id: `${messageId}-error`, kind: "error", phase: "failed", step, detail: runtime.error };
  if (runtime.timedOut) return { id: `${messageId}-timeout`, kind: "timeout", phase: "timeout", step, detail: "Response timed out" };
  if (runtime.stopped) return { id: `${messageId}-stopped`, kind: "stopped", phase: "stopped", step, detail: "Stopped by the user" };
  if (runtime.reconnecting) return { id: `${messageId}-reconnect`, kind: "reconnect", phase: "reconnecting", step, detail: "Reconnecting to the stream" };
  if (!runtime.streaming && projectedPhase === "complete") {
    return { id: `${messageId}-final`, kind: "final", phase: "complete", step, detail: "Response finalized" };
  }
  return null;
}

/**
 * Projects the durable AI SDK message parts into an ordered execution summary.
 * `step-start` is the persisted Mastra/AI SDK boundary; native tool parts are
 * the only source of executable activity. Text that merely resembles a tool
 * request never enters this projection and is never treated as executed.
 */
export function projectExecutionTimeline(
  message: UIMessage,
  runtime: boolean | ExecutionTimelineRuntime = false,
): ExecutionTimeline {
  const options = runtimeOptions(runtime);
  const streaming = Boolean(options.streaming);
  if (message.role !== "assistant") {
    return { events: [], steps: [], toolCount: 0, phase: "complete", active: false, shouldRender: false };
  }

  const events: ExecutionTimelineEvent[] = [];
  const steps: Array<{ id: string; entries: ExecutionTimelineEntry[] }> = [];
  let current: { id: string; entries: ExecutionTimelineEntry[] } | null = null;
  let toolCount = 0;
  let boundaryCount = 0;

  const ensureStep = () => {
    if (!current) {
      current = { id: `${message.id}-step-${steps.length + 1}`, entries: [] };
      steps.push(current);
    }
    return current;
  };

  for (const { part, originalIndex } of projectChatMessageParts(message.parts)) {
    if (part.type === "step-start") {
      boundaryCount += 1;
      current = { id: `${message.id}-step-${steps.length + 1}`, entries: [] };
      steps.push(current);
      events.push({
        id: `${message.id}-boundary-${boundaryCount}`,
        kind: "step-start",
        phase: "queued",
        step: steps.length,
        partIndex: originalIndex,
        detail: `Step ${steps.length} started`,
      });
      continue;
    }

    const step = ensureStep();
    if (isToolUIPart(part)) {
      toolCount += 1;
      const state = toolExecutionState(part.state);
      step.entries.push({
        id: part.toolCallId,
        kind: "tool",
        label: readableToolName(part),
        detail: toolArgumentPreview(part.input) || state.label,
        phase: state.phase,
        receipt: toolExecutionReceipt(part),
      });
      events.push({
        id: `${part.toolCallId}-${part.state}`,
        kind: toolEventKind(part.state),
        phase: state.phase,
        step: steps.indexOf(step) + 1,
        partIndex: originalIndex,
        toolCallId: part.toolCallId,
        detail: toolArgumentPreview(part.input) || state.label,
      });
      continue;
    }

    if (isReasoningUIPart(part) && part.text.trim() && !step.entries.some((entry) => entry.kind === "reasoning")) {
      step.entries.push({
        id: `${step.id}-reasoning`,
        kind: "reasoning",
        label: "Reasoning",
        detail: part.state === "streaming" ? "Working notes streaming" : "Working notes captured",
        phase: part.state === "streaming" ? "running" : "complete",
      });
      events.push({
        id: `${step.id}-reasoning-${originalIndex}`,
        kind: "reasoning",
        phase: part.state === "streaming" ? "running" : "complete",
        step: steps.indexOf(step) + 1,
        partIndex: originalIndex,
        detail: part.state === "streaming" ? "Working notes streaming" : "Working notes captured",
      });
      continue;
    }

    if (isTextUIPart(part) && part.text.trim() && !part.text.startsWith("[Fusion attachment:")) {
      const existing = step.entries.find((entry) => entry.kind === "response");
      const responsePhase: ToolExecutionPhase = part.state === "streaming" || streaming ? "running" : "complete";
      const response: ExecutionTimelineEntry = {
        id: existing?.id ?? `${step.id}-response`,
        kind: "response",
        label: "Response",
        detail: responsePhase === "running" ? "Composing final answer" : "Final answer ready",
        phase: responsePhase,
      };
      if (existing) step.entries.splice(step.entries.indexOf(existing), 1, response);
      else step.entries.push(response);
      events.push({
        id: `${step.id}-response-${originalIndex}`,
        kind: "response",
        phase: responsePhase,
        step: steps.indexOf(step) + 1,
        partIndex: originalIndex,
        detail: response.detail,
      });
    }
  }

  const nonEmpty = steps.filter((step) => step.entries.length > 0);
  const projected = nonEmpty.map<ExecutionTimelineStep>((step, index) => ({
    id: step.id,
    index: index + 1,
    phase: aggregatePhase(step.entries.map((entry) => entry.phase), streaming && index === nonEmpty.length - 1),
    entries: step.entries,
  }));
  const projectedPhase = aggregatePhase(projected.map((step) => step.phase), streaming);
  const terminal = terminalEvent(message.id, Math.max(1, steps.length), options, projectedPhase);
  if (terminal) events.push(terminal);
  const phase = terminal && terminal.phase !== "complete" ? terminal.phase : projectedPhase;

  return {
    events,
    steps: projected,
    toolCount,
    phase,
    active: phase === "running" || phase === "reconnecting" || phase === "approval",
    shouldRender: toolCount > 0 && (boundaryCount > 1 || toolCount > 1),
  };
}
