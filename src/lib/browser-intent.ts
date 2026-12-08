const BROWSER_CONTEXT_TERMS = /\b(browser|page|website|web\s*site|tab|url|screen|visible|see|browse|search the web|look up)\b/i;
const BROWSER_ACTION_TERMS = /\b(click|press|type|enter|fill|select|submit|open|close|navigate|go\s+to|visit|search(?:\s+the\s+web)?\s+for|look\s+up|scroll|back|forward|reload|refresh|hover|drag|wait)\b/i;
const BROWSER_READ_TERMS = /\b(what|which|where|who|why|how|describe|summari[sz]e|explain|read|inspect|show|visible|see|current|title|url|page)\b/i;

export type BrowserPromptIntent = "none" | "read" | "act";

export type BrowserRunPolicy = {
  intent: BrowserPromptIntent;
  exposeBrowserTools: boolean;
  toolChoice: "none" | "required" | undefined;
  activeTools: string[] | undefined;
};

/**
 * Classifies only explicit browser requests. File-system uses of words such as
 * "open" are ignored unless the turn also names a browser/page/web concept.
 * This boundary lets compact models receive deterministic execution policy
 * without forcing browser tools into ordinary coding turns.
 */
export function browserPromptIntent(prompt: string): BrowserPromptIntent {
  if (!BROWSER_CONTEXT_TERMS.test(prompt)) return "none";
  if (BROWSER_ACTION_TERMS.test(prompt)) return "act";
  if (BROWSER_READ_TERMS.test(prompt)) return "read";
  return "read";
}

/**
 * Read-only page context is relatively expensive and can crowd a local
 * model's smaller context window. Attach it only when the current user turn
 * actually refers to browsing or the visible page.
 */
export function browserPromptNeedsPageContext(prompt: string) {
  return /^\s*(?:please\s+)?(?:summari[sz]e|read|describe|inspect|explain)\s+(?:the\s+)?(?:current|visible|shared)\s+(?:browser page|browser tab|page in (?:the|my) browser)\b/i.test(prompt)
    || /^\s*(?:what page is visible in (?:the|my) browser|can you see what this website says)\s*[?.!]*\s*$/i.test(prompt);
}

export function browserRunPolicy(options: {
  prompt: string;
  strictToolProtocol: boolean;
  browserReady: boolean;
  pageContextAvailable: boolean;
  browserToolNames: readonly string[];
}): BrowserRunPolicy {
  const intent = browserPromptIntent(options.prompt);
  if (!options.browserReady || intent === "none") {
    return { intent, exposeBrowserTools: false, toolChoice: undefined, activeTools: undefined };
  }

  // Local and gateway-backed OpenAI-compatible servers can serialize a requested tool
  // as XML/JSON text. A read-only page question already has a fresh server-side
  // snapshot, so disable tools for that turn and make the model answer from the
  // supplied evidence instead of asking it to reproduce a tool protocol.
  if (intent === "read" && options.strictToolProtocol && options.pageContextAvailable) {
    return { intent, exposeBrowserTools: false, toolChoice: "none", activeTools: undefined };
  }

  // For an explicit browser action, constrain an unreliable tool protocol to the attached
  // browser toolset and require a native tool event. Mastra then rejects a text
  // imitation as ordinary text rather than presenting it as a completed action.
  if (intent === "act" && options.strictToolProtocol && options.browserToolNames.length > 0) {
    return {
      intent,
      exposeBrowserTools: true,
      toolChoice: "required",
      activeTools: [...options.browserToolNames],
    };
  }

  return { intent, exposeBrowserTools: true, toolChoice: undefined, activeTools: undefined };
}
