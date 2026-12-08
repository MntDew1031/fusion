"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import type { ProviderContextOverrideChange } from "@/lib/provider-model";
import { WEB_SUBSCRIPTION_RUNTIME_AVAILABLE } from "@/lib/web-companion-copy";

import {
  DEFAULT_PROVIDER_PREFERENCE,
  preferenceToProviderConfig,
  preferenceToSubscriptionRuntime,
  providerPreferenceSchema,
  type ProviderConfig,
  type ProviderPreference,
  type SubscriptionRuntime,
} from "@/lib/provider-config";

type PreferenceStorage = Pick<Storage, "getItem" | "setItem" | "removeItem">;

export interface ProviderPreferenceStorageKeys {
  readonly preference: string;
  readonly apiKey: string;
}

export interface ProviderPreferenceControllerOptions {
  readonly codeWorkspaceEnabled: boolean;
  readonly storageKeys: ProviderPreferenceStorageKeys;
  readonly hydrated?: boolean;
  readonly onNotice?: (message: string) => void;
}

export interface ProviderPreferenceController {
  readonly providerPreference: ProviderPreference;
  readonly activeProviderConfig: ProviderConfig | undefined;
  readonly subscriptionRuntime: SubscriptionRuntime | undefined;
  readonly hydrateProviderPreference: () => ProviderPreference | null;
  readonly saveProvider: (preference: ProviderPreference, override?: ProviderContextOverrideChange) => Promise<boolean>;
  readonly selectAvailableModel: (modelId: string) => void;
  readonly synchronizeServerModel: (modelId: string) => void;
}

export function parseStoredProviderPreference(
  value: string | null,
  apiKey: string | null,
): ProviderPreference | null {
  if (!value) return null;
  try {
    const parsed = providerPreferenceSchema.safeParse({
      ...JSON.parse(value) as object,
      apiKey: apiKey ?? "",
    });
    return parsed.success ? parsed.data : null;
  } catch {
    return null;
  }
}

export function persistProviderPreferenceToStorage(
  preference: ProviderPreference,
  localStorage: PreferenceStorage,
  sessionStorage: PreferenceStorage,
  storageKeys: ProviderPreferenceStorageKeys,
) {
  const { apiKey, contextWindowOverrides, ...safePreference } = preference;
  void contextWindowOverrides;
  localStorage.setItem(storageKeys.preference, JSON.stringify(safePreference));
  if (apiKey) sessionStorage.setItem(storageKeys.apiKey, apiKey);
  else sessionStorage.removeItem(storageKeys.apiKey);
}

export function restoreProviderPreferenceFromStorage(
  localStorage: PreferenceStorage,
  sessionStorage: PreferenceStorage,
  storageKeys: ProviderPreferenceStorageKeys,
): ProviderPreference | null {
  const storedPreference = localStorage.getItem(storageKeys.preference);
  const storedApiKey = sessionStorage.getItem(storageKeys.apiKey);
  const preference = parseStoredProviderPreference(storedPreference, storedApiKey);
  if (storedPreference && !preference) localStorage.removeItem(storageKeys.preference);
  if (!preference) sessionStorage.removeItem(storageKeys.apiKey);
  return preference;
}

export function effectiveProviderPreference(
  saved: ProviderPreference,
  codeWorkspaceEnabled: boolean,
  deploymentModelId = "",
): ProviderPreference {
  if (codeWorkspaceEnabled || !preferenceToSubscriptionRuntime(saved)) return saved;
  return { ...DEFAULT_PROVIDER_PREFERENCE, modelId: deploymentModelId };
}

