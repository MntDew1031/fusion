import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { cloneBrowserWorkspaceSnapshot, createServerWorkspaceQuery, isTransientServerWorkspaceFailure, parseStoredWorkspacePreference, projectServerWorkspaceLoad, serverWorkspaceRetryDelay } from "../src/hooks/use-workspace-connection-controller.ts";

assert.equal(createServerWorkspaceQuery("mounted", "."), "");
assert.equal(createServerWorkspaceQuery("ssh-example-compute-5", "."), "?connectionId=ssh-example-compute-5");
assert.equal(
  createServerWorkspaceQuery("ssh-example-compute-5", "/home/example/Fusion Project"),
  "?connectionId=ssh-example-compute-5&workspaceRoot=%2Fhome%2Fexample%2FFusion+Project",
);
assert.equal(isTransientServerWorkspaceFailure(503, { code: "network-unreachable" }), true);
assert.equal(isTransientServerWorkspaceFailure(503, { code: "ssh-handshake-failed" }), true);
assert.equal(isTransientServerWorkspaceFailure(500, { code: "ssh-handshake-failed" }), false);
assert.equal(isTransientServerWorkspaceFailure(503, { code: "authentication-failed" }), false);
assert.deepEqual([0, 1, 2, 10].map(serverWorkspaceRetryDelay), [350, 800, 1_600, 1_600]);

assert.equal(parseStoredWorkspacePreference(null), null);
assert.equal(parseStoredWorkspacePreference("not json"), null);
assert.equal(parseStoredWorkspacePreference(JSON.stringify({})), null);
assert.deepEqual(parseStoredWorkspacePreference(JSON.stringify({ mode: "server" })), { mode: "server" });
assert.deepEqual(
  parseStoredWorkspacePreference(JSON.stringify({
    mode: "server",
    label: "example-compute-5",
    connectionId: "ssh-example-compute-5",
    workspaceRoot: ".git/fusion-worktrees/feature-a",
  })),
  {
    mode: "server",
    label: "example-compute-5",
    connectionId: "ssh-example-compute-5",
    workspaceRoot: ".git/fusion-worktrees/feature-a",
  },
);

const browserSnapshot = {
  files: [{ path: "src/app.ts", language: "typescript", content: "export {};", version: 1 }],
  folders: ["src"],
  expandedFolders: ["src"],
  selectedFolder: "src",
  selectedTreeEntry: { kind: "file" as const, path: "src/app.ts" },
  activePath: "src/app.ts",
  openPaths: ["src/app.ts"],
};
const browserClone = cloneBrowserWorkspaceSnapshot(browserSnapshot);
browserSnapshot.files[0].content = "mutated";
browserSnapshot.folders.push("tests");
assert.equal(browserClone.files[0].content, "export {};");
assert.deepEqual(browserClone.folders, ["src"]);

const payload = {
  enabled: true,
  connectionId: "ssh-example-compute-5",
  connectionKind: "ssh" as const,
  workspaceRoot: "/home/example/dev_env",
  label: "example-compute-5 API label",
  mountLabel: "example-compute-5",
  files: [{ path: "src/index.ts", language: "typescript", content: "export const ready = true;", version: 1 }],
  directories: ["src", "src/lib", "src/lib/deep"],
  git: { repository: true, branch: "main" },
};
const result = projectServerWorkspaceLoad(payload, {
  connectionLabel: " example-compute-5 worktree ",
  connectionId: "ssh-old",
  workspaceRoot: ".",
  preferenceLabel: "Preference label",
});
assert.equal(result.workspace.label, "example-compute-5 worktree");
assert.equal(result.workspace.connectionId, "ssh-example-compute-5");
assert.equal(result.workspace.connectionKind, "ssh");
assert.equal(result.workspace.workspaceRoot, "/home/example/dev_env");
assert.equal(result.workspace.gitRepository, true);
assert.equal(result.workspace.gitBranch, "main");
assert.equal(result.activePath, "src/index.ts");
assert.deepEqual(result.folders, ["src", "src/lib", "src/lib/deep"]);
assert.deepEqual(result.expandedFolders, ["src", "src/lib"]);
payload.files[0].content = "changed after projection";
assert.equal(result.files[0].content, "export const ready = true;");

const empty = projectServerWorkspaceLoad({ enabled: true, directories: ["workspace"] }, {
  connectionId: "mounted",
  workspaceRoot: ".",
  preferenceLabel: "Mounted workspace",
});
assert.equal(empty.activePath, "");
assert.equal(empty.workspace.connectionKind, "mounted");
assert.equal(empty.workspace.label, "Mounted workspace");
assert.throws(
  () => projectServerWorkspaceLoad({ enabled: false, error: "offline" }, { workspaceRoot: "." }),
  /offline/,
);

const workspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const coreRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-core-runtime.ts", import.meta.url), "utf8");
const actionRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-action-runtime.ts", import.meta.url), "utf8");
const foundationSource = readFileSync(new URL("../src/hooks/use-workspace-foundation-controller.ts", import.meta.url), "utf8");
const sourceActionsSource = readFileSync(new URL("../src/hooks/use-workspace-source-actions.ts", import.meta.url), "utf8");
const shellActionsSource = readFileSync(new URL("../src/hooks/use-workspace-shell-actions.ts", import.meta.url), "utf8");
assert.match(workspaceSource, /useWorkspaceCoreRuntime\(\{ identity, resourceId, codeWorkspaceEnabled \}\)/);
assert.match(coreRuntimeSource, /useWorkspaceFoundationController\(resourceId, codeWorkspaceEnabled\)/);
assert.match(foundationSource, /useWorkspaceConnectionController\(\{/);
assert.match(workspaceSource, /useWorkspaceActionRuntime\(coreRuntime\)/);
assert.match(actionRuntimeSource, /useWorkspaceSourceActions\(\{/);
assert.match(actionRuntimeSource, /useWorkspaceShellActions\(\{/);
assert.doesNotMatch(workspaceSource, /const \[workspacePreference, setWorkspacePreference\] = useState/);
assert.doesNotMatch(workspaceSource, /const \[serverWorkspace, setServerWorkspace\] = useState/);
assert.doesNotMatch(workspaceSource, /browserWorkspaceRef/);
assert.doesNotMatch(workspaceSource, /workspacePreferenceSchema\.safeParse/);
assert.doesNotMatch(workspaceSource, /new URLSearchParams\(\)/);
assert.doesNotMatch(workspaceSource, /const saveWorkspace =/);
assert.doesNotMatch(workspaceSource, /const openManagedWorktree =/);
assert.doesNotMatch(workspaceSource, /const changeInterfaceDensity =/);
assert.doesNotMatch(workspaceSource, /const loadServerWorkspaceSnapshot =/);
assert.doesNotMatch(workspaceSource, /\/api\/source-control\/push/);
assert.match(sourceActionsSource, /captureBrowserWorkspace\(\{/);
assert.match(sourceActionsSource, /managedWorktreeRoot\(name\)/);
assert.match(sourceActionsSource, /memoryWorkspaceKey\(/);
assert.match(sourceActionsSource, /reviewToken: review\.reviewToken/);
assert.match(shellActionsSource, /fusion-interface-density/);
assert.match(shellActionsSource, /fusion-editor-side/);
assert.match(shellActionsSource, /synchronizeClientWorkspace\(result\.files, result\.activePath, null\)/);

console.log("Fusion workspace connection query, snapshot isolation, and server projection regression passed.");
