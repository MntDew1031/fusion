"use client";

import { useCallback, useEffect, useId, useRef } from "react";
import { recordBrowserPerformanceSample } from "@/lib/browser-performance-diagnostics";

interface PendingBrowserInput {
  readonly id: number;
  readonly kind: string;
  readonly startedAt: number;
  readonly acknowledged: boolean;
  readonly painted: boolean;
}

/** Records bounded, content-free browser latency samples for signed-in QA. */
export function useAgentBrowserPerformanceDiagnostics() {
  const reactId = useId();
  const surfaceIdRef = useRef(`browser-${reactId.replaceAll(":", "")}`);
  const nextInputIdRef = useRef(1);
  const pendingInputRef = useRef<PendingBrowserInput[]>([]);

  const recordInputStarted = useCallback((kind: string, startedAt: number) => {
    const id = nextInputIdRef.current;
    nextInputIdRef.current += 1;
    pendingInputRef.current = [...pendingInputRef.current, {
      id,
      kind,
      startedAt,
      acknowledged: false,
      painted: false,
    }]
      .filter((entry) => startedAt - entry.startedAt <= 30_000)
      .slice(-32);
    return id;
  }, []);

  const recordInputAcknowledged = useCallback((id: number, acknowledgedAt: number) => {
    const input = pendingInputRef.current.find((entry) => entry.id === id);
    if (!input) return;
    recordBrowserPerformanceSample(surfaceIdRef.current, {
      metric: "input-ack",
      valueMs: Math.max(0, Math.round(acknowledgedAt - input.startedAt)),
      kind: input.kind,
      recordedAt: Date.now(),
    });
    pendingInputRef.current = pendingInputRef.current
      .map((entry) => entry.id === id ? { ...entry, acknowledged: true } : entry)
      .filter((entry) => !(entry.acknowledged && entry.painted));
  }, []);

  const recordFrameReady = useCallback((frameStartedAt: number, readyAt: number) => {
    recordBrowserPerformanceSample(surfaceIdRef.current, {
      metric: "frame-ready",
      valueMs: Math.max(0, Math.round(readyAt - frameStartedAt)),
      kind: "raster",
      recordedAt: Date.now(),
    });
  }, []);

  const recordFramePainted = useCallback((paintedAt: number) => {
    const pending = pendingInputRef.current.filter((entry) => paintedAt - entry.startedAt <= 30_000 && !entry.painted);
    for (const input of pending) {
      recordBrowserPerformanceSample(surfaceIdRef.current, {
        metric: "input-to-paint",
        valueMs: Math.max(0, Math.round(paintedAt - input.startedAt)),
        kind: input.kind,
        recordedAt: Date.now(),
      });
    }
    const paintedIds = new Set(pending.map((entry) => entry.id));
    pendingInputRef.current = pendingInputRef.current
      .filter((entry) => paintedAt - entry.startedAt <= 30_000)
      .map((entry) => paintedIds.has(entry.id) ? { ...entry, painted: true } : entry)
      .filter((entry) => !(entry.acknowledged && entry.painted));
  }, []);

  useEffect(() => {
    if (typeof PerformanceObserver === "undefined") return;
    const supported = PerformanceObserver.supportedEntryTypes ?? [];
    if (!supported.includes("longtask")) return;
    const observer = new PerformanceObserver((list) => {
      for (const entry of list.getEntries()) {
        recordBrowserPerformanceSample(surfaceIdRef.current, {
          metric: "long-task",
          valueMs: Math.max(0, Math.round(entry.duration)),
          kind: "main-thread",
          recordedAt: Date.now(),
        });
      }
    });
    observer.observe({ entryTypes: ["longtask"] });
    return () => observer.disconnect();
  }, []);

  return { recordInputStarted, recordInputAcknowledged, recordFrameReady, recordFramePainted } as const;
}
