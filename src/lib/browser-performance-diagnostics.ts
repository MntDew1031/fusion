import { recordProductionTelemetry } from "./production-telemetry-client";

export type BrowserPerformanceMetric = "input-ack" | "input-to-paint" | "frame-ready" | "long-task";

export interface BrowserPerformanceSample {
  readonly metric: BrowserPerformanceMetric;
  readonly valueMs: number;
  readonly kind: string;
  readonly recordedAt: number;
}

export interface BrowserPerformanceSnapshot {
  readonly samples: readonly BrowserPerformanceSample[];
  readonly p50: Partial<Record<BrowserPerformanceMetric, number>>;
  readonly p95: Partial<Record<BrowserPerformanceMetric, number>>;
}

const MAX_SAMPLES = 160;

function percentile(values: readonly number[], ratio: number) {
  if (values.length === 0) return undefined;
  const ordered = [...values].sort((left, right) => left - right);
  return ordered[Math.min(ordered.length - 1, Math.max(0, Math.ceil(ordered.length * ratio) - 1))];
}

export function appendBrowserPerformanceSample(
  snapshot: BrowserPerformanceSnapshot | undefined,
  sample: BrowserPerformanceSample,
): BrowserPerformanceSnapshot {
  const samples = [...(snapshot?.samples ?? []), sample].slice(-MAX_SAMPLES);
  const metrics: BrowserPerformanceMetric[] = ["input-ack", "input-to-paint", "frame-ready", "long-task"];
  const p50: Partial<Record<BrowserPerformanceMetric, number>> = {};
  const p95: Partial<Record<BrowserPerformanceMetric, number>> = {};
  for (const metric of metrics) {
    const values = samples.filter((entry) => entry.metric === metric).map((entry) => entry.valueMs);
    const median = percentile(values, 0.5);
    const tail = percentile(values, 0.95);
    if (median !== undefined) p50[metric] = median;
    if (tail !== undefined) p95[metric] = tail;
  }
  return { samples, p50, p95 };
}

declare global {
  interface Window {
    __FUSION_BROWSER_PERFORMANCE__?: Record<string, BrowserPerformanceSnapshot>;
  }
}

export function recordBrowserPerformanceSample(surfaceId: string, sample: BrowserPerformanceSample) {
  if (typeof window === "undefined") return;
  const ledger = window.__FUSION_BROWSER_PERFORMANCE__ ?? {};
  ledger[surfaceId] = appendBrowserPerformanceSample(ledger[surfaceId], sample);
  window.__FUSION_BROWSER_PERFORMANCE__ = ledger;
  recordProductionTelemetry({
    metric: sample.metric === "input-ack"
      ? "browser-input-ack"
      : sample.metric === "input-to-paint"
        ? "browser-input-to-paint"
        : sample.metric === "frame-ready"
          ? "browser-frame-ready"
          : "client-long-task",
    surface: sample.metric === "long-task" ? "client" : "browser",
    valueMs: sample.valueMs,
    outcome: "success",
    recordedAt: sample.recordedAt,
  });
}
