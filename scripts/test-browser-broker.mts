import assert from "node:assert/strict";
import { createServer } from "node:http";
import { spawn, type ChildProcess } from "node:child_process";
import { test } from "node:test";
import { MCPClient } from "@mastra/mcp";
import { chromium } from "playwright";
import { installLocalTestNetworkGuard, startBrowserTestProxy } from "./local-test-network.mjs";
import {
  BrowserFrameStreamDecoder,
  type BrowserFrameStreamPacket,
} from "../src/lib/browser-frame-stream-protocol";
import { signBrowserRuntimeTicket } from "../src/lib/browser-runtime-ticket";

const secret = "fusion-test-browser-runtime-secret-000000000000";

async function freePort() {
  const server = createServer();
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("Could not allocate a local test port.");
  await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  return address.port;
}

async function waitUntilReady(url: string, child: ChildProcess) {
  const deadline = Date.now() + 15_000;
  while (Date.now() < deadline) {
    if (child.exitCode !== null) throw new Error(`Browser broker fixture exited with ${child.exitCode}.`);
    try {
      const response = await fetch(url);
      if (response.ok) return;
    } catch {
      // The child has not bound its socket yet.
    }
    await new Promise((resolve) => setTimeout(resolve, 40));
  }
  throw new Error(`Timed out waiting for ${url}.`);
}

const upstreamPort = await freePort();
const brokerPort = await freePort();
const nodeArgs = ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", "--import=./scripts/fixtures/guard-browser-network.mjs"];
const ports = `${upstreamPort},${brokerPort}`;
const tabJourney = process.env.FUSION_TEST_BROWSER_TABS === "1";
const restoreNetwork = installLocalTestNetworkGuard([upstreamPort, brokerPort]);
const upstream = spawn(process.execPath, [...nodeArgs, "scripts/fixtures/fake-browser-upstream.mts"], {
  cwd: process.cwd(),
  env: { ...process.env, FUSION_TEST_BROWSER_UPSTREAM_PORT: String(upstreamPort), FUSION_TEST_BROWSER_PORTS: ports },
  stdio: ["ignore", "pipe", "pipe"],
});
let broker: ChildProcess | null = null;

