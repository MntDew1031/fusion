import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import type { ProviderConfig } from "@/lib/provider-config";
import { MAX_CONTEXT_OVERRIDE, MIN_CONTEXT_OVERRIDE, providerModelOverrideKey } from "@/lib/provider-model";

export const contextOverrideValueSchema = z.number().int().min(MIN_CONTEXT_OVERRIDE).max(MAX_CONTEXT_OVERRIDE);
export const contextOverrideKeySchema = z.string().max(1_500);
const providerContextOverridesSchema = z.record(contextOverrideKeySchema, contextOverrideValueSchema);
const maxOverrides = 500;
const pendingWrites = new Map<string, Promise<unknown>>();

function ownerFile(ownerId: string) {
  const directory = process.env.FUSION_PROVIDER_CONTEXT_DATA_ROOT ??
    (process.env.NODE_ENV === "production" ? "/data/provider-context" : ".fusion-data/provider-context");
  const filename = createHash("sha256").update(ownerId).digest("hex") + ".json";
  return path.resolve(/* turbopackIgnore: true */ directory, filename);
}

export async function readProviderContextOverrides(ownerId: string) {
  try {
    return providerContextOverridesSchema.parse(JSON.parse(await readFile(ownerFile(ownerId), "utf8")));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return {};
    throw error;
  }
}

export async function readProviderContextOverride(ownerId: string, config: ProviderConfig | undefined, modelId: string) {
  const overrides = await readProviderContextOverrides(ownerId);
  return overrides[providerModelOverrideKey({
    mode: config?.kind ?? "server",
    baseUrl: config?.baseUrl ?? "",
    modelId,
  })];
}

export async function writeProviderContextOverride(ownerId: string, key: string, value: number | null) {
  contextOverrideKeySchema.parse(key);
  const previous = pendingWrites.get(ownerId);
  const pending = (async () => {
    await previous?.catch(() => undefined);
    const overrides = await readProviderContextOverrides(ownerId);
    if (value === null) delete overrides[key];
    else overrides[key] = contextOverrideValueSchema.parse(value);
    if (Object.keys(overrides).length > maxOverrides) throw new RangeError("Remove an override before adding another.");
    const target = ownerFile(ownerId);
    await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
    const temporary = `${target}.${randomUUID()}.tmp`;
    try {
      await writeFile(temporary, JSON.stringify(providerContextOverridesSchema.parse(overrides)), { encoding: "utf8", mode: 0o600 });
      await rename(temporary, target);
    } finally {
      await rm(temporary, { force: true }).catch(() => undefined);
    }
    return overrides;
  })();
  pendingWrites.set(ownerId, pending);
  try {
    return await pending;
  } finally {
    if (pendingWrites.get(ownerId) === pending) pendingWrites.delete(ownerId);
  }
}
