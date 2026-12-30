import assert from "node:assert/strict";
import { z } from "zod";
import { inspectMemoryVaultTool } from "../src/mastra/tools/memory-tools";

// Exercise the registered tool schema only. No tool execution, vault I/O, or
// provider call is needed to reproduce the properties-only provider failure.
assert.ok(inspectMemoryVaultTool.inputSchema);
const inputSchema = inspectMemoryVaultTool.inputSchema as unknown as z.ZodType;
const providerSchema = inputSchema.toJSONSchema({ io: "input" }) as {
  type?: string;
  properties?: Record<string, unknown>;
  required?: string[];
};
assert.equal(providerSchema.type, "object");
const visibleProperties = providerSchema.properties ?? {};
assert.deepEqual(Object.keys(visibleProperties).sort(), ["action", "path", "query"]);
assert.ok(providerSchema.required?.includes("action"));

// This is all a properties-only local provider sees when choosing arguments.
const providerInput = (values: Record<string, unknown>) => Object.fromEntries(
  Object.entries(values).filter(([name]) => Object.hasOwn(visibleProperties, name)),
);

assert.deepEqual(
  inputSchema.parse(providerInput({ action: "search", query: "  favorite food  " })),
  { action: "search", query: "favorite food" },
);
assert.deepEqual(
  inputSchema.parse(providerInput({ action: "read", path: "shared/preferences/food.md" })),
  { action: "read", path: "shared/preferences/food.md" },
);
assert.deepEqual(
  inputSchema.parse(providerInput({ action: "search", query: "donuts", path: null })),
  { action: "search", query: "donuts" },
);

for (const invalid of [
  { action: "search" },
  { action: "search", query: "x" },
  { action: "search", query: "x".repeat(161) },
  { action: "search", query: "donuts", path: "shared/preferences/food.md" },
  { action: "read" },
  { action: "read", path: "../outside.md" },
  { action: "read", path: "shared/preferences/food.md", query: "donuts" },
  { action: "delete", path: "shared/preferences/food.md" },
  { action: "search", query: "donuts", unexpected: true },
]) {
  assert.equal(inputSchema.safeParse(invalid).success, false, JSON.stringify(invalid));
}

console.log("Memory inspect tool schema exposes flat provider properties and validates action-specific arguments.");
