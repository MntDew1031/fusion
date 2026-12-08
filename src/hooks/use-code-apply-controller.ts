"use client";

import { isToolUIPart, type UIMessage } from "ai";
import { useCallback, useEffect, type Dispatch, type RefObject, type SetStateAction } from "react";
import type { AssistantCodeFileProposal } from "@/components/chat-message-content";
import {
  type CodeReviewActionResult,
  type PendingAssistantCodeApply,
  type PendingReviewConflict,
  type WorkspaceCodeReviewDialogHostHandle,
} from "@/components/workspace/workspace-code-review-dialog-host";
import { isFileChange, isRecord, languageForPath } from "@/components/workspace/ide-workspace-utils";
import type { ServerWorkspaceDescriptor } from "@/hooks/use-workspace-connection-controller";
import { WorkspaceConflictError } from "@/hooks/use-workspace-server-mutations";
import {
  codeApplyPathSchema,
  codeApplyReceiptResultSchema,
  type CodeApplyReceiptRequest,
  type CodeApplyReceiptResult,
} from "@/lib/code-apply-contract";
import { executeApprovedCodeApply } from "@/lib/code-apply-gate";
import type { EditorFile, FileChange } from "@/lib/editor-types";
import type { WorkspacePreference } from "@/lib/workspace-config";
import type { WorkspaceCheckpoint } from "@/hooks/use-workspace-recovery-controller";

type CaptureCheckpoint = (
  label: string,
  source: WorkspaceCheckpoint["source"],
  files: readonly EditorFile[],
  activePath: string,
) => WorkspaceCheckpoint | undefined;

type ApplyChangesResult = {
  outcome: "applied" | "conflict" | "failed";
  checkpointId: string | null;
  detail: string | null;
};

interface CodeApplyControllerOptions {
  readonly enabled: boolean;
  readonly threadId: string;
  readonly messages: readonly UIMessage[];
  readonly files: readonly EditorFile[];
  readonly activePath: string;
  readonly workspacePreference: WorkspacePreference;
  readonly serverWorkspace: ServerWorkspaceDescriptor;
  readonly dialogRef: RefObject<WorkspaceCodeReviewDialogHostHandle | null>;
  readonly appliedToolCalls: RefObject<Set<string>>;
  readonly approvedToolSelections: RefObject<Map<string, Map<string, string>>>;
  readonly setFiles: Dispatch<SetStateAction<EditorFile[]>>;
  readonly setActivePath: Dispatch<SetStateAction<string>>;
  readonly setOpenPaths: Dispatch<SetStateAction<string[]>>;
  readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
  readonly captureCheckpoint: CaptureCheckpoint;
  readonly recordActivity: (amount?: number) => void;
  readonly setNotice: Dispatch<SetStateAction<string | null>>;
  readonly writeServerFileBundle: (
    changes: readonly FileChange[],
    expectedByPath?: ReadonlyMap<string, string>,
  ) => Promise<string | null>;
  readonly synchronizeClientFiles: (files: EditorFile[]) => void;
  readonly synchronizeClientActivePath: (path: string) => void;
}

