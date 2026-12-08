import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { effectiveProviderPreference, parseStoredProviderPreference, persistProviderPreferenceToStorage, restoreProviderPreferenceFromStorage } from "../src/hooks/use-provider-preference-controller.ts";

class MemoryStorage {
  readonly values = new Map<string, string>();

  getItem(key: string) {
    return this.values.get(key) ?? null;
  }

  setItem(key: string, value: string) {
    this.values.set(key, value);
  }

  removeItem(key: string) {
    this.values.delete(key);
  }
}

const keys = { preference: "account:provider", apiKey: "account:provider-key" };
const preference = {
  mode: "litellm" as const,
  providerId: "litellm",
  modelId: "SP-gemma4:26b",
  reasoningEffort: "medium" as const,
  baseUrl: "http://10.168.1.146:31031/v1",
  apiKey: "secret-provider-key",
};

assert.equal(parseStoredProviderPreference(null, "orphan"), null);
assert.equal(parseStoredProviderPreference("not-json", "secret"), null);
assert.equal(parseStoredProviderPreference(JSON.stringify({ mode: "invalid" }), "secret"), null);

const localStorage = new MemoryStorage();
const sessionStorage = new MemoryStorage();
persistProviderPreferenceToStorage(preference, localStorage, sessionStorage, keys);
assert.equal(sessionStorage.getItem(keys.apiKey), "secret-provider-key");
assert.equal(localStorage.getItem(keys.preference)?.includes("secret-provider-key"), false);
assert.deepEqual(
  restoreProviderPreferenceFromStorage(localStorage, sessionStorage, keys),
  preference,
);

persistProviderPreferenceToStorage(
  { ...preference, modelId: "granite4.1:3b", apiKey: "" },
  localStorage,
  sessionStorage,
  keys,
);
assert.equal(sessionStorage.getItem(keys.apiKey), null);
assert.equal(
  restoreProviderPreferenceFromStorage(localStorage, sessionStorage, keys)?.modelId,
  "granite4.1:3b",
);

localStorage.setItem(keys.preference, JSON.stringify({ mode: "bad-shape" }));
sessionStorage.setItem(keys.apiKey, "must-be-cleared");
assert.equal(restoreProviderPreferenceFromStorage(localStorage, sessionStorage, keys), null);
assert.equal(localStorage.getItem(keys.preference), null);
assert.equal(sessionStorage.getItem(keys.apiKey), null);

sessionStorage.setItem(keys.apiKey, "orphan-key");
assert.equal(restoreProviderPreferenceFromStorage(localStorage, sessionStorage, keys), null);
assert.equal(sessionStorage.getItem(keys.apiKey), null);

assert.equal(effectiveProviderPreference(preference, false), preference, "API-backed providers stay selected in companion mode");
for (const mode of ["codex-subscription", "claude-subscription"] as const) {
  const saved = { ...preference, mode, modelId: "fixture-subscription-model", apiKey: "" };
  persistProviderPreferenceToStorage(saved, localStorage, sessionStorage, keys);
  const original = localStorage.getItem(keys.preference);
  const restored = restoreProviderPreferenceFromStorage(localStorage, sessionStorage, keys);
  assert.ok(restored);
  assert.equal(effectiveProviderPreference(restored, true), restored);
  const fallback = effectiveProviderPreference(restored, false);
  assert.equal(fallback.mode, "server");
  assert.equal(fallback.modelId, "", "Use the deployment's actual model until discovery.");
  assert.equal(effectiveProviderPreference(restored, false, "deployment-fixture").modelId, "deployment-fixture");
  assert.equal(localStorage.getItem(keys.preference), original, "Fallback does not replace the saved CLI preference.");
  assert.deepEqual(parseStoredProviderPreference(JSON.stringify(fallback), null), fallback);
}

const workspaceSource = readFileSync(
  new URL("../src/components/ide-workspace.tsx", import.meta.url),
  "utf8",
);
const coreRuntimeSource = readFileSync(
  new URL("../src/hooks/use-workspace-core-runtime.ts", import.meta.url),
  "utf8",
);
const foundationSource = readFileSync(
  new URL("../src/hooks/use-workspace-foundation-controller.ts", import.meta.url),
  "utf8",
);
assert.match(workspaceSource, /useWorkspaceCoreRuntime\(\{ identity, resourceId, codeWorkspaceEnabled \}\)/);
assert.match(coreRuntimeSource, /useWorkspaceFoundationController\(resourceId, codeWorkspaceEnabled\)/);
assert.match(foundationSource, /useProviderPreferenceController\(\{/);
assert.doesNotMatch(workspaceSource, /useState<ProviderPreference>/);
assert.doesNotMatch(workspaceSource, /providerPreferenceSchema/);
assert.doesNotMatch(workspaceSource, /preferenceToProviderConfig/);
assert.doesNotMatch(workspaceSource, /preferenceToSubscriptionRuntime/);
assert.doesNotMatch(
  workspaceSource,
  /(?:localStorage|sessionStorage)\.(?:getItem|setItem|removeItem)\([^\n]*fusion-provider/,
);

const presentationSource = readFileSync(
  new URL("../src/hooks/use-provider-model-presentation.ts", import.meta.url),
  "utf8",
);
assert.match(presentationSource, /onServerModelChange\(serverModelId\)/);
assert.doesNotMatch(presentationSource, /setProviderPreference/);

console.log("Fusion provider preference restore, secret isolation, and ownership regression passed.");
