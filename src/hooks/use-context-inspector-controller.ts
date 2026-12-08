"use client";

import { useCallback, useMemo, useState } from "react";
import { useStableEvent } from "@/hooks/use-stable-event";
import type { PendingComposerAttachment } from "@/lib/chat-attachment-types";
import {
  buildContextContributions,
  contextContributionTotals,
  type ContextContribution,
} from "@/lib/context-contributions";
import type { EditorFile, EditorSnapshot } from "@/lib/editor-types";

export function usePromptContextScope(getSnapshot: () => EditorSnapshot) {
  const [inspectorOpen, setInspectorOpen] = useState(false);
  const [excludedPaths, setExcludedPaths] = useState<string[]>([]);
  const getScopedSnapshot = useCallback(() => {
    const snapshot = getSnapshot();
    const excluded = new Set(excludedPaths);
    const includedFiles = snapshot.files.filter((file) => !excluded.has(file.path));
    const activePathIncluded = includedFiles.some((file) => file.path === snapshot.activePath);
    return {
      ...snapshot,
      files: includedFiles,
      activePath: activePathIncluded ? snapshot.activePath : includedFiles[0]?.path ?? "",
      selection: activePathIncluded ? snapshot.selection : null,
    };
  }, [excludedPaths, getSnapshot]);
  const excludePath = useCallback((path: string) => {
    setExcludedPaths((current) => current.includes(path) ? current : [...current, path]);
  }, []);
  const restorePath = useCallback((path: string) => {
    setExcludedPaths((current) => current.filter((candidate) => candidate !== path));
  }, []);
  return {
    inspectorOpen,
    setInspectorOpen,
    excludedPaths,
    getScopedSnapshot,
    excludePath,
    restorePath,
  };
}

export function usePromptContextContributions({
  files,
  activePath,
  excludedPaths,
  conversationText,
  conversationMessageCount,
  attachments,
  contextWindowTokens,
}: {
  readonly files: readonly EditorFile[];
  readonly activePath: string;
  readonly excludedPaths: readonly string[];
  readonly conversationText: string;
  readonly conversationMessageCount: number;
  readonly attachments: readonly PendingComposerAttachment[];
  readonly contextWindowTokens: number;
}) {
  const contributions = useMemo(() => buildContextContributions([
    ...(conversationMessageCount > 0 ? [{
      id: "conversation-history",
      label: "Conversation history",
      detail: `${conversationMessageCount} saved message${conversationMessageCount === 1 ? "" : "s"}`,
      kind: "conversation" as const,
      text: conversationText,
    }] : []),
    ...files.map((file) => {
      const included = !excludedPaths.includes(file.path);
      return {
        id: `workspace-file:${file.path}`,
        label: file.path,
        detail: file.path === activePath ? "Active workspace file" : "Workspace file",
        kind: "workspace-file" as const,
        text: file.content,
        included,
        action: included ? "exclude" as const : "restore" as const,
        targetId: file.path,
      };
    }),
    ...attachments.map((attachment) => ({
      id: `attachment:${attachment.id}`,
      label: attachment.part.filename ?? "Attachment",
      detail: attachment.kind === "image" ? "Pending image attachment" : "Pending text attachment",
      kind: "attachment" as const,
      byteCount: attachment.bytes,
      action: "remove" as const,
      targetId: attachment.id,
    })),
  ]), [activePath, attachments, conversationMessageCount, conversationText, excludedPaths, files]);
  const totals = useMemo(() => contextContributionTotals(contributions, contextWindowTokens), [contributions, contextWindowTokens]);
  return { contributions, totals };
}

export function useContextContributionAction({
  excludePath,
  restorePath,
  removeAttachment,
  onNotice,
}: {
  readonly excludePath: (path: string) => void;
  readonly restorePath: (path: string) => void;
  readonly removeAttachment: (id: string) => void;
  readonly onNotice: (message: string) => void;
}) {
  return useStableEvent((contribution: ContextContribution) => {
    if (contribution.action === "exclude") {
      excludePath(contribution.targetId);
      onNotice(`${contribution.label} excluded from prompt context.`);
    } else if (contribution.action === "restore") {
      restorePath(contribution.targetId);
      onNotice(`${contribution.label} restored to prompt context.`);
    } else if (contribution.action === "remove") {
      removeAttachment(contribution.targetId);
      onNotice(`${contribution.label} removed from this prompt.`);
    }
  });
}
