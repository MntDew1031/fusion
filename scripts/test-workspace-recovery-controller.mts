import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { PORTABLE_WORKSPACE_SCHEMA, WORKSPACE_CHECKPOINT_LIMIT, checkpointBelongsToWorkspace, createPortableWorkspaceBundle, createWorkspaceCheckpoint, parsePortableWorkspaceBundle, parseWorkspaceCheckpoints, projectServerCheckpointRestore, projectWorkspaceRestore, retainWorkspaceCheckpoints } from "../src/hooks/use-workspace-recovery-controller.ts";

const files = [
  { path: "src/app.ts", language: "typescript", content: "export const app = true;", version: 1 },
  { path: "README.md", language: "markdown", content: "# Fusion", version: 2 },
];

const checkpoint = createWorkspaceCheckpoint({
  id: "checkpoint-1",
  label: "Before change",
  createdAt: 100,
  source: "manual",
  files,
  folders: ["src", "src/components"],
  activePath: "src/app.ts",
  workspaceKey: "server-ssh-example",
});
files[0].content = "mutated after capture";
assert.equal(checkpoint.files[0].content, "export const app = true;");
assert.equal(checkpoint.workspaceKey, "server-ssh-example");
assert.equal(checkpointBelongsToWorkspace(checkpoint, "server-ssh-example", "server"), true);
assert.equal(checkpointBelongsToWorkspace(checkpoint, "server-other", "server"), false);
assert.equal(checkpointBelongsToWorkspace({ ...checkpoint, workspaceKey: undefined }, "browser-browser", "browser"), true);
assert.equal(checkpointBelongsToWorkspace({ ...checkpoint, workspaceKey: undefined }, "server-mounted", "server"), false);
assert.deepEqual(projectServerCheckpointRestore(checkpoint, [checkpoint.files[0]]), [
  { path: "src/app.ts", language: "typescript", content: "export const app = true;", mode: "overwrite", explanation: "Restored from checkpoint Before change." },
  { path: "README.md", language: "markdown", content: "# Fusion", mode: "create", explanation: "Restored from checkpoint Before change." },
]);

const retained = retainWorkspaceCheckpoints(Array.from({ length: 15 }, (_, index) => ({
  ...checkpoint,
  id: `checkpoint-${index}`,
})));
assert.equal(retained.length, WORKSPACE_CHECKPOINT_LIMIT);
assert.equal(retained[0].id, "checkpoint-0");
assert.equal(retained.at(-1)?.id, "checkpoint-11");

const parsed = parseWorkspaceCheckpoints(JSON.stringify([
  checkpoint,
  { ...checkpoint, id: "invalid-source", source: "remote" },
  { ...checkpoint, id: "invalid-workspace", workspaceKey: "not/a/key" },
]));
assert.deepEqual(parsed?.map((entry) => entry.id), ["checkpoint-1"]);
assert.deepEqual(parseWorkspaceCheckpoints(null), []);
assert.equal(parseWorkspaceCheckpoints("not-json"), null);
assert.equal(parseWorkspaceCheckpoints(JSON.stringify({ checkpoint })), null);

assert.deepEqual(projectWorkspaceRestore(checkpoint), {
  files: checkpoint.files,
  folders: ["src", "src/components"],
  expandedFolders: ["src", "src/components"],
  activePath: "src/app.ts",
  openPaths: ["src/app.ts"],
  selectedFolder: "src",
});

const fallback = projectWorkspaceRestore({
  files: checkpoint.files,
  activePath: "missing.ts",
});
assert.equal(fallback?.activePath, "src/app.ts");
assert.deepEqual(fallback?.folders, ["src"]);
assert.equal(projectWorkspaceRestore({ files: [], activePath: "" }), null);

const bundle = createPortableWorkspaceBundle({
  branch: "feature/recovery",
  activePath: "src/app.ts",
  folders: ["src"],
  files: checkpoint.files,
  exportedAt: "2026-08-18T12:00:00.000Z",
});
assert.equal(bundle.schema, PORTABLE_WORKSPACE_SCHEMA);
assert.equal(bundle.exportedAt, "2026-08-18T12:00:00.000Z");
assert.deepEqual(parsePortableWorkspaceBundle({ ...bundle, branch: "  main  " }), {
  files: checkpoint.files,
  folders: ["src"],
  expandedFolders: ["src"],
  activePath: "src/app.ts",
  openPaths: ["src/app.ts"],
  selectedFolder: "src",
  branch: "main",
});
assert.throws(() => parsePortableWorkspaceBundle({ ...bundle, schema: "fusion.workspace.v0" }), /not a Fusion workspace bundle/);
assert.throws(() => parsePortableWorkspaceBundle({ ...bundle, files: [] }), /invalid or unsupported files/);

const workspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const coreRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-core-runtime.ts", import.meta.url), "utf8");
const actionRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-action-runtime.ts", import.meta.url), "utf8");
const recoveryActionsSource = readFileSync(new URL("../src/hooks/use-workspace-recovery-actions.ts", import.meta.url), "utf8");
assert.match(workspaceSource, /useWorkspaceCoreRuntime\(\{ identity, resourceId, codeWorkspaceEnabled \}\)/);
assert.match(coreRuntimeSource, /useWorkspaceRecoveryController\(\{/);
assert.match(workspaceSource, /useWorkspaceActionRuntime\(coreRuntime\)/);
assert.match(actionRuntimeSource, /useWorkspaceRecoveryActions\(\{/);
assert.doesNotMatch(workspaceSource, /const \[checkpoints, setCheckpoints\] = useState/);
assert.doesNotMatch(workspaceSource, /schema: "fusion\.workspace\.v1"/);
assert.doesNotMatch(workspaceSource, /const restoreCheckpoint =/);
assert.doesNotMatch(workspaceSource, /const importWorkspaceBundle =/);
assert.match(recoveryActionsSource, /projectWorkspaceRestore\(checkpoint\)/);
assert.match(recoveryActionsSource, /writeServerFileBundle\(projectServerCheckpointRestore\(checkpoint, files\)\)/);
assert.match(recoveryActionsSource, /Files created later were preserved/);
assert.match(recoveryActionsSource, /parsePortableWorkspaceBundle\(raw\)/);
assert.match(recoveryActionsSource, /ownedStorageKey\("fusion-files"\)/);
assert.match(recoveryActionsSource, /persistWorkspacePreference\(\{ mode: "browser" \}\)/);

console.log("Fusion workspace recovery, checkpoint retention, and portability regression passed.");
