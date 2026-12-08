import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";

export type EnduranceScenario =
  | "single_delta_streaming"
  | "streaming_deltas"
  | "long_response_stream"
  | "http_413_context_overflow"
  | "http_400_structural_overflow"
  | "http_422_structural_overflow"
  | "http_400_generic_rejection"
  | "cancel_before_first_response"
  | "cancel_after_partial_stream"
  | "timeout"
  | "connection_reset"
  | "malformed_response_payload"
  | "partial_deltas_then_failure"
  | "recovery_success"
  | "reconnect_clean";

export type LocalProviderKind = "litellm" | "llamacpp" | "ollama" | "custom";

export type EnduranceTraceEntry = {
  requestIndex: number;
  requestId: string;
  providerKind: LocalProviderKind;
  scenario: EnduranceScenario;
  seed: number;
  terminalState: "result" | "cancelled" | "failure";
  diagnosticCode?: string;
  diagnosticMessage?: string;
  deltasEmitted: number;
  textLength: number;
  text: string;
  finishReason?: string;
  secretsAudited: boolean;
  durationMs: number;
  isRecovery: boolean;
  precedingScenario?: EnduranceScenario;
  precedingTerminalState?: "result" | "cancelled" | "failure";
  httpAttempts: number;
};

export type EnduranceOracleSummary = {
  version: 1;
  totalRequests: number;
  seed: number;
  successCount: number;
  cancelledCount: number;
  failureCount: number;
  recoveryCount: number;
  scenarioCounts: Record<string, number>;
  providerCounts: Record<string, number>;
  secretLeaksDetected: number;
  deterministicScheduleFingerprint: string;
  totalDurationMs: number;
};

export class EnduranceOracle {
  readonly entries: EnduranceTraceEntry[] = [];
  private secretLeaksCount = 0;
  private readonly seed: number;

  constructor(seed: number) {
    this.seed = seed;
  }

  recordEntry(entry: EnduranceTraceEntry): void {
    this.validateEntry(entry);
    this.entries.push(entry);
  }

  recordSecretLeak(): void {
    this.secretLeaksCount += 1;
  }

