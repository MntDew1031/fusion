import "server-only";

import { createHash } from "node:crypto";
import {
  codeApplyReceiptEventSchema,
  codeApplyReceiptRequestSchema,
  type CodeApplyReceiptEvent,
  type CodeApplyReceiptRequest,
} from "@/lib/code-apply-contract";
import { buildReviewPatch } from "@/lib/review-patch";

export * from "@/lib/code-apply-contract";

function contentHash(content: string) {
  return createHash("sha256").update(content).digest("hex");
}

export function buildCodeApplyReceiptEvent(
  request: CodeApplyReceiptRequest,
  workspaceKey: string,
): CodeApplyReceiptEvent {
  const parsed = codeApplyReceiptRequestSchema.parse(request);
  const diff = buildReviewPatch(parsed.path, parsed.beforeContent, parsed.proposedContent, parsed.mode);
  return codeApplyReceiptEventSchema.parse({
    executionId: parsed.executionId,
    threadId: parsed.threadId,
    sourceMessageId: parsed.sourceMessageId,
    sourcePartIndex: parsed.sourcePartIndex,
    workspaceKey,
    path: parsed.path,
    language: parsed.language,
    mode: parsed.mode,
    baseVersion: parsed.baseVersion,
    baseContentHash: contentHash(parsed.beforeContent),
    proposedContentHash: contentHash(parsed.proposedContent),
    additions: diff.additions,
    removals: diff.removals,
    policyDecision: parsed.policyDecision,
    outcome: parsed.outcome,
    checkpointId: parsed.checkpointId,
    detail: parsed.detail,
  });
}
