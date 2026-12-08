import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const [guide, shell, workspace, primaryPaneEvents] = await Promise.all([
  readFile(new URL("../src/components/chat/composer-shortcut-guide.tsx", import.meta.url), "utf8"),
  readFile(new URL("../src/components/chat/composer-input-shell.tsx", import.meta.url), "utf8"),
  readFile(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8"),
  readFile(new URL("../src/hooks/use-primary-workspace-pane-events.ts", import.meta.url), "utf8"),
]);

assert.doesNotMatch(shell, /composer-shortcuts/, "permanent composer shortcut chrome must stay removed");
assert.match(shell, /<ComposerShortcutGuide\b[^>]*\bonOpenCommandDeck=\{onOpenCommandDeck\}/, "composer must expose the contextual guide");
assert.match(shell, /<ComposerShortcutGuide\b[^>]*\bcodeWorkspaceEnabled=\{codeWorkspaceEnabled\}/, "the guide must receive the workspace capability");
assert.match(shell, /aria-label="Attach context"/, "attachment launcher must have an explicit accessible name");
assert.match(shell, /aria-label="Open Prompt Reactor"/, "Prompt Reactor launcher must have an explicit accessible name");
assert.match(shell, /aria-label=\{`Agent access: \$\{activeAccessMode\.label\}`\}/, "agent access launcher must expose its active mode");
assert.match(guide, /aria-haspopup="dialog"/, "shortcut trigger must disclose the dialog");
assert.match(guide, /aria-expanded=\{open\}/, "shortcut trigger must expose expanded state");
assert.match(guide, /role="dialog"/, "shortcut guide must use dialog semantics");
assert.match(guide, /event\.key !== "Escape"/, "Escape must dismiss the guide");
assert.match(guide, /openerRef\.current\?\.focus\(\)/, "closing the guide must restore its exact opener");
assert.match(guide, /restoreOnCloseRef\.current = false/, "transitioning to the Command Deck must not steal focus back");
assert.match(guide, /aria-label="Close keyboard shortcuts"/, "guide must have an explicit labeled close control");
assert.match(guide, /Send message/, "guide must explain Enter");
assert.match(guide, /Start a new line/, "guide must explain Shift+Enter");
assert.match(guide, /Open Live Preview/, "guide must explain modifier+Enter");
assert.match(guide, /Open Command Deck/, "guide must expose command discovery");
assert.match(workspace, /usePrimaryWorkspacePaneEvents\(/, "the workspace must compose the stable pane-event boundary");
assert.match(primaryPaneEvents, /openCommandDeck: useStableEvent\(\(\) => refs\.deck\.current\?\.openCommands\(\)\)/, "Command Deck callback must remain referentially stable");
assert.match(workspace, /onOpenCommandDeck: primaryChat\.openCommandDeck/, "primary composer must wire the grouped Command Deck action");

console.log("Composer contextual shortcut guide contract passed.");
