import "server-only";

import { createHmac, randomBytes } from "node:crypto";
import type { ProviderConfig } from "@/lib/provider-config";
import type { ProviderModel } from "@/lib/provider-model";
import { assertProviderAllowed, ProviderAccessError } from "@/lib/provider-security";

const MAX_RESPONSE_BYTES = 1_048_576;
const MAX_MODELS = 500;
const MAX_CACHED_CONFIGS = 128;
const MAX_CONFIGS_PER_OWNER = 8;
const MAX_CONCURRENT_REFRESHES = 8;
const TTL_MS = 3 * 60_000;
const RETRY_MS = 15_000;
const cacheKeySecret = randomBytes(32);

type CatalogResult = {
  readonly catalog: readonly ProviderModel[];
  readonly lastUpdated: string | null;
  readonly online: boolean;
  readonly stale: boolean;
  readonly reason?: "authentication" | "network" | "provider" | "busy";
  readonly statusCode?: number;
  readonly message?: string;
};

type CatalogEntry = {
  readonly ownerId: string;
  result: CatalogResult;
  refreshAfter: number;
  pending?: Promise<void>;
};

const cache = new Map<string, CatalogEntry>();
const refreshingOwners = new Set<string>();

const emptyResult: CatalogResult = {
  catalog: [],
  lastUpdated: null,
  online: false,
  stale: false,
};

class ProviderHttpError extends Error {
  readonly status: number;

  constructor(status: number) {
    super("Provider did not return a successful response.");
    this.status = status;
  }
}

function record(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function catalogText(value: unknown, apiKey?: string) {
  if (typeof value !== "string") return null;
  const text = value.trim();
  return text && text.length <= 200 && !/[\u0000-\u001f\u007f]/.test(text)
    && (!apiKey || !text.includes(apiKey)) ? text : null;
}

function tokenCount(value: unknown) {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0 ? value : null;
}

function capability(value: unknown) {
  return typeof value === "boolean" ? value : null;
}

function modelFields(row: Record<string, unknown>) {
  return {
    contextWindow: tokenCount(row.max_input_tokens) ?? tokenCount(row.context_length),
    maxOutputTokens: tokenCount(row.max_output_tokens),
    supportsReasoning: capability(row.supports_reasoning),
    supportsFunctionCalling: capability(row.supports_function_calling),
    supportsVision: capability(row.supports_vision),
  };
}

function smallestKnown(first: number | null, second: number | null) {
  return first === null ? second : second === null ? first : Math.min(first, second);
}

function commonAbility(first: boolean | null, second: boolean | null) {
  return first === false || second === false ? false : first ?? second;
}

function entries(payload: unknown, field: "data" | "models" = "data") {
  const value = record(payload);
  const rows = value.data ?? (field === "models" ? value.models : undefined);
  if (!Array.isArray(rows)) throw new Error("Unexpected provider catalog response.");
  return rows.slice(0, MAX_MODELS).map(record);
}

function listedModels(payload: unknown, apiKey?: string) {
  const models = new Map<string, ProviderModel>();
  for (const row of entries(payload, "models")) {
    const id = catalogText(row.id ?? row.model ?? row.name, apiKey);
    if (!id || models.has(id)) continue;
    models.set(id, { id, name: catalogText(row.name, apiKey) ?? id, ...modelFields(row) });
  }
  return [...models.values()];
}

function enrichModels(models: readonly ProviderModel[], payload: unknown, apiKey?: string) {
  const listedIds = new Set(models.map(({ id }) => id));
  const details = new Map<string, ProviderModel>();
  for (const row of entries(payload)) {
    const id = catalogText(row.model_name, apiKey);
    if (!id || !listedIds.has(id)) continue;
    const info = record(row.model_info);
    const name = catalogText(info.display_name ?? row.display_name, apiKey);
    const fields = modelFields(info);
    const prior = details.get(id);
    details.set(id, prior ? {
      id,
      name: name ?? prior.name,
      contextWindow: smallestKnown(prior.contextWindow, fields.contextWindow),
      maxOutputTokens: smallestKnown(prior.maxOutputTokens, fields.maxOutputTokens),
      supportsReasoning: commonAbility(prior.supportsReasoning, fields.supportsReasoning),
      supportsFunctionCalling: commonAbility(prior.supportsFunctionCalling, fields.supportsFunctionCalling),
      supportsVision: commonAbility(prior.supportsVision, fields.supportsVision),
    } : { id, name: name ?? id, ...fields });
  }
  return models.map((model) => {
    const info = details.get(model.id);
    if (!info) return model;
    return {
      ...model,
      name: info.name === model.id ? model.name : info.name,
      contextWindow: info.contextWindow ?? model.contextWindow,
      maxOutputTokens: info.maxOutputTokens ?? model.maxOutputTokens,
      supportsReasoning: info.supportsReasoning ?? model.supportsReasoning,
      supportsFunctionCalling: info.supportsFunctionCalling ?? model.supportsFunctionCalling,
      supportsVision: info.supportsVision ?? model.supportsVision,
    };
  });
}

async function fetchJson(url: string, headers: Headers, signal: AbortSignal) {
  const response = await fetch(url, { headers, signal, cache: "no-store", redirect: "error" });
  if (!response.ok || Number(response.headers.get("content-length")) > MAX_RESPONSE_BYTES) {
    void response.body?.cancel().catch(() => undefined);
    if (!response.ok) throw new ProviderHttpError(response.status);
    throw new Error("Provider response exceeded the size limit.");
  }
  const reader = response.body?.getReader();
  if (!reader) throw new Error("Provider response was empty.");
  const decoder = new TextDecoder();
  let bytes = 0;
  let json = "";
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    bytes += value.byteLength;
    if (bytes > MAX_RESPONSE_BYTES) {
      void reader.cancel().catch(() => undefined);
      throw new Error("Provider response exceeded the size limit.");
    }
    json += decoder.decode(value, { stream: true });
  }
  return { payload: JSON.parse(json + decoder.decode()) as unknown, status: response.status };
}

