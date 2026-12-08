import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { agentRunPolicy } from "../src/lib/agent-run-policy.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { resolveModelCapability } from "../src/lib/model-capability.ts";

const compact = resolveModelCapability({ modelId: "llama3.2:latest" });
const standard = resolveModelCapability({ modelId: "generic-coding-model" });

assert.deepEqual(agentRunPolicy({
  prompt: "Reply with exactly FUSION_MATRIX_OK",
  capability: compact,
  browserToolChoice: undefined,
}), { directResponseOnly: true, toolChoice: "none" });

assert.deepEqual(agentRunPolicy({
  prompt: "test",
  capability: compact,
  browserToolChoice: undefined,
}), { directResponseOnly: true, toolChoice: "none" });

assert.deepEqual(agentRunPolicy({
  prompt: "Implement the authentication middleware",
  capability: compact,
  browserToolChoice: undefined,
}), { directResponseOnly: false, toolChoice: undefined });

assert.deepEqual(agentRunPolicy({
  prompt: "Click the sign-in button in the browser",
  capability: standard,
  browserToolChoice: "required",
}), { directResponseOnly: false, toolChoice: "required" });

assert.deepEqual(agentRunPolicy({
  prompt: "What is visible in the browser?",
  capability: standard,
  browserToolChoice: "none",
}), { directResponseOnly: true, toolChoice: "none" });

console.log("agent run policy regression passed: direct answers suppress tools while browser actions remain native");
