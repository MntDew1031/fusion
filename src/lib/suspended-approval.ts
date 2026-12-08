import type { AgentRun } from "@mastra/core/agent";
import { isToolUIPart, type DynamicToolUIPart, type ToolUIPart, type UIMessage } from "ai";
import { isWebCodeWorkspaceTool } from "./web-companion-copy";

type ApprovalToolPart = ToolUIPart | DynamicToolUIPart;

export function getApprovalTargets(messages: UIMessage[], approvedOnly = false) {
  const targets = new Set<string>();
  if (messages.at(-1)?.role !== "assistant") return targets;

  // The Mastra transport resumes every composite approval in assistant
  // history when the final message is from the assistant.
  for (const message of messages) {
    if (message.role !== "assistant") continue;
    for (const part of message.parts) {
      if (!isToolUIPart(part) || part.state !== "approval-responded") continue;
      if (approvedOnly && part.approval?.approved !== true) continue;
      const id = part.approval?.id;
      if (typeof id !== "string") continue;
      const separator = id.lastIndexOf("::");
      const callId = id.slice(separator + 2);
      if (separator > 0 && callId && callId === part.toolCallId) targets.add(id);
    }
  }
  return targets;
}

export function companionApprovalAvailability(targets: ReadonlySet<string>, runs: AgentRun[]) {
  const pending = new Map<string, string | undefined>(runs.flatMap((run) => run.toolCalls
    .filter((call) => call.requiresApproval && call.toolCallId)
    .map((call) => [`${run.runId}::${call.toolCallId}`, call.toolName] as const)));

  const names = [...targets].map((target) => pending.get(target));
  if (names.some((name) => name && isWebCodeWorkspaceTool(name))) return "code-workspace";
  if (names.some((name) => !name)) return "stale";
  return "available";
}

export async function suspendedApprovalWorkspace(
  targets: ReadonlySet<string>,
  runs: AgentRun[],
  scope: { threadId: string; resourceId: string; workspaceKey: string; workspaceRoot?: string },
  loadSnapshot: (runId: string) => Promise<{
    runId: string;
    status: string;
    requestContext?: Record<string, unknown>;
  } | null>,
) {
  const pending = new Map<string, string>(runs
    .filter((run) => run.threadId === scope.threadId && run.resourceId === scope.resourceId)
    .flatMap((run) => run.toolCalls
      .filter((call) => call.requiresApproval && call.toolCallId && call.toolName)
      .map((call) => [`${run.runId}::${call.toolCallId}`, run.runId] as const)));
  const runIds = new Set<string>();
  for (const target of targets) {
    const runId = pending.get(target);
    if (!runId) return "stale";
    runIds.add(runId);
  }
  for (const runId of runIds) {
    const snapshot = await loadSnapshot(runId);
    if (snapshot?.runId !== runId || snapshot.status !== "suspended") return "stale";
    const vault = snapshot.requestContext?.["memory-vault"];
    if (!vault || typeof vault !== "object" || !("workspaceKey" in vault) || typeof vault.workspaceKey !== "string") return "stale";
    if (vault.workspaceKey !== scope.workspaceKey
      || (scope.workspaceRoot !== undefined && snapshot.requestContext?.["workspace-root"] !== scope.workspaceRoot)) return "server-changed";
  }
  return "available";
}

const STATIC_TOOL_TYPES = new Map<string, `tool-${string}`>([
  ["applycodechange", "tool-applyCodeChange"],
  ["multifileimplementation", "tool-multiFileImplementation"],
  ["runterminalcommand", "tool-runTerminalCommand"],
  ["verifyworkspace", "tool-verifyWorkspace"],
]);

function normalizedToolName(toolName: string) {
  return toolName.replaceAll(/[^a-zA-Z0-9]/g, "").toLowerCase();
}

function restoredToolPart(
  runId: string,
  toolCall: AgentRun["toolCalls"][number],
): ApprovalToolPart | null {
  const toolCallId = toolCall.toolCallId?.trim();
  const toolName = toolCall.toolName?.trim();
  if (!toolCall.requiresApproval || !toolCallId || !toolName) return null;

  const shared = {
    toolCallId,
    state: "approval-requested" as const,
    input: toolCall.args ?? {},
    approval: { id: `${runId}::${toolCallId}` },
  };
  const staticType = STATIC_TOOL_TYPES.get(normalizedToolName(toolName));
  return staticType
    ? { type: staticType, ...shared }
    : { type: "dynamic-tool", toolName, ...shared };
}

function completedToolCallIds(messages: UIMessage[]) {
  const completed = new Set<string>();
  for (const message of messages) {
    for (const part of message.parts) {
      if (typeof part !== "object" || part === null || !("toolCallId" in part) || typeof part.toolCallId !== "string") continue;
      if (!("state" in part) || typeof part.state !== "string") continue;
      if (["output-available", "output-error", "output-denied"].includes(part.state)) completed.add(part.toolCallId);
    }
  }
  return completed;
}

/**
 * Mastra persists approval snapshots independently of conversation memory.
 * Rehydrate those snapshots as AI SDK v6 tool parts so the existing chat
 * transport can resume the exact run after a page reload or process restart.
 */
export function mergeSuspendedApprovals(
  messages: UIMessage[],
  runs: AgentRun[],
): UIMessage[] {
  const completed = completedToolCallIds(messages);
  const candidates = runs
    .flatMap((run) => run.toolCalls.map((toolCall) => restoredToolPart(run.runId, toolCall)))
    .filter((part): part is ApprovalToolPart => part !== null);
  const restored = candidates.filter((part) => !completed.has(part.toolCallId));

  if (restored.length === 0) return messages;

  const restoredIds = new Set(restored.map((part) => part.toolCallId));
  const withoutStalePendingCopies = messages.flatMap((message) => {
    const parts = message.parts.filter((part) => {
      if (typeof part !== "object" || part === null || !("toolCallId" in part)) return true;
      if (typeof part.toolCallId !== "string" || !restoredIds.has(part.toolCallId)) return true;
      return "state" in part && typeof part.state === "string" && ["output-available", "output-error", "output-denied"].includes(part.state);
    });
    return parts.length > 0 ? [{ ...message, parts }] : [];
  });

  return [...withoutStalePendingCopies, {
    id: `fusion-restored-approval-${runs[0]?.runId.slice(0, 80) ?? "pending"}-${restored.length}`,
    role: "assistant" as const,
    metadata: {
      createdAt: new Date().toISOString(),
      status: "complete",
      recoveredApprovalCount: restored.length,
    },
    parts: restored,
  }];
}

export function recoveredApprovalCount(message: UIMessage) {
  if (typeof message.metadata === "object"
    && message.metadata !== null
    && "recoveredApprovalCount" in message.metadata
    && typeof message.metadata.recoveredApprovalCount === "number") {
    return message.metadata.recoveredApprovalCount;
  }
  if (typeof message.metadata !== "object" || message.metadata === null || !("fusion" in message.metadata)) return 0;
  const fusion = message.metadata.fusion;
  if (typeof fusion !== "object" || fusion === null || !("recoveredApproval" in fusion) || fusion.recoveredApproval !== true) return 0;
  return "count" in fusion && typeof fusion.count === "number" ? fusion.count : 1;
}