try {
  await waitUntilReady(`http://127.0.0.1:${upstreamPort}/healthz`, upstream);
  broker = spawn(process.execPath, [...nodeArgs, "dist/browser-broker.cjs"], {
    cwd: process.cwd(),
    env: {
      ...process.env,
      FUSION_BROWSER_BROKER_PORT: String(brokerPort),
      FUSION_BROWSER_FRAME_STREAM_INTERVAL_MS: "2000",
      FUSION_BROWSER_UPSTREAM_MCP_URL: `http://127.0.0.1:${upstreamPort}/mcp`,
      FUSION_BROWSER_CDP_ENDPOINT: `http://127.0.0.1:${upstreamPort}`,
      FUSION_BROWSER_NATIVE_STREAM_DISABLED: tabJourney ? "false" : "true",
      FUSION_BROWSER_RUNTIME_SECRET: secret,
      FUSION_TEST_BROWSER_PORTS: ports,
      FUSION_BROWSER_AGENT_QUEUE_TIMEOUT_MS: tabJourney ? "20000" : "600",
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  await waitUntilReady(`http://127.0.0.1:${brokerPort}/healthz`, broker);

  if (tabJourney) await testTakeoverTabs();
  else await testBroker();
} finally {
  if (tabJourney && upstream.exitCode === null) {
    await fetch(`http://127.0.0.1:${upstreamPort}/fixture-stop-tabs`, {
      method: "POST", signal: AbortSignal.timeout(5_000),
    }).catch(() => undefined);
  }
  restoreNetwork();
  broker?.kill("SIGTERM");
  upstream.kill("SIGTERM");
}

async function testTakeoverTabs() {
  process.env.FUSION_BROWSER_RUNTIME_SECRET = secret;
  const token = signBrowserRuntimeTicket({ sessionId: "c".repeat(64), ownerKey: "d".repeat(64), purpose: "human-mcp" });
  const request = (path: string, body?: unknown) => fetch(`http://127.0.0.1:${brokerPort}/coordination${path}`, {
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    method: body === undefined ? "GET" : "POST",
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(15_000),
  });
  const fixture = (path: string, method = "GET") => fetch(`http://127.0.0.1:${upstreamPort}${path}`, {
    method, signal: AbortSignal.timeout(5_000),
  });
  const waitFor = async (condition: () => Promise<boolean>) => {
    const deadline = Date.now() + 5_000;
    while (Date.now() < deadline) {
      if (await condition()) return;
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    assert.fail("Timed out waiting for the tab-switch fixture or broker claim.");
  };
  const current = async () => (await request("/control")).json() as Promise<{
    epoch: { generation: number }; needsSnapshot: boolean; control: { mode: string }; queueDepth: number;
  }>;
  const agent = async (epoch: unknown, toolName: string, input: unknown) => {
    const reservation = await request("/agent-reservation", epoch);
    assert.equal(reservation.status, 201);
    const { id } = await reservation.json() as { id: string };
    return request("/agent-action", { id, toolName, input });
  };
  const waitForTabSwitch = () => waitFor(async () => (
    await (await fixture("/fixture-tab-progress")).json() as { waiting: boolean }
  ).waiting);
  const click = async (frameTarget: string) => {
    const response = await request("/action", { action: { kind: "click-point", x: 20, y: 18, frameTarget } });
    assert.equal(response.status, 202);
    const { receipt } = await response.json() as { receipt: { id: string } };
    return (await (await request(`/receipt?actionId=${receipt.id}&waitMs=2000`)).json() as {
      receipt: { status: string; error: string | null };
    }).receipt;
  };
  const beforeFrame = await request("/frame");
  assert.equal(beforeFrame.status, 200);
  const beforeRevision = beforeFrame.headers.get("X-Fusion-Frame-Revision");
  const beforeTarget = beforeFrame.headers.get("X-Fusion-Frame-Target");
  assert.ok(beforeRevision && beforeTarget);
  assert.equal(beforeFrame.headers.get("X-Fusion-Frame-Source"), "cache");
  const tabFrames = await Promise.all([0, 1].map(async (index) => {
    const response = await fixture(`/fixture-tab-frame/${index}`);
    assert.equal(response.status, 200);
    return Buffer.from(await response.arrayBuffer());
  }));
  assert.notDeepEqual(tabFrames[0], tabFrames[1]);
  assert.deepEqual(Buffer.from(await beforeFrame.arrayBuffer()), tabFrames[0]);
  const { epoch } = await current();
  const initialSnapshot = await agent(epoch, "browser_snapshot", {});
  assert.equal(initialSnapshot.status, 200);
  assert.match(await initialSnapshot.text(), /First/);

  const switched = agent(epoch, "browser_tabs", { action: "select", index: 1 });
  await waitForTabSwitch();
  const claim = request("/control", { action: "claim", minutes: 1 });
  await waitFor(async () => (await current()).epoch.generation !== epoch.generation);
  assert.equal((await fixture("/fixture-finish-tab", "POST")).status, 204);
  assert.equal((await switched).status, 200);
  assert.equal((await claim).status, 200);
  const claimed = await current();
  assert.equal(claimed.control.mode, "user");
  assert.equal(claimed.queueDepth, 0);

  const staleClick = await click(beforeTarget);
  assert.equal(staleClick.status, "failed");
  assert.match(staleClick.error ?? "", /active tab changed/);
  assert.equal(await (await fixture("/fixture-tab-input")).json(), null);
  const afterFrame = await request(`/frame?frameRevision=${beforeRevision}`);
  assert.equal(afterFrame.status, 200);
  assert.equal(afterFrame.headers.get("X-Fusion-Frame-Source"), "cache");
  const afterTarget = afterFrame.headers.get("X-Fusion-Frame-Target");
  const afterRevision = Number(afterFrame.headers.get("X-Fusion-Frame-Revision"));
  assert.ok(afterTarget && afterTarget !== beforeTarget && afterRevision > Number(beforeRevision));
  const frame = Buffer.from(await afterFrame.arrayBuffer());
  const displayedTarget = ["First", "Second"][tabFrames.findIndex((expected) => expected.equals(frame))];
  assert.equal((await click(afterTarget)).status, "succeeded");
  const inputTarget = await (await fixture("/fixture-tab-input")).json();
  assert.equal(inputTarget, "Second", "the actual Playwright page must receive the input");
  await test("takeover displays the tab that receives input", () => {
    assert.equal(displayedTarget, inputTarget);
  });

  assert.equal((await request("/control", { action: "release" })).status, 200);
  const handedBack = await current();
  assert.equal(handedBack.needsSnapshot, true);
  assert.equal((await request("/agent-reservation", epoch)).status, 409);
  const stale = await agent(handedBack.epoch, "browser_mouse_wheel", { deltaX: 0, deltaY: 1 });
  assert.equal(stale.status, 409);
  const snapshot = await agent(handedBack.epoch, "browser_snapshot", {});
  assert.equal(snapshot.status, 200);
  const fresh = (await snapshot.json() as { result: { structuredContent: { page: string } } }).result.structuredContent.page;
  assert.equal((await current()).needsSnapshot, false);
  await test("handback snapshots the tab the user saw and left active", () => {
    assert.equal(fresh, displayedTarget);
  });

  const switchedBack = agent(handedBack.epoch, "browser_tabs", { action: "select", index: 0 });
  await waitForTabSwitch();
  assert.equal((await fixture("/fixture-finish-tab?hideNative", "POST")).status, 204);
  assert.equal((await switchedBack).status, 200);
  const fallback = await request(`/frame?frameRevision=${afterRevision}`);
  assert.equal(fallback.status, 200);
  assert.equal(fallback.headers.get("X-Fusion-Frame-Source"), "capture");
  assert.ok(Number(fallback.headers.get("X-Fusion-Frame-Revision")) > afterRevision);
  assert.notEqual(fallback.headers.get("X-Fusion-Frame-Target"), afterTarget);
  assert.deepEqual(Buffer.from(await fallback.arrayBuffer()), tabFrames[0]);

  const unmarked = agent(handedBack.epoch, "browser_tabs", { action: "select", index: 1 });
  await waitForTabSwitch();
  const failedClaim = request("/control", { action: "claim", minutes: 1 });
  await waitFor(async () => (await current()).epoch.generation !== handedBack.epoch.generation);
  assert.equal((await fixture("/fixture-finish-tab?rejectMarker", "POST")).status, 204);
  assert.equal((await unmarked).status, 425);
  assert.equal((await failedClaim).status, 409);
  assert.equal((await request("/frame")).status, 423);
  console.log("Stale-frame input, native-to-screenshot revision, and marker-failure fencing checks passed.");
}

async function testBroker() {
  process.env.FUSION_BROWSER_RUNTIME_SECRET = secret;
  const token = signBrowserRuntimeTicket({ sessionId: "a".repeat(64), ownerKey: "b".repeat(64), purpose: "human-mcp" });
  const client = new MCPClient({
    id: "fusion-browser-broker-test-client",
    servers: {
      mcp_browser: {
        url: new URL(`http://127.0.0.1:${brokerPort}/mcp`),
        requestInit: { headers: { Authorization: `Bearer ${token}` } },
      },
    },
  });
  const { tools, errors } = await client.listToolsWithErrors();
  assert.equal(errors.mcp_browser, undefined);
  const tool = tools.mcp_browser_browser_snapshot as {
    execute?: (input: Record<string, unknown>, context: never) => Promise<unknown>;
  } | undefined;
  assert.ok(tool?.execute, "broker should preserve the upstream browser tool schema");
  const output = await tool.execute({ depth: 7 }, {} as never);
  assert.match(JSON.stringify(output), /fusion-test-page/);
  assert.match(JSON.stringify(output), /7/);
  const tabsTool = tools.mcp_browser_browser_tabs as {
    execute?: (input: Record<string, unknown>, context: never) => Promise<unknown>;
  } | undefined;
  assert.ok(tabsTool?.execute, "broker should expose unstructured upstream browser tools");
  const tabsOutput = await tabsTool.execute({ action: "list" }, {} as never);
  const serializedTabs = JSON.stringify(tabsOutput);
  assert.match(serializedTabs, /Fusion test/);
  assert.doesNotMatch(serializedTabs, /\\\"content\\\":\[/, "broker must not JSON-wrap upstream CallToolResult content");

  const coordinationUrl = `http://127.0.0.1:${brokerPort}/coordination`;
  const coordinateWithToken = (runtimeToken: string, path: string, init?: RequestInit) => fetch(`${coordinationUrl}${path}`, {
    ...init,
    headers: { ...Object.fromEntries(new Headers(init?.headers)), Authorization: `Bearer ${runtimeToken}` },
  });
  const coordinate = (path: string, init?: RequestInit) => coordinateWithToken(token, path, init);
  const firstAdmission = await coordinate("/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action: { kind: "click-point", x: 1, y: 1 } }),
  });
  assert.equal(firstAdmission.status, 202);
  const firstReceipt = (await firstAdmission.json() as { receipt: { id: string; status: string } }).receipt;
  assert.equal(firstReceipt.status, "running");
  const secondAdmission = await coordinate("/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action: { kind: "click-point", x: 2, y: 2 } }),
  });
  assert.equal(secondAdmission.status, 202);
  const secondReceipt = (await secondAdmission.json() as { receipt: { id: string; status: string; queueDepth: number } }).receipt;
  assert.equal(secondReceipt.status, "queued");
  assert.equal(secondReceipt.queueDepth, 2);

  // A separate request observes completion from the long-lived broker. This
  // is the contract that survives replacement of the stateless Next.js pod.
  const replacementWebToken = signBrowserRuntimeTicket({ sessionId: "a".repeat(64), ownerKey: "b".repeat(64), purpose: "human-mcp" });
  const completedResponse = await coordinateWithToken(replacementWebToken, `/receipt?actionId=${secondReceipt.id}&waitMs=2000`);
  assert.equal(completedResponse.status, 200);
  const completed = (await completedResponse.json() as { receipt: { status: string } }).receipt;
  assert.equal(completed.status, "succeeded");
  const orderedSnapshot = await tool.execute({ depth: 8 }, {} as never);
  assert.match(JSON.stringify(orderedSnapshot), /"x":1/);
  assert.ok(
    JSON.stringify(orderedSnapshot).indexOf('"x":1') < JSON.stringify(orderedSnapshot).indexOf('"x":2'),
    "broker-owned actions must execute in admission order",
  );

  const resetSession = await coordinate("/session", { method: "DELETE" });
  assert.equal(resetSession.status, 204, "an authenticated reconnect must discard the broker-owned upstream session");
  const postResetHealth = await fetch(`http://127.0.0.1:${brokerPort}/healthz`).then((response) => response.json()) as { sessions: number };
  assert.equal(postResetHealth.sessions, 0, "session reset must remove the cached Chromium identity");
  const recoveredSnapshot = await tool.execute({ depth: 10 }, {} as never);
  assert.match(JSON.stringify(recoveredSnapshot), /fusion-test-page/, "the existing MCP proxy must lazily recreate a reset upstream session");

  const [concurrentSnapshot, firstFrame, joinedFrame] = await Promise.all([
    tool.execute({ depth: 11 }, {} as never),
    coordinate("/frame"),
    coordinate("/frame"),
  ]);
  assert.equal(
    (concurrentSnapshot as { maximumConcurrentExecutions?: number }).maximumConcurrentExecutions,
    1,
    "one browser identity must never overlap upstream Playwright MCP operations",
  );
  if (firstFrame.status !== 200) {
    throw new Error(`broker frame failed (${firstFrame.status}): ${await firstFrame.text()}`);
  }
  assert.equal(firstFrame.headers.get("X-Fusion-Frame-Revision"), "1");
  assert.deepEqual(
    [firstFrame.headers.get("X-Fusion-Frame-Source"), joinedFrame.headers.get("X-Fusion-Frame-Source")].sort(),
    ["capture", "inflight"],
  );
  assert.deepEqual(Buffer.from(await firstFrame.arrayBuffer()), Buffer.from([1, 2, 3]));
  assert.equal(joinedFrame.status, 200);
  assert.equal(joinedFrame.headers.get("X-Fusion-Frame-Revision"), "1");
  const postFrameSnapshot = await tool.execute({ depth: 9 }, {} as never);
  assert.equal((JSON.stringify(postFrameSnapshot).match(/"kind":"screenshot"/g) ?? []).length, 1, "concurrent frame readers must share one screenshot capture");
  const unchangedFrame = await coordinate("/frame?frameRevision=1");
  assert.equal(unchangedFrame.status, 204, "unchanged broker revisions must not retransmit raster bytes");

  const frameStream = await coordinate("/stream");
  assert.equal(frameStream.status, 200);
  assert.equal(frameStream.headers.get("Content-Type"), "application/x-fusion-browser-frame-stream");
  assert.equal(frameStream.headers.get("X-Accel-Buffering"), "no");
  assert.ok(frameStream.body);
  const streamReader = frameStream.body.getReader();
  const streamDecoder = new BrowserFrameStreamDecoder();
  const readStreamPacket = async (timeoutMs = 1_000): Promise<BrowserFrameStreamPacket> => {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const remaining = Math.max(1, deadline - Date.now());
      const next = await Promise.race([
        streamReader.read(),
        new Promise<never>((_, reject) => setTimeout(() => reject(new Error("Timed out waiting for broker frame packet.")), remaining)),
      ]);
      assert.equal(next.done, false, "broker frame stream must remain open");
      const decodedPacket = streamDecoder.push(next.value)[0];
      if (decodedPacket) return decodedPacket;
    }
    throw new Error("Timed out waiting for broker frame packet.");
  };
  const streamedPacket = await readStreamPacket();
  assert.equal(streamedPacket.header.revision, 1);
  assert.deepEqual(streamedPacket.data, Uint8Array.from([1, 2, 3]));

  const wakeStartedAt = performance.now();
  const streamScrollAdmission = await coordinate("/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action: { kind: "scroll", deltaX: 0, deltaY: 240 } }),
  });
  const streamScrollReceipt = (await streamScrollAdmission.json() as { receipt: { id: string } }).receipt;
  const streamScrollCompletion = await coordinate(`/receipt?actionId=${streamScrollReceipt.id}&waitMs=2000`);
  assert.equal((await streamScrollCompletion.json() as { receipt: { status: string } }).receipt.status, "succeeded");
  const postActionPacket = await readStreamPacket(900);
  assert.equal(postActionPacket.header.revision, 2);
  assert.ok(performance.now() - wakeStartedAt < 1_000, "a completed action must wake the stream instead of waiting for its 2s idle cadence");
  await streamReader.cancel();

  for (let attempt = 0; attempt < 50; attempt += 1) {
    const health = await fetch(`http://127.0.0.1:${brokerPort}/healthz`).then((response) => response.json()) as { streams: number };
    if (health.streams === 0) break;
    await new Promise((resolve) => setTimeout(resolve, 20));
    if (attempt === 49) assert.fail("cancelled clients must release broker stream ownership");
  }

  const resizeAdmission = await coordinate("/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action: { kind: "resize", width: 900, height: 700 } }),
  });
  const resizeReceipt = (await resizeAdmission.json() as { receipt: { id: string } }).receipt;
  const resizeCompletion = await coordinate(`/receipt?actionId=${resizeReceipt.id}&waitMs=2000`);
  assert.equal((await resizeCompletion.json() as { receipt: { status: string } }).receipt.status, "succeeded");
  const refreshedFrame = await coordinate("/frame?frameRevision=2");
  assert.equal(refreshedFrame.status, 200, "an executed action must invalidate the broker-owned frame");
  assert.equal(refreshedFrame.headers.get("X-Fusion-Frame-Revision"), "3");

  const failedAdmission = await coordinate("/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action: { kind: "click-point", x: 13, y: 13 } }),
  });
  const failedReceipt = (await failedAdmission.json() as { receipt: { id: string } }).receipt;
  const failedCompletion = await coordinate(`/receipt?actionId=${failedReceipt.id}&waitMs=2000`);
  assert.equal((await failedCompletion.json() as { receipt: { status: string } }).receipt.status, "failed");
  const recoveredAdmission = await coordinate("/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action: { kind: "click-point", x: 14, y: 14 } }),
  });
  const recoveredReceipt = (await recoveredAdmission.json() as { receipt: { id: string } }).receipt;
  const recoveredCompletion = await coordinate(`/receipt?actionId=${recoveredReceipt.id}&waitMs=2000`);
  assert.equal((await recoveredCompletion.json() as { receipt: { status: string } }).receipt.status, "succeeded", "one failed gesture must not poison the broker queue");

  const post = (path: string, body: unknown, signal?: AbortSignal) => coordinate(path, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
    signal,
  });
  const upstreamOrigin = `http://127.0.0.1:${upstreamPort}`;
  const deniedBrowser: string[] = [];
  const browserProxy = await startBrowserTestProxy((message: string) => deniedBrowser.push(message));
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({ proxy: browserProxy.options(upstreamOrigin) });
    await page.goto(upstreamOrigin + "/fixture-page");
    assert.equal(await page.locator("main").getAttribute("data-queued-effects"), "0");
    const before = await coordinate("/control").then((response) => response.json()) as { epoch: unknown };
    const slow = await post("/action", { action: { kind: "click-point", x: 901, y: 1 } });
    const { receipt: slowReceipt } = await slow.json() as { receipt: { id: string } };
    for (let attempt = 0; ; attempt += 1) {
      const progress = await fetch(upstreamOrigin + "/fixture-progress").then((response) => response.json()) as { slowStarted: boolean };
      if (progress.slowStarted) break;
      assert.ok(attempt < 50, "the synthetic action should enter the runtime");
      await new Promise((resolve) => setTimeout(resolve, 5));
    }
    const agentActions = await Promise.all([1, 2].map(async () => {
      const grant = await post("/agent-reservation", before.epoch);
      assert.equal(grant.status, 201);
      return (await grant.json() as { id: string }).id;
    }));
    const pending = agentActions.map((id) => post("/agent-action", {
      id, toolName: "browser_mouse_wheel", input: { deltaX: 0, deltaY: 1337 },
    }));
    for (let attempt = 0; ; attempt += 1) {
      const control = await coordinate("/control").then((response) => response.json()) as { queueDepth: number };
      if (control.queueDepth === 3) break;
      assert.ok(attempt < 20, "both synthetic agent actions should be queued");
      await new Promise((resolve) => setTimeout(resolve, 5));
    }
    const claimed = await post("/control", { action: "claim", minutes: 1 });
    assert.equal(claimed.status, 200);
    const { control, queueDepth } = await claimed.json() as { control: { mode: string }; queueDepth: number };
    assert.equal(control.mode, "user");
    assert.equal(queueDepth, 0);
    const slowResult = await coordinate(`/receipt?actionId=${slowReceipt.id}`).then((response) => response.json()) as { receipt: { status: string } };
    assert.equal(slowResult.receipt.status, "succeeded");
    for (const result of await Promise.all(pending)) {
      assert.equal(result.status, 409);
      assert.match(await result.text(), /user has control/i);
    }
    await page.waitForTimeout(650);
    await page.reload();
    assert.equal(await page.locator("main").getAttribute("data-queued-effects"), "0");
    const handedBack = await post("/control", { action: "release" });
    const after = await handedBack.json() as { epoch: unknown; needsSnapshot: boolean; control: { mode: string } };
    assert.equal(after.control.mode, "shared");
    assert.equal(after.needsSnapshot, true);
    assert.notDeepEqual(after.epoch, before.epoch);
    assert.equal((await post("/agent-reservation", before.epoch)).status, 409);
    const freshGrant = await post("/agent-reservation", after.epoch);
    const { id } = await freshGrant.json() as { id: string };
    assert.equal((await post("/agent-action", { id, toolName: "browser_snapshot", input: { depth: 3 } })).status, 200);
    const refreshed = await coordinate("/control").then((response) => response.json()) as { epoch: unknown; needsSnapshot: boolean };
    assert.equal(refreshed.needsSnapshot, false);
    const newActionGrant = await post("/agent-reservation", refreshed.epoch);
    const newAction = await newActionGrant.json() as { id: string };
    assert.equal((await post("/agent-action", {
      id: newAction.id, toolName: "browser_mouse_wheel", input: { deltaX: 0, deltaY: 7 },
    })).status, 200);
    assert.deepEqual(deniedBrowser, []);
    const lostGrant = await post("/agent-reservation", refreshed.epoch);
    assert.equal(lostGrant.status, 201);
    const lost = await lostGrant.json() as { id: string };
    const lostResult = await post("/agent-action", {
      id: lost.id, toolName: "browser_mouse_wheel", input: { deltaX: 0, deltaY: 1477 },
    });
    assert.equal(lostResult.status, 425);
    const fenced = await coordinate("/control").then((response) => response.json()) as { epoch: unknown };
    assert.equal((await post("/agent-reservation", fenced.epoch)).status, 409);
    assert.equal((await post("/control", { action: "claim", minutes: 1 })).status, 409);
    assert.equal((await coordinate("/frame")).status, 423);
    const cancelLost = () => coordinate(`/agent-action?id=${lost.id}`, { method: "DELETE" });
    assert.equal((await cancelLost()).status, 409);
    const unsupported = await coordinate("/session", { method: "DELETE" });
    assert.equal(unsupported.status, 409);
    assert.match(await unsupported.text(), /still paused/);
    assert.equal((await cancelLost()).status, 409, "an unsupported upstream termination must preserve the fence");
    const lostTermination = await coordinate("/session", { method: "DELETE" });
    assert.equal(lostTermination.status, 409, "a lost termination reply must preserve the fence");
    const liveContext = await coordinate("/session", { method: "DELETE" });
    assert.equal(liveContext.status, 409, "a retired session ID alone cannot clear the fence");
    assert.equal((await cancelLost()).status, 409);
    assert.equal((await fetch(upstreamOrigin + "/fixture-dispose-context", { method: "POST" })).status, 204);
    const recovered = await coordinate("/session", { method: "DELETE" });
    assert.equal(recovered.status, 200);
    assert.deepEqual(await recovered.json(), { notice: "The browser lost track of an action and was restarted." });
    assert.equal((await cancelLost()).status, 204);
    const health = await fetch(`http://127.0.0.1:${brokerPort}/healthz`).then((response) => response.json()) as { sessions: number };
    assert.equal(health.sessions, 0, "recovery must release the old upstream slot");
    assert.equal((await post("/control", { action: "claim", minutes: 1 })).status, 200);
    const newLease = await post("/control", { action: "release" }).then((response) => response.json()) as { epoch: unknown };
    const grantNew = async () => (await post("/agent-reservation", newLease.epoch)).json() as Promise<{ id: string }>;
    const needsFresh = await grantNew();
    const stale = await post("/agent-action", { id: needsFresh.id, toolName: "browser_mouse_wheel", input: { deltaX: 0, deltaY: 7 } });
    assert.equal(stale.status, 409);
    assert.match(await stale.text(), /fresh snapshot/i);
    const freshSnapshot = await grantNew();
    assert.equal((await post("/agent-action", { id: freshSnapshot.id, toolName: "browser_snapshot", input: {} })).status, 200);
    console.log("Guarded Chromium takeover and upstream disconnect/reconnect checks passed.");
  } finally {
    await browser.close();
    await browserProxy.close();
  }

  const deniedCoordination = await fetch(`${coordinationUrl}/receipt?actionId=${firstReceipt.id}`);
  assert.equal(deniedCoordination.status, 401, "coordination endpoints require the signed session ticket");
  const deniedStream = await fetch(`${coordinationUrl}/stream`);
  assert.equal(deniedStream.status, 401, "frame streams require the signed session ticket");
  await client.disconnect();

  const unauthorized = new MCPClient({
    id: "fusion-browser-broker-unauthorized-test-client",
    servers: { mcp_browser: { url: new URL(`http://127.0.0.1:${brokerPort}/mcp`) } },
  });
  const denied = await unauthorized.listToolsWithErrors();
  assert.ok(denied.errors.mcp_browser, "broker should reject requests without a signed runtime ticket");
  await unauthorized.disconnect().catch(() => undefined);

  console.log("browser session broker integration tests passed");
}
