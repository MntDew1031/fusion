"use client";

import type { DynamicToolUIPart, ToolUIPart } from "ai";
import {
  AlignLeft,
  Check,
  ChevronDown,
  ChevronRight,
  CircleAlert,
  Code2,
  FileDiff,
  Files,
  LoaderCircle,
  PanelRight,
  RotateCcw,
  ShieldCheck,
  TerminalSquare,
  X,
} from "lucide-react";
import {
  type KeyboardEvent,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { toolArgumentPreview, toolExecutionState, type ToolExecutionState } from "@/lib/chat-ui-types";
import type { EditorFile, FileChange } from "@/lib/editor-types";
import { recordProductionTelemetry } from "@/lib/production-telemetry-client";
import { applyAcceptedReviewHunks, buildReviewPatch } from "@/lib/review-patch";
import {
  toolExecutionReceipt,
  toolExecutionRetryLabel,
  toolExecutionRetryRequest,
  type ToolExecutionRetryRequest,
} from "@/lib/tool-execution-receipt";
import { toolOutputPresentation } from "@/lib/tool-output";
import { isRecord, shortToolName } from "@/components/workspace/ide-workspace-utils";
import { isWebCodeWorkspaceTool } from "@/lib/web-companion-copy";
import { ReviewDiffCode, type ReviewDiffViewMode } from "@/components/workspace/review-diff-code";

export type ChatToolPart = ToolUIPart | DynamicToolUIPart;
export type ApprovedReviewSelection = { path: string; content: string };

export interface ToolApprovalIntent {
  readonly approvalId: string;
  readonly approved: boolean;
  readonly selections?: readonly ApprovedReviewSelection[];
}

export interface ToolExecutionCardProps {
  readonly codeWorkspaceEnabled?: boolean;
  readonly part: ChatToolPart;
  readonly files: readonly EditorFile[];
  readonly threadId: string;
  readonly onApprovalIntent: (intent: ToolApprovalIntent) => void;
  readonly onRetryIntent?: (request: ToolExecutionRetryRequest) => boolean;
}

type ReviewableFileChange = Pick<FileChange, "path" | "content" | "mode" | "explanation">;
type DiffViewMode = ReviewDiffViewMode;
type PreparedReviewChange = {
  change: ReviewableFileChange;
  beforeContent: string;
  diff: ReturnType<typeof buildReviewPatch>;
};

function reviewableFileChange(input: unknown): ReviewableFileChange | null {
  if (!isRecord(input)) return null;
  if (typeof input.path !== "string" || typeof input.content !== "string") return null;
  if (input.mode !== "create" && input.mode !== "overwrite") return null;
  return {
    path: input.path,
    content: input.content,
    mode: input.mode,
    explanation: typeof input.explanation === "string" ? input.explanation : "Fusion proposed a code change.",
  };
}

function reviewableFileChanges(input: unknown) {
  const singleChange = reviewableFileChange(input);
  if (singleChange) return [singleChange];
  if (!isRecord(input) || !Array.isArray(input.files)) return [];

  return input.files.flatMap((candidate) => {
    if (typeof candidate !== "string") {
      const parsed = reviewableFileChange(candidate);
      return parsed ? [parsed] : [];
    }
    try {
      const parsed = reviewableFileChange(JSON.parse(candidate));
      return parsed ? [parsed] : [];
    } catch {
      return [];
    }
  }).slice(0, 20);
}

function reviewableChangeSummary(input: unknown) {
  return isRecord(input) && typeof input.summary === "string"
    ? input.summary
    : "Fusion proposed a coordinated file change set.";
}

function ChangeDiffPreview({
  review,
  collapsible = false,
  initiallyOpen = false,
  acceptedHunkIds,
  onHunkDecision,
  onFileDecision,
  viewMode,
}: {
  review: PreparedReviewChange;
  collapsible?: boolean;
  initiallyOpen?: boolean;
  acceptedHunkIds: ReadonlySet<string>;
  onHunkDecision: (hunkId: string, accepted: boolean) => void;
  onFileDecision?: (accepted: boolean) => void;
  viewMode: DiffViewMode;
}) {
  const acceptedHunkCount = review.diff.hunks.filter((hunk) => acceptedHunkIds.has(hunk.id)).length;
  const accepted = acceptedHunkCount > 0;
  const heading = (
    <>
      <span><FileDiff size={14} /><strong>{review.change.path}</strong><em>{review.change.mode === "create" ? "new file" : "overwrite"}</em></span>
      <span className="approval-diff-stats" aria-label={`${review.diff.additions} additions and ${review.diff.removals} removals`}><b>+{review.diff.additions}</b><i>−{review.diff.removals}</i></span>
    </>
  );
  const body = (
    <>
      <p>{review.change.explanation}</p>
      <div className="approval-hunk-list">
        {review.diff.hunks.map((hunk, hunkIndex) => {
          const hunkAccepted = acceptedHunkIds.has(hunk.id);
          const oldEnd = hunk.oldLines > 0 ? hunk.oldStart + hunk.oldLines - 1 : hunk.oldStart;
          const range = hunk.oldLines === 0
            ? `Insert near line ${Math.max(1, hunk.newStart)}`
            : `Lines ${hunk.oldStart}–${oldEnd}`;
          return (
            <article className={`approval-hunk ${hunkAccepted ? "is-accepted" : "is-rejected"}`} key={hunk.id}>
              <header>
                <span><strong>Hunk {hunkIndex + 1}</strong><em>{range}</em></span>
                <span className="approval-hunk-controls">
                  <span className="approval-diff-stats" aria-label={`${hunk.additions} additions and ${hunk.removals} removals`}><b>+{hunk.additions}</b><i>−{hunk.removals}</i></span>
                  <span className="approval-hunk-state"><i />{hunkAccepted ? "Accepted" : "Rejected"}</span>
                  <button
                    type="button"
                    className={hunkAccepted ? "reject-hunk" : "accept-hunk"}
                    aria-label={`${hunkAccepted ? "Reject" : "Accept"} hunk ${hunkIndex + 1} in ${review.change.path}`}
                    onClick={() => onHunkDecision(hunk.id, !hunkAccepted)}
                  >
                    {hunkAccepted ? <><X size={12} /> Reject hunk</> : <><Check size={12} /> Accept hunk</>}
                  </button>
                </span>
              </header>
              <ReviewDiffCode
                hunk={hunk}
                viewMode={viewMode}
                ariaLabel={`Hunk ${hunkIndex + 1} ${viewMode === "split" ? "side-by-side" : "inline"} diff for ${review.change.path}`}
              />
            </article>
          );
        })}
      </div>
    </>
  );

  if (collapsible) {
    return (
      <article className={`approval-file-review ${accepted ? "is-accepted" : "is-rejected"}`}>
        <div className="approval-file-decision">
          <span><i />{acceptedHunkCount} of {review.diff.hunks.length} hunks accepted</span>
          <button
            type="button"
            className={accepted ? "reject-file" : "accept-file"}
            aria-label={`${accepted ? "Reject all hunks in" : "Accept all hunks in"} ${review.change.path}`}
            onClick={() => onFileDecision?.(!accepted)}
          >
            {accepted ? <><X size={13} /> Reject file</> : <><Check size={13} /> Accept all hunks</>}
          </button>
        </div>
        <details className="approval-file-diff" open={initiallyOpen}>
          <summary>{heading}</summary>
          {body}
        </details>
      </article>
    );
  }

  return (
    <section className="approval-diff" aria-label={`Proposed change to ${review.change.path}`}>
      <header>{heading}</header>
      {body}
    </section>
  );
}

function rawPayload(part: ChatToolPart) {
  if (part.state === "output-available") return part.output;
  if (part.state === "output-error") return { input: part.input, stderr: part.errorText };
  return part.input;
}

export function ToolExecutionCard({ codeWorkspaceEnabled = true, part, files, threadId, onApprovalIntent, onRetryIntent }: ToolExecutionCardProps) {
  const [expanded, setExpanded] = useState(false);
  const [diffViewMode, setDiffViewMode] = useState<DiffViewMode>("inline");
  const [retryState, setRetryState] = useState<"idle" | "working" | "passed" | "failed">("idle");
  const [retryError, setRetryError] = useState<string | null>(null);
  const startedAtRef = useRef<number | null>(null);
  const recordedTerminalStateRef = useRef<string | null>(null);
  const [elapsedMs, setElapsedMs] = useState(0);
  const title = part.type === "dynamic-tool" ? shortToolName(part.toolName) : shortToolName(part.type);
  const codeActionUnavailable = !codeWorkspaceEnabled && isWebCodeWorkspaceTool(part.type === "dynamic-tool" ? part.toolName : part.type);
  const isTerminal = /terminal/i.test(title);
  const executionState: ToolExecutionState = toolExecutionState(part.state);
  const executionReceipt = toolExecutionReceipt(part);
  const retryRequest = toolExecutionRetryRequest(executionReceipt, title);
  const [retryTurnRequested, setRetryTurnRequested] = useState(false);
  const argumentPreview = toolArgumentPreview(part.input);
  const outputPresentation = toolOutputPresentation(
    part.state === "output-available" ? part.output : undefined,
    part.state === "output-error" ? part.errorText : undefined,
  );

  useEffect(() => {
    if (!executionState.active) return;
    startedAtRef.current ??= Date.now();
    const updateElapsed = () => setElapsedMs(Date.now() - (startedAtRef.current ?? Date.now()));
    updateElapsed();
    const interval = window.setInterval(updateElapsed, 250);
    return () => window.clearInterval(interval);
  }, [executionState.active]);

  useEffect(() => {
    if (executionState.active || part.state === "input-available" || part.state === "approval-requested") return;
    if (recordedTerminalStateRef.current === part.state) return;
    recordedTerminalStateRef.current = part.state;
    const valueMs = startedAtRef.current === null ? 0 : Math.max(0, Date.now() - startedAtRef.current);
    recordProductionTelemetry({
      metric: "tool-duration",
      surface: "tool",
      valueMs,
      outcome: part.state === "output-available"
        ? "success"
        : part.state === "output-denied"
          ? "denied"
          : "failure",
    });
  }, [executionState.active, part.state]);

  const verificationResult = useMemo(() => {
    const verificationTitle = part.type === "dynamic-tool" ? shortToolName(part.toolName) : shortToolName(part.type);
    if (part.state !== "output-available" || !/verify workspace/i.test(verificationTitle) || !isRecord(part.output)) return null;
    const value = isRecord(part.output.result) ? part.output.result : part.output;
    if ((value.status !== "passed" && value.status !== "failed") || !Array.isArray(value.results)) return null;
    return {
      status: value.status,
      workflowRunId: typeof value.workflowRunId === "string" ? value.workflowRunId : null,
      verificationCycle: typeof value.verificationCycle === "number" ? value.verificationCycle : 1,
      recoveryMode: value.recoveryMode === "time-travel" || value.recoveryMode === "restart" ? value.recoveryMode : "initial",
      results: value.results.filter(isRecord).flatMap((result) => {
        if (typeof result.label !== "string" || typeof result.command !== "string" || !Array.isArray(result.attempts)) return [];
        return [{
          label: result.label,
          command: result.command,
          status: result.status === "passed" ? "passed" as const : "failed" as const,
          attempts: result.attempts.filter(isRecord).flatMap((attempt) => (
            typeof attempt.attempt === "number" && typeof attempt.exitCode === "number"
              ? [{ attempt: attempt.attempt, exitCode: attempt.exitCode, durationMs: typeof attempt.durationMs === "number" ? attempt.durationMs : 0 }]
              : []
          )),
        }];
      }),
    };
  }, [part]);

  const proposedChanges = useMemo(
    () => !codeActionUnavailable && part.state === "approval-requested" ? reviewableFileChanges(part.input) : [],
    [codeActionUnavailable, part],
  );
  const preparedReviews = useMemo(
    () => proposedChanges.map((change) => {
      const existing = files.find((file) => file.path === change.path);
      const beforeContent = existing?.content ?? "";
      return { change, beforeContent, diff: buildReviewPatch(change.path, beforeContent, change.content, change.mode) };
    }),
    [files, proposedChanges],
  );
  const totalReviewAdditions = preparedReviews.reduce((total, review) => total + review.diff.additions, 0);
  const totalReviewRemovals = preparedReviews.reduce((total, review) => total + review.diff.removals, 0);
  const totalReviewHunks = preparedReviews.reduce((total, review) => total + review.diff.hunks.length, 0);
  const [rejectedHunksByPath, setRejectedHunksByPath] = useState<Map<string, Set<string>>>(new Map());
  const acceptedHunkIds = (review: PreparedReviewChange) => new Set(
    review.diff.hunks
      .filter((hunk) => !rejectedHunksByPath.get(review.change.path)?.has(hunk.id))
      .map((hunk) => hunk.id),
  );
  const acceptedReviewSelections = preparedReviews.flatMap((review) => {
    const acceptedIds = acceptedHunkIds(review);
    if (acceptedIds.size === 0) return [];
    return [{
      path: review.change.path,
      content: applyAcceptedReviewHunks(review.beforeContent, review.change.content, review.diff, acceptedIds),
    }];
  });
  const acceptedReviewCount = acceptedReviewSelections.length;
  const acceptedReviewHunks = preparedReviews.reduce((total, review) => total + acceptedHunkIds(review).size, 0);

  const respondToApproval = (approved: boolean) => {
    if (codeActionUnavailable || part.state !== "approval-requested") return;
    onApprovalIntent({
      approvalId: part.approval.id,
      approved,
      selections: approved && preparedReviews.length > 0 ? acceptedReviewSelections : undefined,
    });
  };
  const handleApprovalKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    if (codeActionUnavailable || part.state !== "approval-requested") return;
    if ((event.metaKey || event.ctrlKey) && event.key === "Enter" && (preparedReviews.length === 0 || acceptedReviewCount > 0)) {
      event.preventDefault();
      respondToApproval(true);
    }
    if (event.key === "Escape") {
      event.preventDefault();
      respondToApproval(false);
    }
  };
  const setHunkDecision = (path: string, hunkId: string, accepted: boolean) => {
    setRejectedHunksByPath((current) => {
      const next = new Map(current);
      const rejected = new Set(next.get(path));
      if (accepted) rejected.delete(hunkId);
      else rejected.add(hunkId);
      if (rejected.size > 0) next.set(path, rejected);
      else next.delete(path);
      return next;
    });
  };
  const setFileDecision = (review: PreparedReviewChange, accepted: boolean) => {
    setRejectedHunksByPath((current) => {
      const next = new Map(current);
      if (accepted) next.delete(review.change.path);
      else next.set(review.change.path, new Set(review.diff.hunks.map((hunk) => hunk.id)));
      return next;
    });
  };
  const retryVerificationStep = async () => {
    if (codeActionUnavailable || !verificationResult?.workflowRunId || verificationResult.status !== "failed") return;
    setRetryState("working");
    setRetryError(null);
    try {
      const response = await fetch("/api/workflows/retry", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          threadId,
          workflowRunId: verificationResult.workflowRunId,
          stepId: "run-verification",
        }),
      });
      const payload = await response.json() as { result?: { status?: string; verificationCycle?: number }; error?: string };
      if (!response.ok || !payload.result) throw new Error(payload.error ?? "Fusion could not retry that workflow step.");
      setRetryState(payload.result.status === "passed" ? "passed" : "failed");
      setRetryError(payload.result.status === "passed"
        ? `run-verification passed on cycle ${payload.result.verificationCycle ?? verificationResult.verificationCycle + 1}.`
        : `run-verification still fails on cycle ${payload.result.verificationCycle ?? verificationResult.verificationCycle + 1}.`);
    } catch (error) {
      setRetryState("failed");
      setRetryError(error instanceof Error ? error.message : "Fusion could not retry that workflow step.");
    }
  };

  return (
    <div
      className={`tool-card tool-state-${part.state} tool-tone-${executionState.tone}`}
      tabIndex={part.state === "approval-requested" ? 0 : undefined}
      onKeyDown={handleApprovalKeyDown}
    >
      <button className="tool-card-header" type="button" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>
        <span className={`tool-icon${executionState.active ? " is-active" : ""}`}>{executionState.active ? <LoaderCircle className="spin" size={14} /> : isTerminal ? <TerminalSquare size={14} /> : <Code2 size={14} />}</span>
        <span className="tool-title">{title}</span>
        <span className={`tool-state-label is-${executionState.phase}`}>
          {executionState.label}{executionState.active && elapsedMs >= 1_000 ? ` · ${(elapsedMs / 1_000).toFixed(1)}s` : ""}
        </span>
        {expanded ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
      </button>

      {argumentPreview && <div className="tool-argument-preview" title={argumentPreview}>{argumentPreview}</div>}

      {executionReceipt.terminal && (
        <div className={`tool-execution-receipt is-${executionReceipt.result}`} aria-label={`Execution receipt ${executionReceipt.id}`}>
          <span>Receipt</span>
          <code>{executionReceipt.id}</code>
          <em>{retryTurnRequested ? "New retry turn requested" : toolExecutionRetryLabel(executionReceipt.retry)}</em>
          {!codeActionUnavailable && retryRequest && onRetryIntent && (
            <button
              type="button"
              disabled={retryTurnRequested}
              onClick={() => {
                if (onRetryIntent(retryRequest)) setRetryTurnRequested(true);
              }}
            >
              <RotateCcw size={12} />
              {retryRequest.requiresFreshApproval ? "Retry with fresh approval" : "Retry in new turn"}
            </button>
          )}
        </div>
      )}

      {expanded && (
        <section className="tool-payload-drawer" aria-label="Raw tool payload">
          {outputPresentation.channels.length > 0 && (
            <div className="tool-output-channels" aria-label="Tool process output">
              {outputPresentation.channels.map((channel) => (
                <article className={`tool-output-channel is-${channel.kind}`} key={channel.kind}>
                  <header>
                    <span>{channel.label}</span>
                    <em>{outputPresentation.exitCode === null ? channel.kind : `${channel.kind} · exit ${outputPresentation.exitCode}`}</em>
                  </header>
                  <pre>{channel.content}</pre>
                  {channel.truncated && <small>Open the retained artifact or raw payload for complete evidence.</small>}
                </article>
              ))}
            </div>
          )}
          <header><span>Raw payload</span><em>JSON</em></header>
          <pre className="tool-payload">{JSON.stringify(rawPayload(part), null, 2)}</pre>
        </section>
      )}

      {verificationResult && (
        <section className={`verification-summary is-${verificationResult.status}`} aria-label={`Workspace verification ${verificationResult.status}`}>
          <header><span>{verificationResult.status === "passed" ? <Check size={14} /> : <CircleAlert size={14} />}<strong>Verification {verificationResult.status}</strong></span><em title={verificationResult.workflowRunId ? `Workflow run ${verificationResult.workflowRunId}` : undefined}>{verificationResult.recoveryMode === "time-travel" ? "repaired · " : ""}cycle {verificationResult.verificationCycle}{verificationResult.workflowRunId ? ` · ${verificationResult.workflowRunId.slice(0, 8)}` : ""}</em></header>
          {verificationResult.results.map((result) => (
            <div className="verification-check" key={`${result.label}-${result.command}`}>
              <span><i /><strong>{result.label}</strong><code>{result.command}</code></span>
              <em>{result.attempts.length} attempt{result.attempts.length === 1 ? "" : "s"} · exit {result.attempts.at(-1)?.exitCode ?? "?"}</em>
            </div>
          ))}
          {!codeActionUnavailable && verificationResult.status === "failed" && verificationResult.workflowRunId && <div className="verification-retry-step">
            <span><RotateCcw size={13} /><strong>run-verification</strong><small>Retry this exact durable step with its stored plan after repairing the code.</small></span>
            <button type="button" disabled={retryState === "working"} onClick={() => void retryVerificationStep()}>{retryState === "working" ? <LoaderCircle className="spin" size={13} /> : <RotateCcw size={13} />} Retry failed step</button>
          </div>}
          {retryError && <div className={`verification-retry-result is-${retryState}`} role={retryState === "failed" ? "alert" : "status"}>{retryError}</div>}
        </section>
      )}

      {codeActionUnavailable && (part.state === "approval-requested" || retryRequest || verificationResult?.status === "failed")
        && <p className="companion-workspace-notice">Open this workspace result in Fusion for Mac.</p>}
      {!codeActionUnavailable && part.state === "approval-requested" && (
        <div className="approval-panel">
          {preparedReviews.length > 0 && (
            <div className="approval-view-switch" role="group" aria-label="Diff layout">
              <span>Compare</span>
              <button type="button" className={diffViewMode === "inline" ? "active" : ""} aria-pressed={diffViewMode === "inline"} onClick={() => setDiffViewMode("inline")}><AlignLeft size={13} /> Inline</button>
              <button type="button" className={diffViewMode === "split" ? "active" : ""} aria-pressed={diffViewMode === "split"} onClick={() => setDiffViewMode("split")}><PanelRight size={13} /> Side by side</button>
            </div>
          )}
          {preparedReviews.length === 1 && (
            <ChangeDiffPreview
              review={preparedReviews[0]}
              viewMode={diffViewMode}
              acceptedHunkIds={acceptedHunkIds(preparedReviews[0])}
              onHunkDecision={(hunkId, accepted) => setHunkDecision(preparedReviews[0].change.path, hunkId, accepted)}
            />
          )}
          {preparedReviews.length > 1 && (
            <section className="approval-change-set" aria-label={`Proposed ${preparedReviews.length}-file change set`}>
              <header>
                <span><Files size={14} /><strong>{preparedReviews.length} file change set</strong></span>
                <span className="approval-diff-stats" aria-label={`${totalReviewAdditions} additions and ${totalReviewRemovals} removals`}><b>+{totalReviewAdditions}</b><i>−{totalReviewRemovals}</i></span>
              </header>
              <p>{reviewableChangeSummary(part.input)}</p>
              <div className="approval-change-files">
                {preparedReviews.map((review, index) => (
                  <ChangeDiffPreview
                    key={review.change.path}
                    review={review}
                    viewMode={diffViewMode}
                    collapsible
                    initiallyOpen={index === 0}
                    acceptedHunkIds={acceptedHunkIds(review)}
                    onHunkDecision={(hunkId, accepted) => setHunkDecision(review.change.path, hunkId, accepted)}
                    onFileDecision={(accepted) => setFileDecision(review, accepted)}
                  />
                ))}
              </div>
            </section>
          )}
          <div className="approval-copy">
            <ShieldCheck size={16} />
            <p>{preparedReviews.length > 1
              ? `${acceptedReviewCount} of ${preparedReviews.length} files and ${acceptedReviewHunks} of ${totalReviewHunks} hunks accepted. Fusion writes the reconstructed set together; rejected hunks stay unchanged.`
              : preparedReviews.length === 1
                ? `${acceptedReviewHunks} of ${totalReviewHunks} hunks accepted. Nothing is written until you apply the reconstructed change.`
                : "Review this action before continuing."}</p>
          </div>
          <div className="approval-actions">
            <span className="approval-shortcuts"><kbd>Esc</kbd> reject · <kbd>⌘↵</kbd> accept</span>
            <button className="button-secondary" type="button" onClick={() => respondToApproval(false)}>
              <X size={14} /> {preparedReviews.length > 1 ? "Reject entire set" : preparedReviews.length === 1 ? "Reject change" : "Reject"}
            </button>
            <button
              className="button-approve"
              type="button"
              disabled={preparedReviews.length > 0 && acceptedReviewCount === 0}
              onClick={() => respondToApproval(true)}
            >
              <Check size={14} /> {preparedReviews.length > 1
                ? `Apply ${acceptedReviewCount} files · ${acceptedReviewHunks} hunks`
                : preparedReviews.length === 1 && totalReviewHunks > 1
                  ? `Apply ${acceptedReviewHunks} of ${totalReviewHunks} hunks`
                  : preparedReviews.length === 1 ? "Apply change" : "Approve"}
            </button>
          </div>
        </div>
      )}
    </div>
  );
}
