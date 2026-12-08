"use client";

import { isToolUIPart, type UIMessage } from "ai";
import { useEffect, useMemo } from "react";
import type { RunLedgerEntry } from "@/components/workspace/workspace-utility-deck-host";
import {
  buildPreviewDocument,
  shortToolName,
} from "@/components/workspace/ide-workspace-utils";
import { useChatBranchController } from "@/hooks/use-chat-branch-controller";
import {
  useContextContributionAction,
  usePromptContextContributions,
} from "@/hooks/use-context-inspector-controller";
import { useProviderModelPresentation } from "@/hooks/use-provider-model-presentation";
import { useStableEvent } from "@/hooks/use-stable-event";
import type { UserToolPolicy } from "@/lib/agent-access";
import type { EditorFile, EditorSnapshot } from "@/lib/editor-types";

type ProviderOptions = Parameters<typeof useProviderModelPresentation>[0];
type BranchOptions = Parameters<typeof useChatBranchController>[0];
type ContextOptions = Omit<Parameters<typeof usePromptContextContributions>[0], "contextWindowTokens">;
type ContextActionOptions = Parameters<typeof useContextContributionAction>[0];

interface ThreadSummary {
  readonly id: string;
  readonly title: string;
}

export interface WorkspaceSessionPresentationOptions {
  readonly provider: ProviderOptions;
  readonly branch: Omit<BranchOptions, "pendingApprovals">;
  readonly context: ContextOptions;
  readonly contextActions: ContextActionOptions;
  readonly files: EditorFile[];
  readonly activePath: string;
  readonly selection: EditorSnapshot["selection"];
  readonly messages: UIMessage[];
  readonly threadId: string;
  readonly threadHistory: readonly ThreadSummary[];
  readonly hasGitRepository: boolean;
  readonly setSourceControlOpen: (open: boolean) => void;
  readonly resetSourceControl: () => void;
  readonly persistUserToolPolicy: (policy: UserToolPolicy) => Promise<void>;
  readonly showNotice: (message: string) => void;
}

export function useWorkspaceSessionPresentation({
  provider,
  branch,
  context,
  contextActions,
  files,
  activePath,
  selection,
  messages,
  threadId,
  threadHistory,
  hasGitRepository,
  setSourceControlOpen,
  resetSourceControl,
  persistUserToolPolicy,
  showNotice,
}: WorkspaceSessionPresentationOptions) {
  const model = useProviderModelPresentation(provider);
  const toolParts = useMemo(
    () => messages.flatMap((message) => message.parts.filter(isToolUIPart)),
    [messages],
  );
  const pendingApprovals = toolParts.filter((part) => part.state === "approval-requested").length;
  const branchController = useChatBranchController({ ...branch, pendingApprovals });
  const completedTools = toolParts.filter((part) => part.state === "output-available").length;
  const runLedgerEntries = useMemo<RunLedgerEntry[]>(() => toolParts.map((part, index) => ({
    id: part.toolCallId,
    indexLabel: String(index + 1).padStart(2, "0"),
    name: part.type === "dynamic-tool" ? shortToolName(part.toolName) : shortToolName(part.type),
    stateLabel: part.state.replaceAll("-", " "),
    tone: part.state === "output-available"
      ? "complete"
      : part.state === "approval-requested"
        ? "waiting"
        : "active",
  })), [toolParts]);
  const selectionLabel = selection?.selectedText
    ? `L${selection.startLineNumber}–${selection.endLineNumber}`
    : `${files.length} files`;
  const activeThread = threadHistory.find((thread) => thread.id === threadId);
  const { contributions: contextContributions, totals: contextTotals } = usePromptContextContributions({
    ...context, contextWindowTokens: model.modelContext.inputBudgetTokens,
  });
  const preview = useMemo(() => buildPreviewDocument(files, activePath), [activePath, files]);

  useEffect(() => {
    if (hasGitRepository) return;
    const timeout = window.setTimeout(() => {
      setSourceControlOpen(false);
      resetSourceControl();
    }, 0);
    return () => window.clearTimeout(timeout);
  }, [hasGitRepository, resetSourceControl, setSourceControlOpen]);

  const saveUserToolPolicy = useStableEvent(async (policy: UserToolPolicy) => {
    await persistUserToolPolicy(policy);
    showNotice("Approve for me policy saved.");
  });
  const handleContextContributionAction = useContextContributionAction(contextActions);

  return {
    ...model,
    toolParts,
    pendingApprovals,
    completedTools,
    runLedgerEntries,
    selectionLabel,
    activeThread,
    contextContributions,
    estimatedContextTokens: contextTotals.estimatedTokens,
    preview,
    saveUserToolPolicy,
    handleContextContributionAction,
    ...branchController,
  } as const;
}
