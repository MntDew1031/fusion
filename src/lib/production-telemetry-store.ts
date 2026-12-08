import "server-only";

import { randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";
import {
  parseProductionTelemetryBatch,
  productionTelemetryMetricSchema,
  productionTelemetrySampleSchema,
  type ProductionTelemetrySample,
} from "@/lib/production-telemetry";

const ledgerSchema = z.object({ version: z.literal(1), samples: z.array(productionTelemetrySampleSchema) });
let mutationTail = Promise.resolve();

function bounded(name: string, fallback: number, minimum: number, maximum: number) {
  const value = process.env[name]?.trim() ?? "";
  return /^\d+$/.test(value) ? Math.max(minimum, Math.min(maximum, Number(value))) : fallback;
}

export function productionTelemetryLimits() {
  return {
    retentionDays: bounded("FUSION_TELEMETRY_RETENTION_DAYS", 14, 1, 90),
    maxSamples: bounded("FUSION_TELEMETRY_MAX_SAMPLES", 10_000, 100, 50_000),
  };
}

function root() {
  return path.resolve(
    /* turbopackIgnore: true */ process.env.FUSION_TELEMETRY_DATA_ROOT
      ?? (process.env.NODE_ENV === "production" ? "/data/production-telemetry" : path.join(process.cwd(), ".fusion-data/production-telemetry")),
  );
}
function ledgerPath() { return path.join(root(), "deployment.json"); }
function emptyLedger() { return ledgerSchema.parse({ version: 1, samples: [] }); }

async function readLedger() {
  try {
    const encrypted = JSON.parse(await readFile(ledgerPath(), "utf8"));
    return ledgerSchema.parse(JSON.parse(decryptWithKeyring("production-telemetry", encrypted).plaintext));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return emptyLedger();
    throw error;
  }
}

async function writeLedger(ledger: z.infer<typeof ledgerSchema>) {
  await mkdir(root(), { recursive: true, mode: 0o700 });
  const target = ledgerPath();
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encryptWithKeyring("production-telemetry", ledger)), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
}

function prune(samples: readonly ProductionTelemetrySample[], now = Date.now()) {
  const limits = productionTelemetryLimits();
  const cutoff = now - limits.retentionDays * 86_400_000;
  return samples
    .filter((sample) => sample.recordedAt >= cutoff && sample.recordedAt <= now + 300_000)
    .sort((left, right) => right.recordedAt - left.recordedAt)
    .slice(0, limits.maxSamples);
}

async function mutate<T>(operation: () => Promise<T>) {
  const previous = mutationTail;
  let release!: () => void;
  mutationTail = new Promise<void>((resolve) => { release = resolve; });
  await previous;
  try { return await operation(); } finally { release(); }
}

export async function recordProductionTelemetryBatch(value: unknown) {
  const batch = parseProductionTelemetryBatch(value);
  return mutate(async () => {
    const ledger = await readLedger();
    const samples = prune([...batch.samples, ...ledger.samples]);
    await writeLedger(ledgerSchema.parse({ version: 1, samples }));
    return { accepted: batch.samples.length, retained: samples.length };
  });
}

function percentile(values: readonly number[], ratio: number) {
  if (values.length === 0) return null;
  const ordered = [...values].sort((left, right) => left - right);
  return ordered[Math.min(ordered.length - 1, Math.max(0, Math.ceil(ordered.length * ratio) - 1))] ?? null;
}

export async function readProductionTelemetrySummary() {
  const samples = prune((await readLedger()).samples);
  const metrics = Object.fromEntries(productionTelemetryMetricSchema.options.map((metric) => {
    const selected = samples.filter((sample) => sample.metric === metric);
    const values = selected.map((sample) => sample.valueMs);
    return [metric, {
      count: selected.length,
      failures: selected.filter((sample) => sample.outcome === "failure" || sample.outcome === "timeout").length,
      p50Ms: percentile(values, 0.5),
      p95Ms: percentile(values, 0.95),
    }];
  }));
  return { generatedAt: new Date().toISOString(), retainedSamples: samples.length, limits: productionTelemetryLimits(), metrics };
}

export async function deleteProductionTelemetry(confirmation: string) {
  if (confirmation !== "DELETE TELEMETRY") throw new Error("Type DELETE TELEMETRY to clear production telemetry.");
  return mutate(async () => {
    await writeLedger(emptyLedger());
    return { deleted: true };
  });
}
