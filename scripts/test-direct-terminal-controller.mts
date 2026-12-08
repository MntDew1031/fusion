import assert from "node:assert/strict";
import {
  directTerminalDimensions,
  nextDirectTerminalHistoryIndex,
  resolveDirectTerminalExecution,
} from "../src/lib/direct-terminal-controller";

assert.deepEqual(directTerminalDimensions(720, 340), { cols: 100, rows: 20 });
assert.deepEqual(directTerminalDimensions(10, 10), { cols: 40, rows: 8 });
assert.deepEqual(directTerminalDimensions(10_000, 10_000), { cols: 240, rows: 100 });

assert.deepEqual(resolveDirectTerminalExecution(" npm test ", "src"), {
  command: "npm test",
  requestedCwd: "src",
  changesDirectory: false,
});
assert.deepEqual(resolveDirectTerminalExecution("cd ../tests", "src/components"), {
  command: "pwd",
  requestedCwd: "src/tests",
  changesDirectory: true,
});
assert.deepEqual(resolveDirectTerminalExecution("cd /", "src/components"), {
  command: "pwd",
  requestedCwd: ".",
  changesDirectory: true,
});
assert.deepEqual(resolveDirectTerminalExecution("cd 'folder name'", "."), {
  command: "pwd",
  requestedCwd: "folder name",
  changesDirectory: true,
});

assert.equal(nextDirectTerminalHistoryIndex("ArrowUp", -1, 3), 0);
assert.equal(nextDirectTerminalHistoryIndex("ArrowUp", 2, 3), 2);
assert.equal(nextDirectTerminalHistoryIndex("ArrowDown", 0, 3), -1);
assert.equal(nextDirectTerminalHistoryIndex("ArrowDown", -1, 0), -1);

console.log("Fusion direct terminal controller regression passed.");
