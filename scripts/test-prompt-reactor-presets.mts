import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { WORKSPACE_PROMPT_RECIPES } from "../src/components/workspace/ide-workspace-defaults.ts";

const reactor = await readFile(new URL("../src/components/vibe-tools.tsx", import.meta.url), "utf8");
const shell = await readFile(new URL("../src/components/chat/composer-input-shell.tsx", import.meta.url), "utf8");

assert.equal(WORKSPACE_PROMPT_RECIPES.length, 8, "Prompt Reactor must offer a bounded task set");
assert.deepEqual(
  new Set(WORKSPACE_PROMPT_RECIPES.map((recipe) => recipe.task)),
  new Set(["build", "debug", "review", "plan", "mobile", "release"]),
  "presets must cover the core engineering task intents",
);
assert.ok(WORKSPACE_PROMPT_RECIPES.every((recipe) => recipe.prompt.length > 120), "every preset must load an actionable brief");
assert.match(reactor, /role="radiogroup" aria-label="Prompt task"/, "task selection must be keyboard-discoverable");
assert.match(reactor, /role="radio" aria-checked=\{activeTask === task\.id\}/, "active task must use single-select semantics");
assert.match(reactor, /event\.key === "Escape"/, "Escape must close Prompt Reactor");
assert.match(reactor, /Recipes fill the composer without sending/, "preset selection must preserve user control");
assert.doesNotMatch(shell, /prompt-task-filter/, "task presets must not add permanent composer chrome");

console.log("Prompt Reactor task-aware preset contract passed.");
