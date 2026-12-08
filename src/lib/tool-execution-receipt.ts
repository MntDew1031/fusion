export type ToolExecutionReceiptResult = "pending" | "succeeded" | "failed" | "denied";
export type ToolExecutionReceiptDecision = "not-required" | "pending" | "approved" | "denied" | "unknown";
export type ToolExecutionRetryEvidence = "not-ready" | "not-needed" | "retry-available" | "fresh-approval-required";

export interface ToolReceiptSource {
  readonly toolCallId: string;
  readonly state: string;
  readonly approval?: { readonly approved?: boolean };
}

export interface ToolExecutionReceipt {
  readonly id: string;
  readonly result: ToolExecutionReceiptResult;
  readonly decision: ToolExecutionReceiptDecision;
  readonly retry: ToolExecutionRetryEvidence;
  readonly terminal: boolean;
}

export interface ToolExecutionRetryRequest {
  readonly receiptId: string;
  readonly prompt: string;
  readonly requiresFreshApproval: boolean;
}

function stableReceiptCode(value: string) {
  let left = 2_166_136_261;
  let right = 3_332_645_935;
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    left = Math.imul(left ^ code, 16_777_619);
    right = Math.imul(right ^ code, 2_246_822_519);
  }
  return `run-${(left >>> 0).toString(16).padStart(8, "0")}${(right >>> 0).toString(16).padStart(8, "0")}`;
}

export function toolExecutionReceipt(source: ToolReceiptSource): ToolExecutionReceipt {
  const id = stableReceiptCode(source.toolCallId);
  if (source.state === "output-available") {
    return { id, result: "succeeded", decision: source.approval?.approved === true ? "approved" : "not-required", retry: "not-needed", terminal: true };
  }
  if (source.state === "output-error") {
    return { id, result: "failed", decision: source.approval?.approved === true ? "approved" : "unknown", retry: "retry-available", terminal: true };
  }
  if (source.state === "output-denied") {
    return { id, result: "denied", decision: "denied", retry: "fresh-approval-required", terminal: true };
  }
  if (source.state === "approval-requested") {
    return { id, result: "pending", decision: "pending", retry: "not-ready", terminal: false };
  }
  if (source.state === "approval-responded") {
    return {
      id,
      result: "pending",
      decision: source.approval?.approved === false ? "denied" : "approved",
      retry: "not-ready",
      terminal: false,
    };
  }
  return { id, result: "pending", decision: "not-required", retry: "not-ready", terminal: false };
}

export function toolExecutionRetryLabel(retry: ToolExecutionRetryEvidence) {
  if (retry === "retry-available") return "Retry eligible";
  if (retry === "fresh-approval-required") return "Fresh approval required";
  if (retry === "not-needed") return "No retry needed";
  return "In progress";
}

export function toolExecutionRetryRequest(
  receipt: ToolExecutionReceipt,
  toolLabel: string,
): ToolExecutionRetryRequest | null {
  if (receipt.retry !== "retry-available" && receipt.retry !== "fresh-approval-required") return null;
  const requiresFreshApproval = receipt.retry === "fresh-approval-required";
  const priorOutcome = receipt.result === "denied" ? "denied" : "failed";
  return {
    receiptId: receipt.id,
    requiresFreshApproval,
    prompt: [
      `Retry the ${priorOutcome} ${toolLabel} operation associated with receipt ${receipt.id}.`,
      "Inspect the current workspace state before proposing any action.",
      "Do not replay the previous tool call or reuse its approval.",
      "Request fresh approval before every mutation required by this retry.",
    ].join(" "),
  };
}
