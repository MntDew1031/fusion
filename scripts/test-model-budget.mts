import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
const root = await mkdtemp(path.join(os.tmpdir(), "fusion-model-budget-"));
process.env.FUSION_MODEL_BUDGET_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-model-budget-secret-at-least-32-characters";
process.env.FUSION_MODEL_PROVIDER_ALLOWLIST = "server,litellm,codex-subscription";
process.env.FUSION_MODEL_MAX_REQUESTS_PER_MONTH = "3";
process.env.FUSION_MODEL_MAX_INPUT_TOKENS_PER_MONTH = "1000";
const { estimateModelInputTokens, modelBudgetMaximum, readModelBudget, reserveModelBudget, writeModelBudget } = await import("../src/lib/model-budget");
try {
  assert.deepEqual(modelBudgetMaximum(), { allowedProviderModes: ["server", "litellm", "codex-subscription"], monthlyRequestLimit: 3, monthlyEstimatedInputTokens: 1000 });
  assert.equal(estimateModelInputTokens("12345678"), 3);
  const configured = await writeModelBudget("owner-a", { allowedProviderModes: ["server", "openai"], monthlyRequestLimit: 99, monthlyEstimatedInputTokens: 99999 });
  assert.deepEqual(configured.policy, { allowedProviderModes: ["server"], monthlyRequestLimit: 3, monthlyEstimatedInputTokens: 1000 });
  await assert.rejects(reserveModelBudget("owner-a", "openai", 10), /disabled/);
  await reserveModelBudget("owner-a", "server", 100);
  await reserveModelBudget("owner-a", "server", 100);
  await reserveModelBudget("owner-a", "server", 100);
  await assert.rejects(reserveModelBudget("owner-a", "server", 1), /request limit/);
  assert.equal((await readModelBudget("owner-a")).usage.requests, 3);
  assert.equal((await readModelBudget("owner-b")).usage.requests, 0);
  const files = await Promise.all((await readdir(root)).map((entry) => readFile(path.join(root, entry), "utf8")));
  assert.equal(files.some((value) => /owner-a|allowedProviderModes|estimatedInputTokens/.test(value)), false);
} finally { await rm(root, { recursive: true, force: true }); for (const key of ["FUSION_MODEL_BUDGET_DATA_ROOT","FUSION_CONNECTION_SECRET","FUSION_MODEL_PROVIDER_ALLOWLIST","FUSION_MODEL_MAX_REQUESTS_PER_MONTH","FUSION_MODEL_MAX_INPUT_TOKENS_PER_MONTH"]) delete process.env[key]; }
console.log("Fusion encrypted model budget and provider-policy regression passed.");