export function useCodeApplyController({
  enabled,
  threadId,
  messages,
  files,
  activePath,
  workspacePreference,
  serverWorkspace,
  dialogRef,
  appliedToolCalls,
  approvedToolSelections,
  setFiles,
  setActivePath,
  setOpenPaths,
  setIdeOpen,
  captureCheckpoint,
  recordActivity,
  setNotice,
  writeServerFileBundle,
  synchronizeClientFiles,
  synchronizeClientActivePath,
}: CodeApplyControllerOptions) {
  const recordCodeApplyReceipt = useCallback(async (
    proposal: PendingAssistantCodeApply,
    policyDecision: CodeApplyReceiptRequest["policyDecision"],
    outcome: CodeApplyReceiptRequest["outcome"],
    checkpointId: string | null,
    detail: string | null = null,
  ): Promise<CodeApplyReceiptResult> => {
    const request: CodeApplyReceiptRequest = {
      executionId: proposal.executionId,
      threadId,
      sourceMessageId: proposal.sourceMessageId,
      sourcePartIndex: proposal.sourcePartIndex,
      workspaceMode: workspacePreference.mode,
      workspaceConnectionId: workspacePreference.mode === "server" ? serverWorkspace.connectionId : undefined,
      workspaceRoot: workspacePreference.mode === "server" ? serverWorkspace.workspaceRoot : ".",
      path: proposal.change.path,
      language: proposal.change.language,
      mode: proposal.change.mode,
      baseVersion: proposal.baseVersion,
      beforeContent: proposal.beforeContent,
      proposedContent: proposal.change.content,
      policyDecision,
      outcome,
      checkpointId,
      detail,
    };
    const response = await fetch("/api/code-apply-receipts", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(request),
    });
    const payload = await response.json().catch(() => null) as unknown;
    if (!response.ok) {
      const message = isRecord(payload) && typeof payload.error === "string"
        ? payload.error
        : "Fusion could not record the Code Apply review.";
      throw new Error(message);
    }
    const receipt = codeApplyReceiptResultSchema.safeParse(isRecord(payload) ? payload.receipt : null);
    if (!receipt.success) throw new Error("Fusion received an invalid Code Apply workflow receipt.");
    return receipt.data;
  }, [serverWorkspace.connectionId, serverWorkspace.workspaceRoot, threadId, workspacePreference.mode]);

  const applyChanges = useCallback(async (
    changes: FileChange[],
    expectedByPath?: ReadonlyMap<string, string>,
    options?: { checkpoint?: WorkspaceCheckpoint; assistantReceipt?: PendingAssistantCodeApply },
  ): Promise<ApplyChangesResult> => {
    const checkpoint = options?.checkpoint ?? captureCheckpoint(
      changes.length === 1 ? `Before Fusion changed ${changes[0]?.path ?? "a file"}` : `Before Fusion changed ${changes.length} files`,
      "agent",
      files,
      activePath,
    );
    const checkpointId = checkpoint?.id ?? null;
    if (changes.length === 0) return { outcome: "failed", checkpointId, detail: "No approved changes were supplied." };
    const commitToEditor = () => {
      setFiles((currentFiles) => {
        const next = [...currentFiles];
        for (const change of changes) {
          const index = next.findIndex((file) => file.path === change.path);
          if (index >= 0) {
            next[index] = { path: change.path, language: change.language, content: change.content, version: next[index].version + 1 };
          } else {
            next.push({ path: change.path, language: change.language, content: change.content, version: 2 });
          }
        }
        synchronizeClientFiles(next);
        return next;
      });

      const lastPath = changes.at(-1)?.path;
      if (lastPath) {
        synchronizeClientActivePath(lastPath);
        setActivePath(lastPath);
        setOpenPaths((current) => (current.includes(lastPath) ? current : [...current, lastPath]));
        setIdeOpen(true);
      }
      recordActivity(changes.length);
    };

    if (workspacePreference.mode === "server") {
      try {
        const savedCheckpointId = await writeServerFileBundle(changes, expectedByPath);
        commitToEditor();
        setNotice(`Saved ${changes.length} approved change${changes.length === 1 ? "" : "s"} to ${serverWorkspace.label} as one rollback-safe bundle.`);
        return { outcome: "applied", checkpointId: savedCheckpointId ?? checkpointId, detail: null };
      } catch (error) {
        if (error instanceof WorkspaceConflictError) {
          setFiles((currentFiles) => {
            const next = currentFiles.filter((file) => !error.conflicts.some((conflict) => conflict.path === file.path && !conflict.exists));
            for (const conflict of error.conflicts) {
              if (!conflict.exists) continue;
              const index = next.findIndex((file) => file.path === conflict.path);
              const refreshed = { path: conflict.path, language: conflict.language, content: conflict.currentContent, version: (index >= 0 ? next[index].version : 0) + 1 };
              if (index >= 0) next[index] = refreshed;
              else next.push(refreshed);
            }
            synchronizeClientFiles(next);
            return next;
          });
          dialogRef.current?.openConflict({
            changes,
            conflicts: error.conflicts,
            message: error.message,
            checkpoint,
            assistantReceipt: options?.assistantReceipt,
          });
          setNotice("Workspace changed after review. Compare the refreshed files before applying again.");
          return { outcome: "conflict", checkpointId, detail: error.message };
        }
        const detail = error instanceof Error ? error.message : "The approved file bundle could not be saved.";
        setNotice(detail);
        return { outcome: "failed", checkpointId, detail };
      }
    }
    commitToEditor();
    return { outcome: "applied", checkpointId, detail: null };
  }, [activePath, captureCheckpoint, dialogRef, files, recordActivity, serverWorkspace.label, setActivePath, setFiles, setIdeOpen, setNotice, setOpenPaths, synchronizeClientActivePath, synchronizeClientFiles, workspacePreference.mode, writeServerFileBundle]);

  const stageAssistantCodeApply = useCallback((proposal: AssistantCodeFileProposal) => {
    const pathResult = codeApplyPathSchema.safeParse(proposal.path.trim());
    if (!pathResult.success) {
      setNotice("This code-card path is not a canonical path inside the active workspace.");
      return;
    }
    const current = files.find((file) => file.path === pathResult.data);
    dialogRef.current?.openAssistant({
      beforeContent: current?.content ?? "",
      baseVersion: current?.version ?? 0,
      executionId: globalThis.crypto?.randomUUID?.() ?? `code-apply-${Date.now()}-${Math.random().toString(36).slice(2)}`,
      sourceMessageId: proposal.sourceMessageId ?? `assistant-${threadId}`,
      sourcePartIndex: proposal.sourcePartIndex ?? 0,
      change: {
        path: pathResult.data,
        language: current?.language ?? languageForPath(pathResult.data),
        content: proposal.content,
        mode: current ? "overwrite" : "create",
        explanation: "Apply the assistant code block after explicit human review.",
      },
    });
  }, [dialogRef, files, setNotice, threadId]);

  const rejectAssistantCodeProposal = useCallback(async (proposal: PendingAssistantCodeApply) => {
    try {
      await recordCodeApplyReceipt(proposal, "rejected", "rejected", null, "Rejected in the human review gate.");
      return null;
    } catch (error) {
      return error instanceof Error ? error.message : "The rejected review could not be recorded.";
    }
  }, [recordCodeApplyReceipt]);

  const applyAssistantCodeProposal = useCallback(async (proposal: PendingAssistantCodeApply): Promise<CodeReviewActionResult> => {
    const { change, beforeContent } = proposal;
    try {
      const { reviewed, mutation: result } = await executeApprovedCodeApply({
        recordReviewed: () => recordCodeApplyReceipt(proposal, "approved", "reviewed", null, "Explicitly approved in the Code Apply review gate."),
        mutate: () => applyChanges(
          [change],
          change.mode === "overwrite" ? new Map([[change.path, beforeContent]]) : undefined,
          { assistantReceipt: proposal },
        ),
        recordOutcome: (mutation) => recordCodeApplyReceipt(
          proposal,
          "approved",
          mutation.outcome,
          mutation.checkpointId,
          mutation.detail,
        ).then(() => undefined),
      });
      if (result.outcome === "applied") {
        setNotice(`Applied ${change.path} · durable workflow ${reviewed.workflowRunId.slice(0, 8)}.`);
        return { close: true };
      }
      if (result.outcome === "conflict") return { close: false };
      return { close: false, error: result.detail ?? "The approved Code Apply operation could not be completed." };
    } catch (error) {
      return { close: false, error: error instanceof Error ? error.message : "The approved Code Apply operation could not be recorded." };
    }
  }, [applyChanges, recordCodeApplyReceipt, setNotice]);

  const applyReviewConflict = useCallback(async (activeConflict: PendingReviewConflict): Promise<CodeReviewActionResult> => {
    const currentByPath = new Map(activeConflict.conflicts.map((conflict) => [conflict.path, conflict]));
    const rebasedChanges = activeConflict.changes.map((change) => ({
      ...change,
      mode: currentByPath.get(change.path)?.exists ? "overwrite" as const : "create" as const,
    }));
    const expectedByPath = new Map(
      activeConflict.conflicts
        .filter((conflict) => conflict.exists)
        .map((conflict) => [conflict.path, conflict.currentContent]),
    );
    const result = await applyChanges(rebasedChanges, expectedByPath, {
      checkpoint: activeConflict.checkpoint,
      assistantReceipt: activeConflict.assistantReceipt,
    });
    if (activeConflict.assistantReceipt) {
      try {
        await recordCodeApplyReceipt(
          activeConflict.assistantReceipt,
          "approved",
          result.outcome,
          result.checkpointId,
          result.detail ?? "Reapplied after explicit stale-base review.",
        );
      } catch (error) {
        setNotice(error instanceof Error ? error.message : "The conflict retry receipt could not be recorded.");
      }
    }
    if (result.outcome === "applied") return { close: true };
    if (result.outcome === "conflict") return { close: false };
    return { close: false, error: result.detail ?? "The reviewed proposal could not be applied." };
  }, [applyChanges, recordCodeApplyReceipt, setNotice]);

  useEffect(() => {
    if (!enabled) return;
    for (const message of messages) {
      for (const part of message.parts) {
        if (!isToolUIPart(part) || part.state !== "output-available" || appliedToolCalls.current.has(part.toolCallId)) continue;

        let changes: FileChange[] = [];
        if (part.type === "tool-applyCodeChange" && isFileChange(part.output)) changes = [part.output];
        if ((part.type === "tool-multiFileImplementation" || part.type === "tool-workflow-multiFileImplementation") && isRecord(part.output)) {
          const workflowResult = isRecord(part.output.result) ? part.output.result : part.output;
          if (Array.isArray(workflowResult.files)) changes = workflowResult.files.filter(isFileChange);
        }

        const approvedSelection = approvedToolSelections.current.get(part.toolCallId);
        if (approvedSelection) {
          changes = changes.flatMap((change) => approvedSelection.has(change.path)
            ? [{ ...change, content: approvedSelection.get(change.path) ?? "" }]
            : []);
        }
        if (changes.length > 0) void applyChanges(changes);
        approvedToolSelections.current.delete(part.toolCallId);
        appliedToolCalls.current.add(part.toolCallId);
      }
    }
  }, [appliedToolCalls, applyChanges, approvedToolSelections, enabled, messages]);

  return {
    stageAssistantCodeApply,
    rejectAssistantCodeProposal,
    applyAssistantCodeProposal,
    applyReviewConflict,
  };
}