  private validateEntry(entry: EnduranceTraceEntry): void {
    const ctx = `[req #${entry.requestIndex} | provider: ${entry.providerKind} | seed: ${entry.seed} | scenario: ${entry.scenario}]`;

    // 1. Terminal state valid
    if (!["result", "cancelled", "failure"].includes(entry.terminalState)) {
      throw new Error(`${ctx}: Invalid terminal state "${entry.terminalState}". Must be result, cancelled, or failure.`);
    }

    // 2. HTTP attempt tracking: exactly 1 attempt per request (maxRetries: 0)
    if (entry.httpAttempts !== 1) {
      throw new Error(`${ctx}: Expected exactly 1 HTTP attempt, recorded ${entry.httpAttempts}`);
    }

    // Non-result terminal states (failure or cancelled) must have undefined finishReason
    if (entry.terminalState !== "result" && entry.finishReason !== undefined) {
      throw new Error(`${ctx}: Non-result terminal state ("${entry.terminalState}") must have undefined finishReason, got "${entry.finishReason}".`);
    }

    // 3. Scenario-specific state, delta, text, and diagnostic invariants
    switch (entry.scenario) {
      case "single_delta_streaming": {
        if (entry.terminalState !== "result") throw new Error(`${ctx}: Expected result state, got ${entry.terminalState}`);
        if (entry.deltasEmitted !== 1) throw new Error(`${ctx}: Expected 1 delta, got ${entry.deltasEmitted}`);
        if (entry.text !== "Atomic response content.") throw new Error(`${ctx}: Unexpected text: "${entry.text}"`);
        if (entry.finishReason !== "stop") throw new Error(`${ctx}: Expected finishReason 'stop', got ${entry.finishReason}`);
        break;
      }

      case "streaming_deltas": {
        if (entry.terminalState !== "result") throw new Error(`${ctx}: Expected result state, got ${entry.terminalState}`);
        if (entry.deltasEmitted !== 5) throw new Error(`${ctx}: Expected 5 deltas, got ${entry.deltasEmitted}`);
        if (entry.text !== "Alpha Bravo Charlie Delta Echo.") throw new Error(`${ctx}: Unexpected text: "${entry.text}"`);
        if (entry.finishReason !== "stop") throw new Error(`${ctx}: Expected finishReason 'stop', got ${entry.finishReason}`);
        break;
      }

      case "long_response_stream": {
        if (entry.terminalState !== "result") throw new Error(`${ctx}: Expected result state, got ${entry.terminalState}`);
        if (entry.deltasEmitted !== 25) throw new Error(`${ctx}: Expected 25 deltas, got ${entry.deltasEmitted}`);
        if (!entry.text.startsWith("Segment-00 ") || !entry.text.endsWith("Final segment.")) {
          throw new Error(`${ctx}: Incomplete long stream text`);
        }
        if (entry.finishReason !== "stop") throw new Error(`${ctx}: Expected finishReason 'stop', got ${entry.finishReason}`);
        break;
      }

      case "http_413_context_overflow":
      case "http_400_structural_overflow":
      case "http_422_structural_overflow": {
        if (entry.terminalState !== "failure") throw new Error(`${ctx}: Expected failure state, got ${entry.terminalState}`);
        if (entry.diagnosticCode !== "provider-context-exceeded") {
          throw new Error(`${ctx}: Context overflow was mislabeled as "${entry.diagnosticCode}". Expected "provider-context-exceeded".`);
        }
        if (entry.deltasEmitted !== 0) throw new Error(`${ctx}: Context overflow must emit 0 deltas, got ${entry.deltasEmitted}`);
        break;
      }

      case "http_400_generic_rejection": {
        if (entry.terminalState !== "failure") throw new Error(`${ctx}: Expected failure state, got ${entry.terminalState}`);
        if (entry.diagnosticCode === "provider-context-exceeded") {
          throw new Error(`${ctx}: Generic HTTP 400 was incorrectly classified as "provider-context-exceeded"!`);
        }
        if (entry.diagnosticCode !== "provider-request-rejected") {
          throw new Error(`${ctx}: Expected "provider-request-rejected", got "${entry.diagnosticCode}"`);
        }
        if (entry.deltasEmitted !== 0) throw new Error(`${ctx}: Generic 400 must emit 0 deltas, got ${entry.deltasEmitted}`);
        break;
      }

      case "cancel_before_first_response": {
        if (entry.terminalState !== "cancelled" || entry.diagnosticCode !== "cancelled") {
          throw new Error(`${ctx}: Expected cancelled state, got ${entry.terminalState} / ${entry.diagnosticCode}`);
        }
        if (entry.deltasEmitted !== 0) throw new Error(`${ctx}: Cancel before first response must emit 0 deltas, got ${entry.deltasEmitted}`);
        break;
      }

      case "cancel_after_partial_stream": {
        if (entry.terminalState !== "cancelled" || entry.diagnosticCode !== "cancelled") {
          throw new Error(`${ctx}: Expected cancelled state, got ${entry.terminalState} / ${entry.diagnosticCode}`);
        }
        if (entry.deltasEmitted !== 1) throw new Error(`${ctx}: Cancel after partial stream must emit exactly 1 delta, got ${entry.deltasEmitted}`);
        break;
      }

      case "timeout": {
        if (entry.terminalState !== "failure") throw new Error(`${ctx}: Expected failure state, got ${entry.terminalState}`);
        if (entry.diagnosticCode !== "timeout") throw new Error(`${ctx}: Expected diagnostic "timeout", got "${entry.diagnosticCode}"`);
        if (entry.deltasEmitted !== 0) throw new Error(`${ctx}: Timeout must emit 0 deltas, got ${entry.deltasEmitted}`);
        break;
      }

      case "connection_reset": {
        if (entry.terminalState !== "failure") throw new Error(`${ctx}: Expected failure state, got ${entry.terminalState}`);
        if (!["provider-unreachable", "provider-failure"].includes(entry.diagnosticCode ?? "")) {
          throw new Error(`${ctx}: Expected diagnostic "provider-unreachable" or "provider-failure", got "${entry.diagnosticCode}"`);
        }
        if (entry.deltasEmitted !== 0) throw new Error(`${ctx}: Reset must emit 0 deltas, got ${entry.deltasEmitted}`);
        break;
      }

      case "malformed_response_payload": {
        if (entry.terminalState !== "failure") throw new Error(`${ctx}: Expected failure state, got ${entry.terminalState}`);
        if (entry.diagnosticCode !== "provider-response-invalid") {
          throw new Error(`${ctx}: Expected diagnostic "provider-response-invalid", got "${entry.diagnosticCode}"`);
        }
        if (entry.deltasEmitted !== 0) throw new Error(`${ctx}: Malformed response must emit 0 deltas, got ${entry.deltasEmitted}`);
        break;
      }

      case "partial_deltas_then_failure": {
        if (entry.terminalState !== "failure") throw new Error(`${ctx}: Expected failure state, got ${entry.terminalState}`);
        if (entry.diagnosticCode !== "provider-stream-disconnected") {
          throw new Error(`${ctx}: Expected diagnostic "provider-stream-disconnected", got "${entry.diagnosticCode}"`);
        }
        if (entry.deltasEmitted !== 2) throw new Error(`${ctx}: Expected 2 deltas before reset, got ${entry.deltasEmitted}`);
        break;
      }

      case "reconnect_clean": {
        if (entry.terminalState !== "result") throw new Error(`${ctx}: Expected result state, got ${entry.terminalState}`);
        if (entry.deltasEmitted !== 2) throw new Error(`${ctx}: Expected 2 deltas, got ${entry.deltasEmitted}`);
        if (!entry.text.includes("Clean state verified.")) throw new Error(`${ctx}: Missing expected clean text in result`);
        if (entry.finishReason !== "stop") throw new Error(`${ctx}: Expected finishReason 'stop', got ${entry.finishReason}`);
        break;
      }

      case "recovery_success": {
        if (entry.terminalState !== "result") {
          throw new Error(`${ctx}: Recovery request failed with state "${entry.terminalState}" following failure "${entry.precedingScenario}".`);
        }
        if (entry.deltasEmitted !== 2) throw new Error(`${ctx}: Expected 2 recovery deltas, got ${entry.deltasEmitted}`);
        if (!entry.text.includes("Clean state verified.")) throw new Error(`${ctx}: Missing recovery confirmation text`);
        if (entry.finishReason !== "stop") throw new Error(`${ctx}: Expected finishReason 'stop', got ${entry.finishReason}`);
        // Prove that the preceding logical request actually failed or cancelled
        if (entry.precedingTerminalState === "result" || entry.precedingTerminalState === undefined) {
          throw new Error(`${ctx}: Preceding request did not fail: state was "${entry.precedingTerminalState}"`);
        }
        break;
      }
    }

    // 4. Secret leak audit assertion
    if (!entry.secretsAudited) {
      throw new Error(`${ctx}: Security assertion failed: entry was not audited for secret leaks.`);
    }
  }

