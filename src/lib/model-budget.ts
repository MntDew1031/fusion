import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { providerKindSchema, subscriptionRuntimeSchema } from "@/lib/provider-config";
import { decryptWithKeyring, encryptWithKeyring } from "@/lib/encryption-keyring";

export const modelProviderModeSchema = z.enum(["server", ...subscriptionRuntimeSchema.options, ...providerKindSchema.options]);
const policySchema = z.object({
  allowedProviderModes: z.array(modelProviderModeSchema).min(1).max(modelProviderModeSchema.options.length),
  monthlyRequestLimit: z.number().int().min(1).max(100_000),
  monthlyEstimatedInputTokens: z.number().int().min(1_000).max(100_000_000),
});
const usageSchema = z.object({ month: z.string().regex(/^\d{4}-\d{2}$/), requests: z.number().int().nonnegative(), estimatedInputTokens: z.number().int().nonnegative(), updatedAt: z.string().datetime() });
const recordSchema = z.object({ version: z.literal(1), ownerId: z.string().min(1).max(320), policy: policySchema, usage: usageSchema });
export type ModelBudgetPolicy = z.infer<typeof policySchema>;
export type ModelBudgetUsage = z.infer<typeof usageSchema>;
export class ModelBudgetError extends Error { readonly status: number; constructor(message: string, status: number) { super(message); this.status = status; } }
let mutationTail = Promise.resolve();

function integerEnv(name: string, fallback: number, minimum: number, maximum: number) { const value = process.env[name]?.trim() ?? ""; return /^\d+$/.test(value) ? Math.max(minimum, Math.min(maximum, Number(value))) : fallback; }
export function modelBudgetMaximum(): ModelBudgetPolicy {
  const allowed = (process.env.FUSION_MODEL_PROVIDER_ALLOWLIST ?? modelProviderModeSchema.options.join(",")).split(",").map((value) => value.trim()).filter(Boolean).flatMap((value) => { const parsed = modelProviderModeSchema.safeParse(value); return parsed.success ? [parsed.data] : []; });
  return policySchema.parse({ allowedProviderModes: [...new Set(allowed)].length ? [...new Set(allowed)] : ["server"], monthlyRequestLimit: integerEnv("FUSION_MODEL_MAX_REQUESTS_PER_MONTH", 1_000, 1, 100_000), monthlyEstimatedInputTokens: integerEnv("FUSION_MODEL_MAX_INPUT_TOKENS_PER_MONTH", 2_000_000, 1_000, 100_000_000) });
}
function defaultPolicy() { return modelBudgetMaximum(); }
function month(now = new Date()) { return now.toISOString().slice(0, 7); }
function emptyUsage(now = new Date()): ModelBudgetUsage { return { month: month(now), requests: 0, estimatedInputTokens: 0, updatedAt: now.toISOString() }; }
function root() { return path.resolve(/* turbopackIgnore: true */ process.env.FUSION_MODEL_BUDGET_DATA_ROOT ?? (process.env.NODE_ENV === "production" ? "/data/model-budgets" : path.join(process.cwd(), ".fusion-data/model-budgets"))); }
function ownerPath(ownerId: string) { return path.join(root(), `${createHash("sha256").update(ownerId).digest("hex")}.json`); }
function encrypt(value: unknown) { return encryptWithKeyring("model-budget", value); }
function decrypt(value: unknown) { return decryptWithKeyring("model-budget", value).plaintext; }
function capPolicy(requested: ModelBudgetPolicy) { const maximum = modelBudgetMaximum(); const allowedProviderModes = requested.allowedProviderModes.filter((mode) => maximum.allowedProviderModes.includes(mode)); if (allowedProviderModes.length === 0) throw new ModelBudgetError("Choose at least one provider mode allowed by the Fusion operator.", 400); return policySchema.parse({ allowedProviderModes, monthlyRequestLimit: Math.min(requested.monthlyRequestLimit, maximum.monthlyRequestLimit), monthlyEstimatedInputTokens: Math.min(requested.monthlyEstimatedInputTokens, maximum.monthlyEstimatedInputTokens) }); }
function normalized(record: z.infer<typeof recordSchema>, now = new Date()) { return record.usage.month === month(now) ? record : { ...record, usage: emptyUsage(now) }; }
async function readRecord(ownerId: string) { try { const record = recordSchema.parse(JSON.parse(decrypt(JSON.parse(await readFile(ownerPath(ownerId), "utf8"))))); if (record.ownerId !== ownerId) throw new ModelBudgetError("Model budget ownership could not be verified.", 500); return normalized(record); } catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return recordSchema.parse({ version: 1, ownerId, policy: defaultPolicy(), usage: emptyUsage() }); throw error; } }
async function writeRecord(ownerId: string, value: z.infer<typeof recordSchema>) { const target = ownerPath(ownerId); await mkdir(path.dirname(target), { recursive: true, mode: 0o700 }); const temporary = `${target}.${randomUUID()}.tmp`; await writeFile(temporary, JSON.stringify(encrypt(value)), { encoding: "utf8", mode: 0o600 }); await rename(temporary, target); }
async function withMutation<T>(operation: () => Promise<T>) { const previous = mutationTail; let release!: () => void; mutationTail = new Promise<void>((resolve) => { release = resolve; }); await previous; try { return await operation(); } finally { release(); } }
export function estimateModelInputTokens(value: unknown) { return Math.max(1, Math.ceil(Buffer.byteLength(JSON.stringify(value), "utf8") / 4)); }
export async function readModelBudget(ownerId: string) { const record = await readRecord(ownerId); return { policy: record.policy, usage: record.usage, maximum: modelBudgetMaximum() }; }
export async function writeModelBudget(ownerId: string, input: unknown) { const policy = capPolicy(policySchema.parse(input)); return withMutation(async () => { const record = await readRecord(ownerId); const next = recordSchema.parse({ ...record, policy }); await writeRecord(ownerId, next); return { policy: next.policy, usage: next.usage, maximum: modelBudgetMaximum() }; }); }
export async function reserveModelBudget(ownerId: string, providerModeInput: string, estimatedInputTokens: number) { const providerMode = modelProviderModeSchema.parse(providerModeInput); const inputTokens = Math.max(1, Math.min(10_000_000, Math.ceil(estimatedInputTokens))); return withMutation(async () => { const record = await readRecord(ownerId); if (!record.policy.allowedProviderModes.includes(providerMode)) throw new ModelBudgetError(`The ${providerMode} provider mode is disabled by this identity's policy.`, 403); if (record.usage.requests + 1 > record.policy.monthlyRequestLimit) throw new ModelBudgetError("This identity reached its monthly model request limit.", 429); if (record.usage.estimatedInputTokens + inputTokens > record.policy.monthlyEstimatedInputTokens) throw new ModelBudgetError("This identity reached its monthly estimated input-token limit.", 429); const usage = usageSchema.parse({ ...record.usage, requests: record.usage.requests + 1, estimatedInputTokens: record.usage.estimatedInputTokens + inputTokens, updatedAt: new Date().toISOString() }); await writeRecord(ownerId, recordSchema.parse({ ...record, usage })); return { policy: record.policy, usage, maximum: modelBudgetMaximum(), reserved: { requests: 1, estimatedInputTokens: inputTokens, providerMode } }; }); }
