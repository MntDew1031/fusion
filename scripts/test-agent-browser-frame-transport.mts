import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { appendBrowserPerformanceSample } from "../src/lib/browser-performance-diagnostics";
import { browserBrokerRequestUrl } from "../src/lib/browser-broker-url";

const chromeSource = readFileSync(new URL("../src/components/agent-browser.tsx", import.meta.url), "utf8");
const transportSource = readFileSync(new URL("../src/hooks/use-agent-browser-frame-transport.ts", import.meta.url), "utf8");
const actionSource = readFileSync(new URL("../src/hooks/use-agent-browser-action-transport.ts", import.meta.url), "utf8");
const sessionSource = readFileSync(new URL("../src/hooks/use-agent-browser-session-transport.ts", import.meta.url), "utf8");
const inputSource = readFileSync(new URL("../src/hooks/use-agent-browser-input-controller.ts", import.meta.url), "utf8");
const performanceSource = readFileSync(new URL("../src/hooks/use-agent-browser-performance-diagnostics.ts", import.meta.url), "utf8");
const browserRouteSource = readFileSync(new URL("../src/app/api/browser/route.ts", import.meta.url), "utf8");

assert.match(chromeSource, /useAgentBrowserFrameTransport\(/, "browser chrome must consume the isolated frame transport");
assert.doesNotMatch(chromeSource, /frameRequestController/, "browser chrome must not own raster request cancellation");
assert.doesNotMatch(chromeSource, /frameObjectUrl/, "browser chrome must not own raster object URL lifecycle");
assert.doesNotMatch(chromeSource, /lastFrameLatency/, "browser chrome must not own adaptive frame cadence");
assert.match(chromeSource, /useAgentBrowserActionTransport\(/, "browser chrome must consume isolated action transport");
assert.match(chromeSource, /useAgentBrowserSessionTransport\(/, "browser chrome must consume isolated session transport");
assert.match(chromeSource, /useAgentBrowserInputController\(/, "browser chrome must consume isolated pointer transport");
assert.match(
  chromeSource,
  /onFrameReady: \(startedAt, readyAt\) => \{[\s\S]*setActionError\(null\)/,
  "a healthy raster must clear stale gesture failures without requiring manual reconnect",
);
assert.match(
  chromeSource,
  /sessionError \?\? frameError \?\? \(!hasLiveFrame \? actionError : null\)/,
  "a transient gesture failure must not cover an already loaded browser page",
);
assert.doesNotMatch(chromeSource, /receiptEndpoint/, "browser chrome must not own action receipt transport");
assert.doesNotMatch(chromeSource, /waitForActionReceipt/, "browser chrome must not wait on action receipts");
assert.doesNotMatch(chromeSource, /new ResizeObserver/, "browser chrome must not schedule viewport input");
assert.doesNotMatch(chromeSource, /setInterval\(.*5_000/s, "browser chrome must not own metadata polling");

assert.match(transportSource, /decodedFrame\.decode\(\)/, "frame transport must decode before presenting a raster");
assert.match(transportSource, /frameImageElementRef\.current\.src = nextObjectUrl/, "steady-state frame swaps must bypass the React tree");
assert.match(
  transportSource,
  /const frameImageElement = useCallback\([\s\S]*if \(element && frameObjectUrl\.current\) element\.src = frameObjectUrl\.current/,
  "a remounted image must restore the newest non-revoked raster directly from the transport",
);
assert.doesNotMatch(chromeSource, /src=\{browser\.screenshot\}/, "React must not reapply a revoked raster sentinel during unrelated rerenders");
assert.match(transportSource, /view: \"frame\"/, "frame transport must use bounded revisioned frame requests");
assert.doesNotMatch(transportSource, /BrowserFrameStreamDecoder|view: \"stream\"/, "browser rendering must not depend on a fragile indefinite proxy stream");
assert.match(transportSource, /now < interactionUntil\.current[\s\S]*\? 96/, "frame cadence must accelerate only during direct interaction");
assert.match(transportSource, /userControlActive\.current[\s\S]*\? 1_500[\s\S]*: 6_000/, "frame cadence must become quiet while the page is idle");
assert.match(transportSource, /frameObjectUrl\.current \? 45_000 : 10_000/, "a loaded page must retain its raster through a bounded transient outage");
assert.match(transportSource, /shouldPresentBrowserFrame/, "frame ordering must use the tested revision policy");
assert.doesNotMatch(
  transportSource,
  /const nextRevision = [\s\S]*?frameRevision\.current = nextRevision;[\s\S]*?await presentFrame/,
  "a fresh raster must be validated and painted before its revision becomes current",
);
assert.match(
  transportSource,
  /await presentFrame\(await response\.blob\(\), viewport, nextRevision/,
  "successful raster responses must advance their revision through the presentation boundary",
);
assert.match(transportSource, /setFrameError\(null\)[\s\S]*recoveryFailureCount\.current = 0[\s\S]*recoveryFailureStartedAt\.current = null/, "ordinary frames must clear their recovery state");
assert.match(
  transportSource,
  /response\.status === 204[\s\S]*setFrameError\(null\)[\s\S]*recoveryFailureCount\.current = 0[\s\S]*recoveryFailureStartedAt\.current = null/,
  "a healthy unchanged frame must clear stale offline state",
);
assert.match(
  transportSource,
  /Math\.min\(5_000, 300 \* \(2 \*\* Math\.min\(recoveryFailureCount\.current - 1, 4\)\)\)/,
  "frame recovery must exponentially back off instead of hammering an unavailable runtime",
);
assert.match(transportSource, /setTimeout\(resetOptimisticScroll, 900\)/, "optimistic scrolling must recover when the next raster is dropped");
assert.match(
  transportSource,
  /const knownRevision = frameObjectUrl\.current \? frameRevision\.current : undefined/,
  "fresh pane recovery must request a full raster before negotiating unchanged revisions",
);
assert.doesNotMatch(transportSource, /setInterval|lastFrameLatency/, "frame cadence must use one bounded adaptive timer rather than an interval backlog");
assert.match(transportSource, /URL\.revokeObjectURL/, "frame transport must release replaced and final object URLs");
assert.match(actionSource, /fastActionDrainActiveRef/, "action transport must preserve rapid input order through one bounded drain");
assert.match(actionSource, /mergeFastAction\(tail, queued\)/, "action transport must coalesce repeated gestures before public-network admission");
assert.match(actionSource, /previous\.action\.action === "scroll"/, "scroll bursts must collapse into a bounded queued action");
assert.match(actionSource, /if \(action\.action !== "scroll"\) stateRevisionRef\.current \+= 1/, "continuous scrolling must be allowed to paint intermediate broker frames");
assert.match(actionSource, /waitForActionReceipt/, "action transport must own completion receipt waiting");
assert.match(actionSource, /response\.status === 404/, "accepted browser gestures must tolerate a missing completion lookup");
assert.match(actionSource, /attempt < 2/, "missing browser receipts must receive bounded retries");
assert.match(
  actionSource,
  /waitForActionReceipt\(payload\.actionId, queued\.action\.action === "click-point"\)/,
  "scroll and resize receipts must not schedule heavyweight semantic snapshots",
);
assert.match(
  actionSource,
  /if \(refreshSemanticState && !userControlActiveRef\.current\) scheduleMetadataRefresh\(180\)/,
  "pointer clicks must refresh the semantic control map only while agent-visible controls are active",
);
assert.doesNotMatch(
  actionSource,
  /fastActionsPendingRef\.current === 0 && actionReceiptsPendingRef\.current\.size === 0\) \{\s*scheduleMetadataRefresh\(\)/,
  "draining a wheel burst must not block raster delivery on a semantic snapshot",
);
assert.match(sessionSource, /window\.setInterval/, "session transport must own metadata polling");
assert.match(sessionSource, /15_000/, "idle semantic snapshots must not compete with direct browser input every five seconds");
assert.match(
  sessionSource,
  /if \(userControlActiveRef\.current \|\| !initialStateReadyRef\.current \|\| transportIsBusy\(\)\) return/,
  "manual browser control must pause heavyweight semantic snapshots",
);
assert.match(
  sessionSource,
  /document\.visibilityState === "visible" && !userControlActiveRef\.current/,
  "idle metadata polling must remain paused for the full manual-control lease",
);
assert.match(
  sessionSource,
  /if \(userControlActiveRef\.current\) \{[\s\S]*metadataRefreshTimerRef\.current = null;[\s\S]*return;/,
  "a scheduled semantic refresh must be discarded when manual control begins",
);
assert.match(sessionSource, /scheduleMetadataRefresh\(0\)/, "a remounted browser must hydrate its durable URL and tabs immediately instead of showing about:blank until the idle poll");
assert.match(sessionSource, /let retryDelay = 400/, "session transport must start incomplete boot retries at a bounded delay");
assert.match(sessionSource, /Math\.min\(retryDelay \* 2, 5_000\)/, "session transport must exponentially back off incomplete boot retries");
assert.match(sessionSource, /consecutiveStateFailuresRef\.current >= 3/, "transient session boot failures must not replace a usable pane with a fatal error");
assert.match(sessionSource, /configurationFailureRef\.current \? 2_000 : retryDelay/, "configuration failures must retry quickly enough to survive rolling secret availability");
assert.match(sessionSource, /const retrySession = useCallback/, "manual reconnect must own an explicit session re-bootstrap");
assert.match(sessionSource, /await loadState\(false\)/, "manual reconnect must reload durable browser state");
assert.match(sessionSource, /setSessionPhase\("misconfigured"\)|\? "misconfigured"/, "deterministic configuration failures must enter a terminal phase");
assert.match(transportSource, /if \(!enabled \|\| document\.visibilityState !== "visible"\) return/, "a terminally misconfigured session must pause raster polling");
assert.match(transportSource, /await decodedFrame\.decode\(\)[\s\S]*if \(!previousObjectUrl\) setFirstFrame\(/, "raster availability must track a decoded frame rather than a metadata sentinel");
assert.match(transportSource, /frameObjectUrl\.current = null[\s\S]*if \(frameObjectUrl\.current\) return;[\s\S]*setFirstFrame\(null\)/, "switching durable sessions must release the old page raster");
assert.match(chromeSource, /await retrySession\(\)/, "browser reconnect must wait for an explicit state retry");
assert.match(chromeSource, /frameSrc && browser \? \([\s\S]*<img [^>]*src=\{frameSrc\}/, "browser rendering must use decoded raster availability rather than a stale state sentinel");
assert.match(chromeSource, /sessionError \?\? frameError \?\? \(!hasLiveFrame \? actionError : null\)/, "browser transports must preserve connection errors while keeping transient gesture failures off a loaded page");
assert.match(inputSource, /new ResizeObserver/, "input controller must own viewport resize mapping");
assert.match(inputSource, /\[hasLiveFrame, queueFastAction\]/, "metadata refreshes must not rebuild the browser resize observer");
assert.match(inputSource, /Math\.abs\(previous\.width - width\) < 6/, "fractional pane changes must not thrash the remote Chromium viewport");
assert.match(inputSource, /pending\?\.target === target \? pending\.deltaY : 0/, "input controller must coalesce wheel input only within one frame target");
assert.match(inputSource, /pending\.target !== frameTargetRef\.current/, "pending wheel input must be dropped when another tab is painted");
assert.match(inputSource, /activateRasterPoint\(event\.clientX, event\.clientY, event\.currentTarget, gesture\.target\)/, "a touch click must use the target captured on pointer-down");
assert.doesNotMatch(inputSource, /fastActionsPendingRef\.current > 0 \|\| actionRequestActiveRef\.current/, "an admitted gesture must not freeze later wheel deltas at the public-network boundary");
assert.match(inputSource, /touchGestureRef/, "touch input must distinguish a page click from a drag-to-scroll gesture");
assert.match(chromeSource, /onPointerMove=\{moveRasterPointer\}/, "the live raster must support direct touch scrolling");
assert.doesNotMatch(inputSource, /actionReceiptsPendingRef\.current\.size > 0\) \{/, "receipt latency must not freeze new wheel input");
assert.doesNotMatch(transportSource, /fastActionsPending\.current > 0/, "safe revision checks must allow frames to paint while gesture admission is in flight");
assert.match(inputSource, /action: "click-point"/, "input controller must preserve exact coordinate clicks");
assert.match(performanceSource, /metric: "input-to-paint"/, "browser diagnostics must correlate input with the next painted frame");
assert.match(performanceSource, /supported\.includes\("longtask"\)/, "browser diagnostics must capture supported main-thread long tasks");
assert.match(browserRouteSource, /function bootState\(/, "browser route must expose a semantic-independent boot state");
assert.match(
  browserRouteSource,
  /const complete = await bootState\(ownerId, session\.threadId, session\.workspaceKey\)/,
  "browser pane boot must not wait for the semantic MCP handshake",
);
assert.match(
  browserRouteSource,
  /if \(view === "metadata"\)[\s\S]*semanticState\(/,
  "semantic browser metadata must continue hydrating after visual boot",
);
assert.match(
  browserRouteSource,
  /browserSessionContinuity\.restore\([\s\S]*browser_navigate/,
  "a replacement browser worker must restore the last safe destination for the exact identity",
);
assert.match(
  browserRouteSource,
  /if \(view === "stream"\)[\s\S]*legacy browser frame stream has been retired[\s\S]*410/,
  "stale clients must be refused before they can open a competing broker frame stream",
);
assert.doesNotMatch(
  browserRouteSource,
  /openBrokerBrowserFrameStream|BROWSER_FRAME_STREAM_CONTENT_TYPE/,
  "the public browser route must not proxy indefinite frame streams",
);

assert.equal(
  browserBrokerRequestUrl(
    "http://fusion-browser-runtime:8932/coordination",
    "/frame?frameRevision=17",
  ).href,
  "http://fusion-browser-runtime:8932/coordination/frame?frameRevision=17",
  "revision queries must remain URL search parameters instead of becoming an encoded broker pathname",
);
assert.equal(
  browserBrokerRequestUrl(
    "http://fusion-browser-runtime:8932/coordination",
    "/receipt?actionId=abc123&waitMs=5000",
  ).href,
  "http://fusion-browser-runtime:8932/coordination/receipt?actionId=abc123&waitMs=5000",
  "receipt queries must route through the coordination prefix",
);

let snapshot = undefined;
for (let valueMs = 1; valueMs <= 200; valueMs += 1) {
  snapshot = appendBrowserPerformanceSample(snapshot, {
    metric: "input-ack",
    valueMs,
    kind: "click-point",
    recordedAt: valueMs,
  });
}
assert.ok(snapshot);
assert.equal(snapshot.samples.length, 160, "browser telemetry must remain bounded");
assert.equal(snapshot.p50["input-ack"], 120, "p50 must describe the retained bounded window");
assert.equal(snapshot.p95["input-ack"], 192, "p95 must describe the retained bounded window");

console.log("Fusion agent-browser frame transport ownership regression passed.");