  computeScheduleFingerprint(): string {
    const hasher = createHash("sha256");
    for (const e of this.entries) {
      hasher.update(
        `${e.requestIndex}:${e.providerKind}:${e.scenario}:${e.terminalState}:${e.diagnosticCode ?? ""}:${e.deltasEmitted}:${e.text}:${e.finishReason ?? ""}:${e.httpAttempts};`
      );
    }
    return hasher.digest("hex");
  }

  buildSummary(): EnduranceOracleSummary {
    const scenarioCounts: Record<string, number> = {};
    const providerCounts: Record<string, number> = {};
    let successCount = 0;
    let cancelledCount = 0;
    let failureCount = 0;
    let recoveryCount = 0;

    for (const e of this.entries) {
      scenarioCounts[e.scenario] = (scenarioCounts[e.scenario] ?? 0) + 1;
      providerCounts[e.providerKind] = (providerCounts[e.providerKind] ?? 0) + 1;
      if (e.terminalState === "result") successCount += 1;
      else if (e.terminalState === "cancelled") cancelledCount += 1;
      else if (e.terminalState === "failure") failureCount += 1;
      if (e.isRecovery) recoveryCount += 1;
    }

    const totalDurationMs = this.entries.reduce((acc, curr) => acc + curr.durationMs, 0);

    return {
      version: 1,
      totalRequests: this.entries.length,
      seed: this.seed,
      successCount,
      cancelledCount,
      failureCount,
      recoveryCount,
      scenarioCounts,
      providerCounts,
      secretLeaksDetected: this.secretLeaksCount,
      deterministicScheduleFingerprint: this.computeScheduleFingerprint(),
      totalDurationMs,
    };
  }

  saveArtifact(path: string): void {
    const summary = this.buildSummary();
    const artifact = {
      ...summary,
      entries: this.entries,
    };
    writeFileSync(path, JSON.stringify(artifact, null, 2), "utf8");
  }
}
