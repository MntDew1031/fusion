import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const telemetryRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-production-telemetry-"));
process.env.FUSION_TELEMETRY_DATA_ROOT = telemetryRoot;
process.env.FUSION_TELEMETRY_RETENTION_DAYS = "7";
process.env.FUSION_TELEMETRY_MAX_SAMPLES = "100";
process.env.FUSION_CONNECTION_SECRET = "fusion-production-telemetry-secret-at-least-32-characters";

const {
  deleteProductionTelemetry,
  productionTelemetryLimits,
  readProductionTelemetrySummary,
  recordProductionTelemetryBatch,
} = await import("../src/lib/production-telemetry-store");
const { productionTelemetryBatchSchema, productionTelemetrySampleSchema } = await import("../src/lib/production-telemetry");

const now = Date.now();
const sample = (metric: "chat-input-ack" | "browser-input-to-paint" | "tool-duration", valueMs: number, outcome: "success" | "failure", recordedAt = now) => ({
  metric,
  surface: metric === "tool-duration" ? "tool" as const : metric.startsWith("browser") ? "browser" as const : "chat" as const,
  valueMs,
  outcome,
  recordedAt,
});

try {
  assert.equal(productionTelemetrySampleSchema.safeParse({ ...sample("chat-input-ack", 10, "success"), prompt: "secret" }).success, false);
  assert.equal(productionTelemetrySampleSchema.safeParse({ ...sample("chat-input-ack", 10, "success"), filePath: "/private/repo" }).success, false);
  assert.equal(productionTelemetrySampleSchema.safeParse({ ...sample("tool-duration", 10, "success"), toolName: "terminal" }).success, false);
  assert.equal(productionTelemetryBatchSchema.safeParse({ samples: Array.from({ length: 41 }, () => sample("chat-input-ack", 1, "success")) }).success, false);
  assert.equal(productionTelemetrySampleSchema.safeParse({ ...sample("chat-input-ack", 300_001, "success") }).success, false);

  const accepted = await recordProductionTelemetryBatch({
    samples: [
      sample("chat-input-ack", 10, "success"),
      sample("chat-input-ack", 20, "success", now - 10),
      sample("chat-input-ack", 100, "failure", now - 20),
      sample("browser-input-to-paint", 40, "success"),
      sample("tool-duration", 200, "success"),
      sample("tool-duration", 800, "failure"),
      sample("chat-input-ack", 1, "success", now - 8 * 86_400_000),
      sample("chat-input-ack", 1, "success", now + 400_000),
    ],
  });
  assert.deepEqual(accepted, { accepted: 8, retained: 6 });

  const summary = await readProductionTelemetrySummary();
  assert.equal(summary.retainedSamples, 6);
  assert.deepEqual(summary.limits, { retentionDays: 7, maxSamples: 100 });
  assert.deepEqual(summary.metrics["chat-input-ack"], { count: 3, failures: 1, p50Ms: 20, p95Ms: 100 });
  assert.deepEqual(summary.metrics["browser-input-to-paint"], { count: 1, failures: 0, p50Ms: 40, p95Ms: 40 });
  assert.deepEqual(summary.metrics["tool-duration"], { count: 2, failures: 1, p50Ms: 200, p95Ms: 800 });
  assert.deepEqual(summary.metrics["chat-reconnect"], { count: 0, failures: 0, p50Ms: null, p95Ms: null });

  const onDisk = await readFile(path.join(telemetryRoot, "deployment.json"), "utf8");
  assert.equal(/chat-input-ack|browser-input-to-paint|tool-duration|prompt|filePath|terminal/.test(onDisk), false);

  assert.deepEqual(productionTelemetryLimits(), { retentionDays: 7, maxSamples: 100 });
  await assert.rejects(deleteProductionTelemetry("delete"), /DELETE TELEMETRY/);
  assert.deepEqual(await deleteProductionTelemetry("DELETE TELEMETRY"), { deleted: true });
  assert.equal((await readProductionTelemetrySummary()).retainedSamples, 0);

  const sourceFiles = await Promise.all([
    "../src/lib/chat-render-metrics.ts",
    "../src/lib/browser-performance-diagnostics.ts",
    "../src/hooks/use-fusion-chat-controller.ts",
    "../src/components/chat/tool-execution-card.tsx",
    "../src/components/production-telemetry-bridge.tsx",
  ].map((relative) => readFile(new URL(relative, import.meta.url), "utf8")));
  for (const source of sourceFiles) assert.match(source, /recordProductionTelemetry|installProductionTelemetryFlush/);
} finally {
  await rm(telemetryRoot, { recursive: true, force: true });
  for (const key of [
    "FUSION_TELEMETRY_DATA_ROOT",
    "FUSION_TELEMETRY_RETENTION_DAYS",
    "FUSION_TELEMETRY_MAX_SAMPLES",
    "FUSION_CONNECTION_SECRET",
  ]) delete process.env[key];
}

console.log("Fusion privacy-preserving production telemetry regression passed.");
