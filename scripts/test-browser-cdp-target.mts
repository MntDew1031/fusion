import assert from "node:assert/strict";
import {
  browserCdpTargetMarker,
  browserCdpTargetMarkerScript,
  resolveBrowserCdpTarget,
} from "../browser-broker/cdp-target";

const sessionId = "a".repeat(64);
const marker = browserCdpTargetMarker(sessionId, 7);
assert.equal(marker, `fusion:${sessionId}:7`);
assert.equal(
  browserCdpTargetMarkerScript(marker),
  `() => { window.name = "${marker}"; return window.name; }`,
);

const targets = [
  {
    id: "page-a",
    type: "page",
    title: "First",
    url: "https://example.com",
    webSocketDebuggerUrl: "ws://127.0.0.1:9222/devtools/page/page-a",
  },
  {
    id: "page-b",
    type: "page",
    title: "Fusion",
    url: "https://fusion.test",
    webSocketDebuggerUrl: "ws://localhost:9222/devtools/page/page-b",
  },
  {
    id: "cross-host",
    type: "page",
    title: "Rejected",
    url: "https://attacker.invalid",
    webSocketDebuggerUrl: "ws://attacker.invalid/devtools/page/cross-host",
  },
];
const resolved = await resolveBrowserCdpTarget({
  endpoint: "http://127.0.0.1:9222",
  marker,
  signal: new AbortController().signal,
  fetcher: async () => new Response(JSON.stringify(targets), { status: 200 }),
  probe: async (target) => target.id === "page-b" ? marker : "",
});
assert.equal(resolved?.id, "page-b");

await assert.rejects(
  resolveBrowserCdpTarget({
    endpoint: "http://127.0.0.1:9222",
    marker,
    signal: new AbortController().signal,
    fetcher: async () => new Response(JSON.stringify(targets), { status: 200 }),
    probe: async () => marker,
  }),
  /multiple page targets/,
  "ambiguous markers must fail closed instead of attaching across sessions",
);

await assert.rejects(
  resolveBrowserCdpTarget({
    endpoint: "file:///tmp/devtools",
    marker,
    signal: new AbortController().signal,
  }),
  /HTTP\(S\)/,
);

console.log("Fusion CDP target isolation regression passed.");