export function useProviderPreferenceController({
  codeWorkspaceEnabled,
  storageKeys,
  hydrated = false,
  onNotice,
}: ProviderPreferenceControllerOptions): ProviderPreferenceController {
  const [savedPreference, setProviderPreference] = useState<ProviderPreference>(
    DEFAULT_PROVIDER_PREFERENCE,
  );
  const [fallbackServerModel, setFallbackServerModel] = useState("");
  const [overrides, setOverrides] = useState<Record<string, number>>();
  const subscriptionEnabled = codeWorkspaceEnabled && WEB_SUBSCRIPTION_RUNTIME_AVAILABLE;
  const subscriptionUnavailable = !subscriptionEnabled && Boolean(preferenceToSubscriptionRuntime(savedPreference));
  const providerPreference = useMemo(() => ({
    ...effectiveProviderPreference(savedPreference, subscriptionEnabled, fallbackServerModel),
    contextWindowOverrides: overrides,
  }), [savedPreference, subscriptionEnabled, fallbackServerModel, overrides]);
  const preferenceStorageKey = storageKeys.preference;
  const apiKeyStorageKey = storageKeys.apiKey;

  const persistProviderPreference = useCallback((preference: ProviderPreference) => {
    persistProviderPreferenceToStorage(
      preference,
      window.localStorage,
      window.sessionStorage,
      { preference: preferenceStorageKey, apiKey: apiKeyStorageKey },
    );
  }, [apiKeyStorageKey, preferenceStorageKey]);

  const hydrateProviderPreference = useCallback(() => {
    const preference = restoreProviderPreferenceFromStorage(
      window.localStorage,
      window.sessionStorage,
      { preference: preferenceStorageKey, apiKey: apiKeyStorageKey },
    );
    if (preference) setProviderPreference(preference);
    return preference;
  }, [apiKeyStorageKey, preferenceStorageKey]);

  useEffect(() => {
    if (!hydrated) return;
    const request = new AbortController();
    void fetch("/api/provider-context-overrides", { cache: "no-store", signal: request.signal })
      .then(async (response) => {
        if (!response.ok) return;
        const payload = await response.json() as { overrides: Record<string, number> };
        if (!request.signal.aborted) setOverrides((current) => current ?? payload.overrides);
      }).catch(() => undefined);
    return () => request.abort();
  }, [hydrated]);

  const saveProvider = useCallback(async (preference: ProviderPreference, override?: ProviderContextOverrideChange) => {
    if (!subscriptionEnabled && preferenceToSubscriptionRuntime(preference)) return false;
    if (override) {
      try {
        const response = await fetch("/api/provider-context-overrides", {
          method: "PATCH",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ mode: preference.mode, baseUrl: preference.baseUrl, ...override }),
        });
        const payload = await response.json() as { overrides?: Record<string, number>; error?: string };
        if (!response.ok || !payload.overrides) throw new Error(payload.error);
        setOverrides(payload.overrides);
      } catch {
        onNotice?.("Context size override could not be saved.");
        return false;
      }
    }
    setProviderPreference(preference);
    persistProviderPreference(preference);
    onNotice?.("Provider saved. New messages will use this connection.");
    return true;
  }, [subscriptionEnabled, onNotice, persistProviderPreference]);

  const selectAvailableModel = useCallback((modelId: string) => {
    setProviderPreference((current) => {
      const next = { ...effectiveProviderPreference(current, subscriptionEnabled), modelId };
      persistProviderPreference(next);
      return next;
    });
    onNotice?.(`Model switched to ${modelId}.`);
  }, [subscriptionEnabled, onNotice, persistProviderPreference]);

  const synchronizeServerModel = useCallback((modelId: string) => {
    if (subscriptionUnavailable) {
      setFallbackServerModel(modelId);
      return;
    }
    setProviderPreference((current) => {
      if (current.mode !== "server" || current.modelId === modelId) return current;
      const next = { ...current, modelId };
      persistProviderPreference(next);
      return next;
    });
  }, [persistProviderPreference, subscriptionUnavailable]);

  const activeProviderConfig = useMemo(
    () => preferenceToProviderConfig(providerPreference),
    [providerPreference],
  );
  const subscriptionRuntime = useMemo(
    () => preferenceToSubscriptionRuntime(providerPreference),
    [providerPreference],
  );

  return {
    providerPreference,
    activeProviderConfig,
    subscriptionRuntime,
    hydrateProviderPreference,
    saveProvider,
    selectAvailableModel,
    synchronizeServerModel,
  };
}
