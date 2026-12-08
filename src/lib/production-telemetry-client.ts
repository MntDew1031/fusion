"use client";

import {
  productionTelemetrySampleSchema,
  type ProductionTelemetryInput,
  type ProductionTelemetrySample,
} from "./production-telemetry";

const FLUSH_SIZE = 12;
const FLUSH_DELAY_MS = 5_000;
let queue: ProductionTelemetrySample[] = [];
let timer: number | null = null;
let flushing = false;

function schedule() {
  if (typeof window === "undefined" || timer !== null) return;
  timer = window.setTimeout(() => {
    timer = null;
    void flushProductionTelemetry();
  }, FLUSH_DELAY_MS);
}

async function post(samples: readonly ProductionTelemetrySample[]) {
  if (samples.length === 0) return;
  const response = await fetch("/api/telemetry", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ samples }),
    cache: "no-store",
    credentials: "same-origin",
    keepalive: true,
  });
  if (!response.ok) throw new Error(`Telemetry endpoint rejected the batch (${response.status}).`);
}

export function recordProductionTelemetry(input: ProductionTelemetryInput) {
  if (typeof window === "undefined") return;
  const parsed = productionTelemetrySampleSchema.safeParse({ ...input, recordedAt: input.recordedAt ?? Date.now() });
  if (!parsed.success) return;
  queue = [...queue, parsed.data].slice(-40);
  if (queue.length >= FLUSH_SIZE) void flushProductionTelemetry();
  else schedule();
}

export async function flushProductionTelemetry() {
  if (flushing || queue.length === 0) return;
  flushing = true;
  const batch = queue.splice(0, 40);
  try {
    await post(batch);
  } catch {
    queue = [...batch, ...queue].slice(-40);
    schedule();
  } finally {
    flushing = false;
  }
}

function flushProductionTelemetryOnExit() {
  if (queue.length === 0) return;
  const batch = queue.splice(0, 40);
  const body = JSON.stringify({ samples: batch });
  if (typeof navigator !== "undefined" && typeof navigator.sendBeacon === "function") {
    const accepted = navigator.sendBeacon("/api/telemetry", new Blob([body], { type: "application/json" }));
    if (accepted) return;
  }
  queue = [...batch, ...queue].slice(-40);
  void flushProductionTelemetry();
}

export function installProductionTelemetryFlush() {
  if (typeof window === "undefined") return () => undefined;
  const pageHide = () => flushProductionTelemetryOnExit();
  const visibilityChange = () => {
    if (document.visibilityState === "hidden") flushProductionTelemetryOnExit();
  };
  window.addEventListener("pagehide", pageHide);
  document.addEventListener("visibilitychange", visibilityChange);
  return () => {
    window.removeEventListener("pagehide", pageHide);
    document.removeEventListener("visibilitychange", visibilityChange);
  };
}
