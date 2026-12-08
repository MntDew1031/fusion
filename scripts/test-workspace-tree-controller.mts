import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectWorkspaceTree } from "../src/hooks/use-workspace-tree-controller.ts";

const files = [
  { path: "src/app/page.tsx", language: "typescript", content: "export default function Page() {}", version: 1 },
  { path: "src/lib/theme.ts", language: "typescript", content: "export const theme = {};", version: 1 },
  { path: "README.md", language: "markdown", content: "# Fusion", version: 1 },
];

const collapsed = projectWorkspaceTree(files, ["src", "notes"], [], "");
assert.deepEqual(collapsed.availableWorkspaceFolders, ["notes", "src", "src/app", "src/lib"]);
assert.ok(collapsed.explorerRows.some((row) => row.kind === "directory" && row.path === "src"));
assert.ok(!collapsed.explorerRows.some((row) => row.kind === "file" && row.path === "src/app/page.tsx"), "collapsed folders must not project hidden descendants");

const expanded = projectWorkspaceTree(files, ["src"], ["src", "src/app", "src/lib"], "");
assert.ok(expanded.explorerRows.some((row) => row.kind === "file" && row.path === "src/app/page.tsx"));
assert.ok(expanded.explorerRows.some((row) => row.kind === "file" && row.path === "src/lib/theme.ts"));

const search = projectWorkspaceTree(files, ["src"], [], "THEME");
assert.deepEqual(search.contextExplorerRows.map((row) => row.path), ["src/lib/theme.ts"]);
assert.ok(search.contextExplorerRows.every((row) => row.depth === 0), "search results should be flat and directly actionable");

const oversizedFiles = Array.from({ length: 120 }, (_, index) => ({
  path: `src/generated/item-${index}.ts`,
  language: "typescript",
  content: "",
  version: 1,
}));
assert.equal(projectWorkspaceTree(oversizedFiles, ["src"], [], "item").contextExplorerRows.length, 80, "context search must remain bounded");

console.log("Fusion workspace tree state and bounded context projection regression passed.");
