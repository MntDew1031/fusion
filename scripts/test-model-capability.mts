import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { formatModelCapability, resolveModelCapability } from "../src/lib/model-capability.ts";

const localProvider = (kind: "ollama" | "llamacpp", modelId: string) => ({
  kind,
  providerId: kind,
  modelId,
  baseUrl: "http://127.0.0.1:11434/v1",
});

const compact = resolveModelCapability({
  modelId: "qwen3.5:4b",
  providerConfig: localProvider("ollama", "qwen3.5:4b"),
});
assert.equal(compact.id, "compact");
assert.equal(compact.multiFile, false);
assert.equal(compact.contextFiles, 6);
assert.equal(compact.verificationRetries, 0);

assert.equal(resolveModelCapability({
  modelId: "granite4.1:3b",
  providerConfig: {
    kind: "litellm",
    providerId: "litellm",
    modelId: "granite4.1:3b",
    baseUrl: "http://127.0.0.1:4000/v1",
  },
}).id, "compact");

assert.equal(resolveModelCapability({
  modelId: "llama3.2:latest",
  providerConfig: {
    kind: "litellm",
    providerId: "litellm",
    modelId: "llama3.2:latest",
    baseUrl: "http://127.0.0.1:4000/v1",
  },
}).id, "compact");

assert.equal(resolveModelCapability({
  modelId: "SP-gemma4:26b",
  providerConfig: localProvider("llamacpp", "SP-gemma4:26b"),
}).id, "advanced");

assert.equal(resolveModelCapability({
  modelId: "gpt-5.4-mini",
  providerConfig: {
    kind: "openai",
    providerId: "openai",
    modelId: "gpt-5.4-mini",
    baseUrl: "https://api.openai.com/v1",
  },
}).id, "standard");

const subscription = resolveModelCapability({
  modelId: "codex-auto",
  subscriptionRuntime: "codex-subscription",
});
assert.equal(subscription.id, "advanced");
assert.match(formatModelCapability(subscription), /12 agent steps/);

console.log("model capability regression passed: local sizing, hosted defaults, and subscription profiles");
