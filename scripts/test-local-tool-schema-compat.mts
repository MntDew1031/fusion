import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { localModelVerificationSchema } from "../src/mastra/tools/workflow-tools.ts";

const toolSchema = localModelVerificationSchema.toJSONSchema() as {
  properties?: Record<string, Record<string, unknown>>;
};
const workflowRunId = toolSchema.properties?.workflowRunId;
const commands = toolSchema.properties?.commands as {
  items?: {
    maxLength?: number;
  };
} | undefined;

assert.ok(workflowRunId, "the verification tool must expose workflowRunId");
assert.equal(workflowRunId.type, "string");
assert.equal(workflowRunId.minLength, 36);
assert.equal(workflowRunId.maxLength, 36);
assert.equal(
  "pattern" in workflowRunId,
  false,
  "provider-facing tool schemas must not emit the complex UUID regex that llama.cpp cannot compile",
);
assert.equal(
  "format" in workflowRunId,
  false,
  "provider-facing tool schemas must not require a format keyword to validate workflow IDs",
);
assert.equal(
  commands?.items?.maxLength,
  1_000,
  "verification commands must stay within llama.cpp's grammar-safe length bound",
);

assert.equal(localModelVerificationSchema.safeParse({
  summary: "continue verification",
  commands: ['{"label":"typecheck","command":"npm","args":["run","typecheck"],"cwd":"."}'],
  retries: 1,
  workflowRunId: "not-a-valid-workflow-run-identifier!!",
  recoveryMode: "repair",
}).success, false, "execution-time validation must still reject a malformed workflow ID");

assert.equal(localModelVerificationSchema.safeParse({
  summary: "continue verification",
  commands: ['{"label":"typecheck","command":"npm","args":["run","typecheck"],"cwd":"."}'],
  retries: 1,
  workflowRunId: "123e4567-e89b-12d3-a456-426614174000",
  recoveryMode: "repair",
}).success, true, "a valid workflow ID must remain accepted");

console.log("local tool-schema compatibility regression passed: grammar-safe workflow schema with strict runtime validation");
