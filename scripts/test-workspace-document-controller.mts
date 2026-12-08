import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectDocumentClose } from "../src/hooks/use-workspace-document-controller.ts";

assert.deepEqual(projectDocumentClose(["a.ts", "b.ts", "c.ts"], "b.ts", "b.ts"), {
  openPaths: ["a.ts", "c.ts"],
  activePath: "c.ts",
});
assert.deepEqual(projectDocumentClose(["a.ts", "b.ts"], "a.ts", "b.ts"), {
  openPaths: ["a.ts"],
  activePath: "a.ts",
});
assert.deepEqual(projectDocumentClose(["a.ts"], "a.ts", "a.ts"), {
  openPaths: [],
  activePath: "",
});
assert.deepEqual(projectDocumentClose(["a.ts"], "a.ts", "missing.ts"), {
  openPaths: ["a.ts"],
  activePath: "a.ts",
});

const workspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const coreRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-core-runtime.ts", import.meta.url), "utf8");
const actionRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-action-runtime.ts", import.meta.url), "utf8");
const foundationSource = readFileSync(new URL("../src/hooks/use-workspace-foundation-controller.ts", import.meta.url), "utf8");
const editorActionsSource = readFileSync(new URL("../src/hooks/use-workspace-editor-command-actions.ts", import.meta.url), "utf8");
assert.match(workspaceSource, /useWorkspaceCoreRuntime\(\{ identity, resourceId, codeWorkspaceEnabled \}\)/);
assert.match(coreRuntimeSource, /useWorkspaceFoundationController\(resourceId, codeWorkspaceEnabled\)/);
assert.match(foundationSource, /useWorkspaceDocumentController\(DEFAULT_WORKSPACE_FILES\)/);
assert.doesNotMatch(workspaceSource, /const \[openPaths, setOpenPaths\] = useState/);
assert.match(workspaceSource, /useWorkspaceActionRuntime\(coreRuntime\)/);
assert.match(actionRuntimeSource, /useWorkspaceEditorCommandActions\(\{/);
assert.doesNotMatch(workspaceSource, /const formatActiveDocument =/);
assert.doesNotMatch(workspaceSource, /editor\.executeEdits\("fusion\.format"/);
assert.match(editorActionsSource, /await options\.writeServerFile\(file, true\)/);
assert.match(editorActionsSource, /editor\.executeEdits\("fusion\.format"/);
assert.match(editorActionsSource, /options\.openFile\(result\.path\)/);

console.log("Fusion workspace document tab, editor command, and ownership regression passed.");
