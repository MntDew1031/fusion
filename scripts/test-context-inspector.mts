import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { buildContextContributions, contextContributionTotals, utf8ByteLength } from "../src/lib/context-contributions.ts";

assert.equal(utf8ByteLength("A💜"), 5, "context accounting must use UTF-8 bytes, not JavaScript code units");

const contributions = buildContextContributions([
  {
    id: "conversation",
    label: "Conversation history",
    detail: "1 message",
    kind: "conversation",
    text: "12345678",
  },
  {
    id: "included-file",
    label: "src/app.ts",
    detail: "Workspace file",
    kind: "workspace-file",
    byteCount: 9,
    action: "exclude",
  },
  {
    id: "excluded-file",
    label: "src/large.ts",
    detail: "Workspace file",
    kind: "workspace-file",
    byteCount: 4_000,
    included: false,
    action: "restore",
  },
]);

assert.deepEqual(
  contributions.map(({ sourceBytes, contributedBytes, estimatedTokens, included, action }) => ({
    sourceBytes,
    contributedBytes,
    estimatedTokens,
    included,
    action,
  })),
  [
    { sourceBytes: 8, contributedBytes: 8, estimatedTokens: 2, included: true, action: null },
    { sourceBytes: 9, contributedBytes: 9, estimatedTokens: 3, included: true, action: "exclude" },
    { sourceBytes: 4_000, contributedBytes: 0, estimatedTokens: 0, included: false, action: "restore" },
  ],
  "excluded files must remain inspectable while contributing zero prompt bytes",
);
assert.deepEqual(contextContributionTotals(contributions, 10), {
  contributedBytes: 17,
  estimatedTokens: 5,
  contextWindowTokens: 10,
  percent: 50,
});

const inspectorSource = await readFile("src/components/chat/context-overflow-inspector.tsx", "utf8");
const controlsSource = await readFile("src/components/chat/composer-controls.tsx", "utf8");
const workspaceSource = await readFile("src/components/ide-workspace.tsx", "utf8");
const chatRuntimeSource = await readFile("src/hooks/use-workspace-chat-runtime.ts", "utf8");
const controllerSource = await readFile("src/hooks/use-context-inspector-controller.ts", "utf8");

assert.match(controlsSource, /aria-haspopup="dialog"/);
assert.match(controlsSource, /Inspect prompt context contributions/);
assert.match(inspectorSource, /role="dialog"/);
assert.match(inspectorSource, /aria-modal="true"/);
assert.match(inspectorSource, /event\.key === "Escape"/);
assert.match(inspectorSource, /Removing a file here never deletes it from the workspace/);
assert.match(controllerSource, /files: includedFiles/);
assert.match(controllerSource, /setExcludedPaths/);
assert.match(controllerSource, /removeAttachment\(contribution\.targetId\)/);
assert.match(chatRuntimeSource, /getScopedSnapshot: getPrimaryEditorState/);
assert.doesNotMatch(workspaceSource, /usePromptContextScope\(/, "prompt-context scope ownership must not return to the workspace coordinator");

console.log("context inspector regression passed: exact bytes, estimated tokens, keyboard dialog, and non-destructive removal controls");
