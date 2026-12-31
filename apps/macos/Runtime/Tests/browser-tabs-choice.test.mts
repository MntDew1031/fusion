import assert from "node:assert/strict";
import http from "node:http";
import test from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine.ts";
import { nativeBrowserInstructions } from "../../../../src/mastra/agents/native-local-chat-agent.ts";
import {
  validateNativeBrowserCall,
  validateNativeBrowserResult,
  type NativeBrowser,
  type NativeBrowserCall,
} from "../../../../src/mastra/tools/native-browser-tool-schema.ts";

const GRANT_ID = "11111111-1111-4111-8111-111111111111";
const TAB_A = "22222222-2222-4222-8222-222222222222";
const TAB_B = "33333333-3333-4333-8333-333333333333";
const DOC_A = "44444444-4444-4444-8444-444444444444";
const DOC_B = "55555555-5555-4555-8555-555555555555";
const CALL_1 = "66666666-6666-4666-8666-666666666666";

function tabScopedGrant(origin: string): NativeBrowser {
  return {
    version: 1,
    grantId: GRANT_ID,
    origin,
    tabScoped: true,
    tools: ["browser_open", "browser_tabs", "browser_navigate", "browser_snapshot"],
  };
}

async function startLoopbackPages(): Promise<{ baseUrl: string; close: () => Promise<void> }> {
  const server = http.createServer((req, res) => {
    const path = req.url ?? "/";
    res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
    if (path === "/alpha") {
      res.end("<html><head><title>Alpha Plan</title></head><body><h1>Alpha Plan</h1><p>Price 10</p></body></html>");
    } else if (path === "/beta") {
      res.end("<html><head><title>Beta Plan</title></head><body><h1>Beta Plan</h1><p>Price 20</p></body></html>");
    } else {
      res.end("<html><head><title>Home</title></head><body><h1>Home</h1></body></html>");
    }
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address !== "string");
  return {
    baseUrl: `http://127.0.0.1:${address.port}`,
    close: () => new Promise<void>(resolve => server.close(() => resolve())),
  };
}

async function startProvider(steps: Array<{
  toolCall?: { name: string; arguments: Record<string, unknown> };
  text?: string;
}>): Promise<{ baseURL: string; close: () => Promise<void> }> {
  let index = 0;
  const server = http.createServer((req, res) => {
    let body = "";
    req.setEncoding("utf8");
    req.on("data", chunk => { body += chunk; });
    req.on("end", () => {
      const step = steps[Math.min(index++, steps.length - 1)];
      res.writeHead(200, { "content-type": "text/event-stream; charset=utf-8", "cache-control": "no-cache" });
      if (step.toolCall) {
        const chunk = {
          id: `chatcmpl-${index}`,
          object: "chat.completion.chunk",
          created: 1700000000,
          model: "local-test",
          choices: [{
            index: 0,
            delta: {
              role: "assistant",
              tool_calls: [{
                index: 0,
                id: `call_${index}`,
                type: "function",
                function: { name: step.toolCall.name, arguments: JSON.stringify(step.toolCall.arguments) },
              }],
            },
            finish_reason: null,
          }],
        };
        const done = {
          id: `chatcmpl-${index}`,
          object: "chat.completion.chunk",
          created: 1700000000,
          model: "local-test",
          choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }],
        };
        res.write(`data: ${JSON.stringify(chunk)}\n\n`);
        res.write(`data: ${JSON.stringify(done)}\n\n`);
      } else {
        const chunk = {
          id: `chatcmpl-${index}`,
          object: "chat.completion.chunk",
          created: 1700000000,
          model: "local-test",
          choices: [{ index: 0, delta: { role: "assistant", content: step.text ?? "Done." }, finish_reason: null }],
        };
        const done = {
          id: `chatcmpl-${index}`,
          object: "chat.completion.chunk",
          created: 1700000000,
          model: "local-test",
          choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
        };
        res.write(`data: ${JSON.stringify(chunk)}\n\n`);
        res.write(`data: ${JSON.stringify(done)}\n\n`);
      }
      res.write("data: [DONE]\n\n");
      res.end();
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address !== "string");
  return {
    baseURL: `http://127.0.0.1:${address.port}/v1`,
    close: () => new Promise<void>(resolve => server.close(() => resolve())),
  };
}

test("instructions list new-tab rules in exact order and tab-scoped browser_tabs semantics", () => {
  const grant = tabScopedGrant("http://127.0.0.1:4100");
  const text = nativeBrowserInstructions(grant);
  const askedNew = text.search(/asked for a new tab/i);
  const needBoth = text.search(/both pages|compare/i);
  const otherwiseSame = text.search(/otherwise[^.]*same tab/i);
  assert.ok(askedNew >= 0, `Missing 'asked for a new tab' rule in: ${text}`);
  assert.ok(needBoth > askedNew, `'compare / both pages' rule must follow 'asked for a new tab' in: ${text}`);
  assert.ok(otherwiseSame > needBoth, `'otherwise same tab' rule must follow 'both pages' in: ${text}`);
  assert.match(text, /4\b/, "Instructions must mention the 4-tab per-chat limit");
  assert.doesNotMatch(text, /another tab needs new user access/i, "Tab-scoped instructions must not state legacy per-tab user-access rule");
});

test("browser_tabs carries a current person-owned tab with its ownership intact", () => {
  const grant = tabScopedGrant("http://127.0.0.1:4100");
  const call = validateNativeBrowserCall(grant, {
    callId: CALL_1, grantId: GRANT_ID, toolName: "browser_tabs", arguments: { action: "list" },
  });
  const tabs = [
    { tabId: TAB_A, title: "Agent page", current: false, owner: "agent" },
    { tabId: TAB_B, title: "Current person page", url: "http://127.0.0.1:4100/current", current: true, owner: "person" },
  ];
  const listed = (entries: typeof tabs) => ({ success: true, output: JSON.stringify({ status: "listed", tabs: entries }) });
  assert.deepEqual(JSON.parse(validateNativeBrowserResult(grant, call, listed(tabs)).output).tabs, tabs);
  assert.throws(() => validateNativeBrowserResult(grant, call, listed(tabs.map(t => ({ ...t, current: false })))));
});

test("tab-scoped browser_open accepts newTab and returns active tabId receipt", () => {
  const grant = tabScopedGrant("http://127.0.0.1:4100");
  const call = validateNativeBrowserCall(grant, {
    callId: CALL_1,
    grantId: GRANT_ID,
    toolName: "browser_open",
    arguments: { url: "http://127.0.0.1:4100/alpha", newTab: true },
  });
  assert.equal((call.arguments as { newTab?: boolean }).newTab, true);
  const receipt = validateNativeBrowserResult(grant, call, {
    success: true,
    output: JSON.stringify({ status: "opened", tabId: TAB_A }),
  });
  assert.equal(receipt.success, true);
});

test("tab-scoped browser_tabs allows list/new/select/close without documentId and cross-origin URLs", () => {
  const grant = tabScopedGrant("http://127.0.0.1:4100");

  const newCall = validateNativeBrowserCall(grant, {
    callId: CALL_1,
    grantId: GRANT_ID,
    toolName: "browser_tabs",
    arguments: { action: "new", url: "http://127.0.0.1:4200/beta" },
  });
  validateNativeBrowserResult(grant, newCall, {
    success: true,
    output: JSON.stringify({ status: "opened", tabId: TAB_B, inspectAgain: true }),
  });

  const listCall = validateNativeBrowserCall(grant, {
    callId: CALL_1,
    grantId: GRANT_ID,
    toolName: "browser_tabs",
    arguments: { action: "list" },
  });
  validateNativeBrowserResult(grant, listCall, {
    success: true,
    output: JSON.stringify({
      status: "listed",
      tabs: [
        { tabId: TAB_A, title: "Alpha Plan", url: "http://127.0.0.1:4100/alpha", current: false },
        { tabId: TAB_B, title: "Beta Plan", url: "http://127.0.0.1:4200/beta", current: true },
      ],
    }),
  });

  const selectCall = validateNativeBrowserCall(grant, {
    callId: CALL_1,
    grantId: GRANT_ID,
    toolName: "browser_tabs",
    arguments: { action: "select", tabId: TAB_A },
  });
  validateNativeBrowserResult(grant, selectCall, {
    success: true,
    output: JSON.stringify({ status: "selected", tabId: TAB_A, inspectAgain: true }),
  });

  const closeCall = validateNativeBrowserCall(grant, {
    callId: CALL_1,
    grantId: GRANT_ID,
    toolName: "browser_tabs",
    arguments: { action: "close", tabId: TAB_B },
  });
  validateNativeBrowserResult(grant, closeCall, {
    success: true,
    output: JSON.stringify({ status: "closed", tabId: TAB_B, activeTabId: TAB_A, inspectAgain: true }),
  });
});

test("runtime loopback: compare two pages in two tabs and switch back with fresh snapshot", { timeout: 15_000 }, async () => {
  const pages = await startLoopbackPages();
  const alphaUrl = `${pages.baseUrl}/alpha`;
  const betaUrl = `${pages.baseUrl}/beta`;
  const provider = await startProvider([
    { toolCall: { name: "browser_open", arguments: { url: alphaUrl } } },
    { toolCall: { name: "browser_open", arguments: { url: betaUrl, newTab: true } } },
    { toolCall: { name: "browser_tabs", arguments: { action: "select", tabId: TAB_A } } },
    { toolCall: { name: "browser_snapshot", arguments: {} } },
    { text: "Compared Alpha (10) and Beta (20), back on Alpha." },
  ]);
  const calls: NativeBrowserCall[] = [];
  let activeTab = TAB_A;
  try {
    const output = await generateNativeLocalResponse(
      {
        type: "generate",
        requestId: "req-tabs-compare",
        prompt: `Compare ${alphaUrl} and ${betaUrl} side by side, then switch back to Alpha.`,
        history: [],
        maxOutputTokens: 256,
        provider: {
          kind: "llamacpp",
          providerId: "local-test",
          modelId: "local-test",
          baseUrl: provider.baseURL,
          apiKey: "test-key",
        },
        browser: tabScopedGrant(pages.baseUrl),
      } as any,
      new AbortController().signal,
      async () => {},
      undefined,
      async call => {
          calls.push(call);
          if (call.toolName === "browser_open") {
            const isNew = Boolean((call.arguments as { newTab?: boolean }).newTab);
            activeTab = isNew ? TAB_B : TAB_A;
            return { success: true, output: JSON.stringify({ status: "opened", tabId: activeTab }) };
          }
          if (call.toolName === "browser_tabs" && call.arguments.action === "select") {
            activeTab = call.arguments.tabId!;
            return { success: true, output: JSON.stringify({ status: "selected", tabId: activeTab, inspectAgain: true }) };
          }
          if (call.toolName === "browser_snapshot") {
            return {
              success: true,
              output: JSON.stringify({
                documentId: activeTab === TAB_A ? DOC_A : DOC_B,
                origin: pages.baseUrl,
                url: activeTab === TAB_A ? alphaUrl : betaUrl,
                title: activeTab === TAB_A ? "Alpha Plan" : "Beta Plan",
                text: activeTab === TAB_A ? "Alpha Plan Price 10" : "Beta Plan Price 20",
                headings: [{ level: 1, text: activeTab === TAB_A ? "Alpha Plan" : "Beta Plan" }],
                controls: [],
              }),
            };
          }
          throw new Error(`Unexpected call: ${call.toolName}`);
      },
    );
    assert.match(output.text, /Alpha/);
    assert.deepEqual(calls.map(c => c.toolName), ["browser_open", "browser_open", "browser_tabs", "browser_snapshot"]);
    assert.equal(activeTab, TAB_A);
  } finally {
    await Promise.all([provider.close(), pages.close()]);
  }
});
