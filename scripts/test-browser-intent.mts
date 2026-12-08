import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { browserPromptIntent, browserPromptNeedsPageContext, browserRunPolicy } from "../src/lib/browser-intent.ts";

assert.equal(browserPromptNeedsPageContext("What page is visible in the browser?"), true);
assert.equal(browserPromptNeedsPageContext("Search the web for the current Mastra docs"), false);
assert.equal(browserPromptNeedsPageContext("Can you see what this website says?"), true);
assert.equal(browserPromptNeedsPageContext("Refactor the active TypeScript file"), false);
assert.equal(browserPromptNeedsPageContext("Add a database migration"), false);
assert.equal(browserPromptNeedsPageContext("Can you see why the settings page test failed?"), false);
assert.equal(browserPromptNeedsPageContext("Summarize the current browser page."), true);
assert.equal(browserPromptIntent("What page is visible in the browser?"), "read");
assert.equal(browserPromptIntent("Click the Sign in button in the browser"), "act");
assert.equal(browserPromptIntent("Open src/app.tsx and fix the type"), "none");

assert.deepEqual(browserRunPolicy({
  prompt: "What page is visible in the browser?",
  strictToolProtocol: true,
  browserReady: true,
  pageContextAvailable: true,
  browserToolNames: ["mcp_browser_browser_snapshot"],
}), {
  intent: "read",
  exposeBrowserTools: false,
  toolChoice: "none",
  activeTools: undefined,
});

assert.deepEqual(browserRunPolicy({
  prompt: "Click the first search result in the browser",
  strictToolProtocol: true,
  browserReady: true,
  pageContextAvailable: true,
  browserToolNames: ["mcp_browser_browser_click", "mcp_browser_browser_snapshot"],
}), {
  intent: "act",
  exposeBrowserTools: true,
  toolChoice: "required",
  activeTools: ["mcp_browser_browser_click", "mcp_browser_browser_snapshot"],
});

assert.deepEqual(browserRunPolicy({
  prompt: "What page is visible in the browser?",
  strictToolProtocol: false,
  browserReady: true,
  pageContextAvailable: true,
  browserToolNames: ["mcp_browser_browser_snapshot"],
}), {
  intent: "read",
  exposeBrowserTools: true,
  toolChoice: undefined,
  activeTools: undefined,
});

console.log("Fusion browser-context intent regression passed.");
