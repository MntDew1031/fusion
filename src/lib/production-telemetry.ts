import { z } from "zod";

export const productionTelemetryMetricSchema = z.enum([
  "chat-input-ack",
  "chat-first-byte",
  "chat-input-to-paint",
  "browser-input-ack",
  "browser-input-to-paint",
  "browser-frame-ready",
  "client-long-task",
  "tool-duration",
  "chat-reconnect",
]);
export const productionTelemetrySurfaceSchema = z.enum(["chat", "browser", "tool", "client"]);
export const productionTelemetryOutcomeSchema = z.enum([
  "success",
  "failure",
  "cancelled",
  "denied",
  "timeout",
  "reconnecting",
]);
export const productionTelemetrySampleSchema = z.object({
  metric: productionTelemetryMetricSchema,
  surface: productionTelemetrySurfaceSchema,
  valueMs: z.number().finite().nonnegative().max(300_000),
  outcome: productionTelemetryOutcomeSchema,
  recordedAt: z.number().int().nonnegative(),
}).strict();
export const productionTelemetryBatchSchema = z.object({
  samples: z.array(productionTelemetrySampleSchema).min(1).max(40),
}).strict();

export type ProductionTelemetryMetric = z.infer<typeof productionTelemetryMetricSchema>;
export type ProductionTelemetrySurface = z.infer<typeof productionTelemetrySurfaceSchema>;
export type ProductionTelemetryOutcome = z.infer<typeof productionTelemetryOutcomeSchema>;
export type ProductionTelemetrySample = z.infer<typeof productionTelemetrySampleSchema>;
export type ProductionTelemetryInput = Omit<ProductionTelemetrySample, "recordedAt"> & { recordedAt?: number };

export function parseProductionTelemetryBatch(value: unknown) {
  return productionTelemetryBatchSchema.parse(value);
}
