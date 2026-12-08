import assert from "node:assert/strict";
import { test } from "node:test";
import { nativeWorkspaceSchema, parseNativeWorkspaceInput } from "../../../../src/mastra/tools/native-workspace-tool-schema";

test("only a raw project command can request one run with networking", () => {
  const grantId = "11111111-1111-4111-8111-111111111111";
  const raw = nativeWorkspaceSchema.parse({ version: 1, grantId, tools: ["runCommand", "readFile"] });
  const declared = nativeWorkspaceSchema.parse({ version: 2, grantId, tools: ["runCommand"], declaredCommandIds: [grantId] });
  const command = { path: ".", command: "make fetch", requestsNetwork: true };
  assert.deepEqual(parseNativeWorkspaceInput(raw, "runCommand", command), command);
  assert.throws(() => parseNativeWorkspaceInput(raw, "readFile", { path: "fixture", requestsNetwork: true }));
  assert.throws(() => parseNativeWorkspaceInput(raw, "runCommand", { ...command, requestsNetwork: false }));
  assert.throws(() => parseNativeWorkspaceInput(raw, "runCommand", { ...command, requestsNetwork: "true" }));
  assert.throws(() => parseNativeWorkspaceInput(raw, "runCommand", { ...command, requestsNetwork: null }));
  assert.throws(() => parseNativeWorkspaceInput(declared, "runCommand", { path: ".", commandId: grantId, requestsNetwork: true }));
});
