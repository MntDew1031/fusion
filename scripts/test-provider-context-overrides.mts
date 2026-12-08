import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { providerModelOverrideKey, resolveModelContext, type ProviderModel } from "../src/lib/provider-model";
import { readProviderContextOverride, readProviderContextOverrides, writeProviderContextOverride } from "../src/lib/provider-context-overrides";

const root = await mkdtemp(path.join(tmpdir(), "fusion-context-overrides-"));
process.env.FUSION_PROVIDER_CONTEXT_DATA_ROOT = root;
try {
  const custom = { kind: "custom" as const, baseUrl: "https://example.test/v1", providerId: "test", modelId: "fixture-model" };
  const server = { mode: "server" as const, baseUrl: "", modelId: custom.modelId };
  const customKey = providerModelOverrideKey({ mode: custom.kind, ...custom });
  const serverKey = providerModelOverrideKey(server);
  assert.notEqual(customKey, serverKey);
  await Promise.all([
    writeProviderContextOverride("owner-a", customKey, 20_000),
    writeProviderContextOverride("owner-a", serverKey, 40_000),
  ]);
  assert.equal(await readProviderContextOverride("owner-a", custom, custom.modelId), 20_000);
  assert.equal(await readProviderContextOverride("owner-a", undefined, custom.modelId), 40_000);
  assert.equal(await readProviderContextOverride("owner-b", custom, custom.modelId), undefined);
  assert.deepEqual(await readProviderContextOverrides("owner-b"), {});
  await writeProviderContextOverride("owner-a", customKey, null);
  assert.deepEqual(await readProviderContextOverrides("owner-a"), { [serverKey]: 40_000 });
  const longKey = providerModelOverrideKey({ mode: "custom", baseUrl: `https://example.test/${"界".repeat(200)}`, modelId: "fixture-model" });
  assert.ok(longKey.length > 1_500);
  await assert.rejects(writeProviderContextOverride("owner-a", longKey, 30_000));
  assert.deepEqual(await readProviderContextOverrides("owner-a"), { [serverKey]: 40_000 });

  const model: ProviderModel = {
    id: "fixture-model", name: "Fixture", contextWindow: 131_072, maxOutputTokens: 4_096,
    supportsReasoning: null, supportsFunctionCalling: false, supportsVision: null,
  };
  assert.deepEqual(resolveModelContext(model, 40_000), {
    contextWindowTokens: 131_072, inputBudgetTokens: 126_976, replyReserveTokens: 4_096, source: "provider",
  });
  assert.deepEqual(resolveModelContext(undefined, 40_000), {
    contextWindowTokens: 40_000, inputBudgetTokens: 30_000, replyReserveTokens: 10_000, source: "override",
  });
  assert.deepEqual(resolveModelContext(undefined, undefined), {
    contextWindowTokens: 8_000, inputBudgetTokens: 6_000, replyReserveTokens: 2_000, source: "unknown",
  });
  assert.equal(resolveModelContext({ ...model, maxOutputTokens: 131_072 }, undefined).inputBudgetTokens, 98_304);
  console.log("Provider sizes, reserve, owner isolation and clearing overrides passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