async function refresh(config: ProviderConfig, baseUrl: string, previous: CatalogResult): Promise<CatalogResult> {
  const deadline = AbortSignal.timeout(5_000);
  const controller = new AbortController();
  const signal = AbortSignal.any([deadline, controller.signal]);
  try {
    const headers = new Headers({ Accept: "application/json" });
    const apiKey = config.apiKey?.trim();
    if (apiKey) headers.set("Authorization", `Bearer ${apiKey}`);
    const list = fetchJson(`${baseUrl}/models`, headers, signal);
    const info = config.kind === "litellm"
      ? fetchJson(`${baseUrl}/model/info`, headers, signal).catch(() => null)
      : null;
    const { payload, status } = await list;
    const models = listedModels(payload, apiKey);
    if (info) {
      const details = await info;
      try {
        if (details) return {
          catalog: enrichModels(models, details.payload, apiKey),
          lastUpdated: new Date().toISOString(),
          statusCode: status,
          online: true,
          stale: false,
        };
      } catch {
        // The list remains usable when LiteLLM cannot describe its models.
      }
      const prior = new Map(previous.catalog.map((model) => [model.id, model]));
      return {
        catalog: models.map((model) => prior.get(model.id) ?? model),
        lastUpdated: previous.lastUpdated ?? new Date().toISOString(),
        online: true,
        stale: true,
        statusCode: status,
      };
    }
    return {
      catalog: models,
      lastUpdated: new Date().toISOString(),
      statusCode: status,
      online: true,
      stale: false,
    };
  } catch (error) {
    const statusCode = error instanceof ProviderHttpError ? error.status : undefined;
    const authentication = statusCode === 401 || statusCode === 403;
    return {
      catalog: previous.catalog,
      lastUpdated: previous.lastUpdated,
      stale: previous.lastUpdated !== null,
      online: false,
      statusCode,
      reason: authentication ? "authentication" : statusCode ? "provider" : "network",
      message: authentication
        ? "The endpoint rejected the API key. Check the key and test again."
        : statusCode
          ? `The provider returned HTTP ${statusCode}.`
          : deadline.aborted
            ? "Fusion could not reach the model endpoint within 5 seconds. Check the URL and cluster egress policy."
            : "The model catalog could not be read.",
    };
  } finally {
    controller.abort();
  }
}

export async function getProviderModelCatalog(
  ownerId: string,
  config: ProviderConfig,
  { force = false } = {},
): Promise<CatalogResult> {
  assertProviderAllowed(config);
  const url = new URL(config.baseUrl);
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    throw new ProviderAccessError("Provider URLs must use HTTP or HTTPS.");
  }
  if (url.href !== url.origin + url.pathname) {
    throw new ProviderAccessError("Provider URLs cannot contain a query or fragment.");
  }
  const baseUrl = url.href.replace(/\/+$/, "");
  const key = createHmac("sha256", cacheKeySecret)
    .update(JSON.stringify([ownerId, config.kind, baseUrl, config.apiKey ?? ""])).digest("hex");

  let entry = cache.get(key);
  const now = Date.now();
  const canRefresh = !refreshingOwners.has(ownerId) && refreshingOwners.size < MAX_CONCURRENT_REFRESHES;
  if (!entry && canRefresh) {
    const owned = [...cache].filter(([, item]) => item.ownerId === ownerId);
    if (owned.length >= MAX_CONFIGS_PER_OWNER || cache.size >= MAX_CACHED_CONFIGS) {
      // Reuse the caller's own cache space before reclaiming an expired slot.
      const reclaim = owned.find(([, item]) => !item.pending)
        ?? [...cache].find(([, item]) => !item.pending && item.refreshAfter <= now);
      if (reclaim) cache.delete(reclaim[0]);
    }
    if (cache.size < MAX_CACHED_CONFIGS) {
      entry = { ownerId, result: emptyResult, refreshAfter: 0 };
      cache.set(key, entry);
    }
  } else if (entry) {
    cache.delete(key);
    cache.set(key, entry);
  }

  if (!entry) return catalogBusy(emptyResult, false);
  const expired = now >= entry.refreshAfter;
  if ((force || expired) && !entry.pending) {
    if (!canRefresh) return catalogBusy(entry.result, expired);
    const current = entry;
    refreshingOwners.add(ownerId);
    current.pending = refresh(config, baseUrl, current.result).then((result) => {
      current.result = result;
      current.refreshAfter = Date.now() + (result.online && !result.stale ? TTL_MS : RETRY_MS);
    }).finally(() => {
      current.pending = undefined;
      refreshingOwners.delete(ownerId);
    });
  }

  if (entry.pending && (force || entry.result.lastUpdated === null)) await entry.pending;
  if (Date.now() >= entry.refreshAfter && entry.result.lastUpdated) {
    return { ...entry.result, stale: true };
  }
  return entry.result;
}

function catalogBusy(previous: CatalogResult, expired: boolean): CatalogResult {
  return {
    ...previous,
    stale: previous.stale || (expired && previous.lastUpdated !== null),
    reason: "busy",
    statusCode: undefined,
    message: "The model catalog is busy. Try again in a moment.",
  };
}
