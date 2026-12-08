import assert from "node:assert/strict";
const {
  DEFAULT_WORKSPACE_LAYOUT,
  applyWorkspaceLayoutPreset,
  moveWorkspacePane,
  moveWorkspacePaneTo,
  parseWorkspaceLayout,
  resizeWorkspaceBoundary,
  setWorkspacePaneOpen,
  visibleWorkspacePanes,
  workspacePanePresentation,
  withoutCodeWorkspacePanes,
} = await import("../src/lib/workspace-layout");

const pair = applyWorkspaceLayoutPreset(DEFAULT_WORKSPACE_LAYOUT, ["ide", "chat"]);
assert.deepEqual(visibleWorkspacePanes(pair), ["ide", "chat"]);
assert.equal(Math.round(pair.sizes.ide + pair.sizes.chat), 100);

const browserOnly = applyWorkspaceLayoutPreset(DEFAULT_WORKSPACE_LAYOUT, ["browser"]);
assert.deepEqual(visibleWorkspacePanes(browserOnly), ["browser"]);
assert.equal(Math.round(browserOnly.sizes.browser), 100);

const browserAndEditor = applyWorkspaceLayoutPreset(DEFAULT_WORKSPACE_LAYOUT, ["ide", "browser"]);
assert.deepEqual(visibleWorkspacePanes(browserAndEditor), ["ide", "browser"]);
assert.equal(Math.round(browserAndEditor.sizes.ide + browserAndEditor.sizes.browser), 100);

const three = setWorkspacePaneOpen(pair, "browser", true);
assert.deepEqual(visibleWorkspacePanes(three), ["ide", "chat", "browser"]);
assert.equal(Math.round(three.sizes.ide + three.sizes.chat + three.sizes.browser), 100);

const resized = resizeWorkspaceBoundary(three, 0, 45);
assert.equal(Math.round(resized.sizes.ide), 45);
assert.ok(resized.sizes.chat >= 18);

const presentation = workspacePanePresentation(resized);
assert.deepEqual(presentation.panes.map(({ kind }) => kind), ["ide", "chat", "browser"]);
assert.equal(Math.round(presentation.panes.reduce((sum, pane) => sum + pane.size, 0)), 100);
assert.equal(presentation.boundaries.length, 2);
assert.equal(Math.round(presentation.boundaries[0].percent), 45);
assert.equal(presentation.boundaries[0].left, "ide");
assert.equal(presentation.boundaries[0].right, "chat");

const moved = moveWorkspacePane(three, "browser", -1);
assert.deepEqual(moved.order, ["ide", "browser", "chat", "ide-secondary", "chat-secondary"]);

const dragged = moveWorkspacePaneTo(three, "browser", "ide");
assert.deepEqual(dragged.order, ["browser", "ide", "chat", "ide-secondary", "chat-secondary"]);

const parallelChats = applyWorkspaceLayoutPreset(three, ["chat", "chat-secondary"]);
assert.deepEqual(visibleWorkspacePanes(parallelChats), ["chat", "chat-secondary"]);
assert.equal(Math.round(parallelChats.sizes.chat), 50);
assert.equal(Math.round(parallelChats.sizes["chat-secondary"]), 50);

const dualEditors = applyWorkspaceLayoutPreset(three, ["ide", "ide-secondary"]);
assert.deepEqual(visibleWorkspacePanes(dualEditors), ["ide", "ide-secondary"]);
assert.equal(Math.round(dualEditors.sizes.ide + dualEditors.sizes["ide-secondary"]), 100);
assert.deepEqual(visibleWorkspacePanes(withoutCodeWorkspacePanes(dualEditors)), ["chat"]);
assert.deepEqual(visibleWorkspacePanes(withoutCodeWorkspacePanes(three)), ["chat", "browser"]);
assert.equal(withoutCodeWorkspacePanes(browserOnly), browserOnly);
assert.deepEqual(visibleWorkspacePanes(dualEditors), ["ide", "ide-secondary"], "companion projection preserves the original layout");

const everything = applyWorkspaceLayoutPreset(three, ["ide", "chat", "browser", "ide-secondary", "chat-secondary"]);
assert.deepEqual(visibleWorkspacePanes(everything), ["ide", "chat", "browser", "ide-secondary", "chat-secondary"]);
assert.equal(Math.round(Object.values(everything.sizes).reduce((sum, value) => sum + value, 0)), 100);

const cannotCloseLast = setWorkspacePaneOpen(applyWorkspaceLayoutPreset(DEFAULT_WORKSPACE_LAYOUT, ["browser"]), "browser", false);
assert.deepEqual(visibleWorkspacePanes(cannotCloseLast), ["chat"]);

const restored = parseWorkspaceLayout(JSON.parse(JSON.stringify(resized)));
assert.deepEqual(restored.order, resized.order);
assert.equal(Math.round(Object.values(restored.sizes).reduce((sum, value) => sum + value, 0)), 100);

console.log("workspace layout tests passed");
