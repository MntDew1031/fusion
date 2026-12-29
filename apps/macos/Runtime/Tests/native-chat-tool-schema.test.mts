import assert from "node:assert/strict";
import { test } from "node:test";
import { toStandardSchema } from "@mastra/core/schema";
import { nativeBrowserTools } from "../../../../src/mastra/tools/native-browser-tools";
import { nativeCreateFileProposalTool, nativeFileProposalTool } from "../../../../src/mastra/tools/native-file-proposal-tool";
import { nativeMemoryTools } from "../../../../src/mastra/tools/native-memory-tools";
import { NATIVE_WORKSPACE_TOOL_NAMES, nativeWorkspaceSchema } from "../../../../src/mastra/tools/native-workspace-tool-schema";
import { nativeWorkspaceToolsFor } from "../../../../src/mastra/tools/native-workspace-tools";
import { nativeExtensionsSchema, nativeExtensionTools } from "../native-extensions";

const grantId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const workspace = nativeWorkspaceSchema.parse({ version: 1, grantId, tools: [...NATIVE_WORKSPACE_TOOL_NAMES] });
const fullAccess = nativeWorkspaceSchema.parse({ ...workspace, allowsOutsidePaths: true });
const outsideEdit = nativeWorkspaceSchema.parse({ ...workspace, allowsOutsideEdits: true });
const localWorker = nativeWorkspaceSchema.parse({ ...workspace, version: 2, declaredCommandIds: [grantId] });
const extensions = nativeExtensionsSchema.parse({ version: 1, grantId, skills: [],
  loadable: [{ id: grantId, name: "sample-skill", description: "A sample skill" }],
  tools: [{ serverId: grantId, serverName: "sample", toolName: "list", description: "List sample items",
    inputSchema: { type: "object", properties: {} } }],
});

const models = {
  browser: nativeBrowserTools,
  memory: nativeMemoryTools,
  files: { replace: nativeFileProposalTool, create: nativeCreateFileProposalTool },
  workspace: nativeWorkspaceToolsFor(workspace),
  fullAccess: nativeWorkspaceToolsFor(fullAccess),
  outsideEdit: nativeWorkspaceToolsFor(outsideEdit),
  localWorker: nativeWorkspaceToolsFor(localWorker),
  initialRange: nativeWorkspaceToolsFor(localWorker, "initial"),
  boundedRange: nativeWorkspaceToolsFor(localWorker, "bounded"),
  extensions: nativeExtensionTools(extensions, async () => { throw new Error("Unexpected extension call"); }),
};

for (const [group, tools] of Object.entries(models)) {
  test(`${group} chat tools advertise top-level object properties`, () => {
    assert(Object.keys(tools).length > 0);
    const invalid = [];
    for (const [name, tool] of Object.entries(tools)) {
      const schema = toStandardSchema(tool.inputSchema!)["~standard"].jsonSchema.input({ target: "draft-07" });
      if (schema.type !== "object" || !schema.properties || typeof schema.properties !== "object"
          || Object.hasOwn(schema, "anyOf") || Object.hasOwn(schema, "oneOf")) {
        invalid.push({ name, keys: Object.keys(schema).sort() });
      }
    }
    assert.deepEqual(invalid, []);
  });
}
