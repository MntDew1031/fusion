import assert from "node:assert/strict";
import {
  createRenderCommitDiagnostics,
  recordRenderCommit,
} from "../src/lib/render-commit-diagnostics";

const initial = createRenderCommitDiagnostics(10);
assert.equal(initial.totalCommits, 0);
assert.deepEqual(initial.surfaces, {});

const editorCommit = recordRenderCommit(initial, "primary-editor", 20);
assert.equal(editorCommit.totalCommits, 1);
assert.deepEqual(editorCommit.surfaces["primary-editor"], {
  commits: 1,
  lastCommittedAt: 20,
});
assert.equal(initial.totalCommits, 0, "recording must not mutate the previous diagnostic snapshot");

const chatCommit = recordRenderCommit(editorCommit, "primary-chat", 24);
const headerCommit = recordRenderCommit(chatCommit, "primary-ide-header", 26);
const terminalCommit = recordRenderCommit(headerCommit, "primary-ide-terminal", 28);
const explorerCommit = recordRenderCommit(terminalCommit, "primary-ide-explorer", 29);
const sourceControlCommit = recordRenderCommit(explorerCommit, "primary-ide-source-control", 30);
const secondEditorCommit = recordRenderCommit(sourceControlCommit, "primary-editor", 31);
assert.equal(secondEditorCommit.totalCommits, 7);
assert.deepEqual(secondEditorCommit.surfaces["primary-editor"], {
  commits: 2,
  lastCommittedAt: 31,
});
assert.deepEqual(secondEditorCommit.surfaces["primary-chat"], {
  commits: 1,
  lastCommittedAt: 24,
});
assert.deepEqual(secondEditorCommit.surfaces["primary-ide-header"], {
  commits: 1,
  lastCommittedAt: 26,
});
assert.deepEqual(secondEditorCommit.surfaces["primary-ide-terminal"], {
  commits: 1,
  lastCommittedAt: 28,
});
assert.deepEqual(secondEditorCommit.surfaces["primary-ide-explorer"], {
  commits: 1,
  lastCommittedAt: 29,
});
assert.deepEqual(secondEditorCommit.surfaces["primary-ide-source-control"], {
  commits: 1,
  lastCommittedAt: 30,
});

console.log("Fusion render commit diagnostics contract passed.");
