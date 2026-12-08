import assert from "node:assert/strict";
import { test } from "node:test";
import { nativeWorkspaceInstructions } from "../../../../src/mastra/agents/native-local-chat-agent";
import { nativeWorkspaceSchema, parseNativeWorkspaceInput } from "../../../../src/mastra/tools/native-workspace-tool-schema";
import { nativeWorkspaceToolsFor } from "../../../../src/mastra/tools/native-workspace-tools";

test("an outside edit request does not grant outside reads, shell paths, or Full access", () => {
  const offer = {
    version: 1, grantId: "11111111-1111-4111-8111-111111111111",
    tools: ["readFile", "createFile", "movePath", "runCommand"], allowsOutsideEdits: true,
  } as const;
  const grant = nativeWorkspaceSchema.parse(offer);
  const edit = { path: "/private/tmp/synthetic.txt", text: "example" };
  assert.deepEqual(parseNativeWorkspaceInput(grant, "createFile", edit), edit);
  assert.deepEqual(parseNativeWorkspaceInput(grant, "movePath", { path: "old.txt", destination: edit.path }),
    { path: "old.txt", destination: edit.path });
  assert.throws(() => parseNativeWorkspaceInput(grant, "readFile", { path: edit.path }));
  assert.throws(() => parseNativeWorkspaceInput(grant, "runCommand", { path: edit.path, command: "pwd" }));
  assert.throws(() => parseNativeWorkspaceInput(grant, "createFile", { ...edit, path: "/private/tmp/../synthetic.txt" }));
  assert.throws(() => nativeWorkspaceSchema.parse({ ...offer, allowsOutsidePaths: true }));
  assert.throws(() => nativeWorkspaceSchema.parse({ ...offer, tools: ["readFile"] }));
  assert.throws(() => nativeWorkspaceSchema.parse({ ...offer, version: 2, declaredCommandIds: [offer.grantId] }));
  const instruction = nativeWorkspaceInstructions(grant);
  assert.match(instruction, /one outside edit/i);
  assert.doesNotMatch(instruction, /chat is in Full access mode/i);
});

test("native workspace full access schemas admit outside absolute paths while rejecting traversal", () => {
  const defaultGrant = nativeWorkspaceSchema.parse({
    version: 1,
    grantId: "11111111-1111-4111-8111-111111111111",
    tools: ["listDirectory", "readFile", "createFile", "editFile", "movePath", "runCommand"],
  });
  const fullAccessGrant = nativeWorkspaceSchema.parse({
    version: 1,
    grantId: "11111111-1111-4111-8111-111111111111",
    tools: ["listDirectory", "readFile", "createFile", "editFile", "movePath", "runCommand"],
    allowsOutsidePaths: true,
  });

  assert.throws(() => parseNativeWorkspaceInput(defaultGrant, "readFile", { path: "/tmp/outside.txt" }));
  assert.throws(() => parseNativeWorkspaceInput(defaultGrant, "createFile", { path: "/tmp/outside.txt", text: "hi" }));

  assert.deepEqual(parseNativeWorkspaceInput(fullAccessGrant, "readFile", { path: "/tmp/outside.txt" }), { path: "/tmp/outside.txt" });
  assert.deepEqual(
    parseNativeWorkspaceInput(fullAccessGrant, "movePath", { path: "/tmp/a.txt", destination: "/tmp/b.txt" }),
    { path: "/tmp/a.txt", destination: "/tmp/b.txt" },
  );
  assert.throws(() => parseNativeWorkspaceInput(fullAccessGrant, "readFile", { path: "/tmp/../etc/passwd" }));
  assert.throws(() => parseNativeWorkspaceInput(fullAccessGrant, "readFile", { path: "/tmp/\0bad" }));

  const defaultTools = nativeWorkspaceToolsFor(defaultGrant);
  const fullAccessTools = nativeWorkspaceToolsFor(fullAccessGrant);
  assert.throws(() => defaultTools.readFile.inputSchema.parse({ path: "/tmp/outside.txt" }));
  assert.deepEqual(fullAccessTools.readFile.inputSchema.parse({ path: "/tmp/outside.txt" }), { path: "/tmp/outside.txt" });
  assert.throws(() => fullAccessTools.runCommand.inputSchema.parse({ path: "/tmp/outside", command: "pwd" }));

  const instructions = nativeWorkspaceInstructions(fullAccessGrant);
  assert.match(instructions, /Full access/i);
  assert.match(instructions, /without review, with internet access/i);
});
