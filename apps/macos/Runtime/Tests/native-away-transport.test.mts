import assert from "node:assert/strict";
import { chmod, mkdtemp, rm, writeFile } from "node:fs/promises";
import { createServer, type Server, type ServerResponse } from "node:http";
import { connect, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { createNativeAwayTransport, nativeGatewayRecordFromHelper, type NativeAwayTransportDependencies, type NativeModelRouteDiagnostic } from "../../../../src/mastra/native-away-transport";
import { nativeFailureDiagnostic } from "../diagnostics";

const homeMAC = "02:11:22:33:44:55";
const otherMAC = "02:aa:bb:cc:dd:ee";
const fakeKey = "fixture-away-key";

async function fixture(context: test.TestContext, receive?: (path: string, socket: Socket, response: ServerResponse) => boolean | void) {
  const requests: { path: string; key: string | undefined; body: string }[] = [];
  let bytes = 0;
  const server: Server = createServer(async (request, response) => {
    let body = "";
    for await (const chunk of request) body += chunk;
    const path = request.url ?? "";
    requests.push({ path, key: request.headers.authorization, body });
    if (receive?.(path, request.socket, response) === false) return;
    if (request.socket.destroyed) return;
    response.setHeader("Content-Type", "application/json");
    response.end(JSON.stringify(path.endsWith("/models") ? { data: [{ id: "fixture-model" }] } : { ok: true }));
  });
  server.on("connection", (socket) => socket.on("data", (chunk) => { bytes += chunk.length; }));
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  });
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return { server, port: address.port, requests, get bytes() { return bytes; } };
}

const requestInit = { method: "POST", headers: { authorization: `Bearer ${fakeKey}` }, body: "fixture prompt" };
// Build 305: the gateway source also names the gateway's interface, and each socket is
// checked against the interface list. Loopback fakes stand in for both networks, so the
// home interface is lo0 and the logical Tailscale socket reports synthetic addresses.
const tailLocal = "100.101.102.103";
const deps = (readGateway: () => Promise<string | null>): NativeAwayTransportDependencies => ({
  readGateway: async () => { const mac = await readGateway(); return mac ? { mac, networkInterface: "lo0" } : null; },
  interfaces: () => ({ lo0: ["127.0.0.1"], utun4: [tailLocal, "fd7a:115c:a1e0::7"] }),
  socketAddresses: (socket) => socket.remotePort !== undefined && tailPorts.has(socket.remotePort)
    ? { local: tailLocal, remote: "100.64.1.2" } : { local: socket.localAddress, remote: socket.remoteAddress },
  resolve: async () => ["100.64.1.2"],
  connect: async (options) => new Promise((resolve, reject) => {
    // Logical Tailscale endpoints map exclusively to this test's loopback server.
    const socket = connect({ host: "127.0.0.1", port: options.port });
    const abort = () => socket.destroy(new Error("fixture cancelled"));
    options.signal.addEventListener("abort", abort, { once: true });
    socket.once("close", () => options.signal.removeEventListener("abort", abort));
    socket.once("error", reject);
    socket.once("connect", () => resolve(socket));
  }),
});
const tailPorts = new Set<number>();
const tailFixture = async (context: test.TestContext, receive?: Parameters<typeof fixture>[1]) => {
  const server = await fixture(context, receive);
  tailPorts.add(server.port);
  return server;
};

test("direct localhost tries both validated address families before writing one request", async (context) => {
  const server = await fixture(context);
  const base = `http://localhost:${server.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", undefined, {
    resolve: async () => ["::1", "127.0.0.1"],
  });
  const response = await transport(`${base}/chat/completions`, requestInit);
  assert.equal(response.status, 200);
  await response.json();
  assert.equal(server.requests.length, 1);
});

test("direct localhost refuses a public DNS answer before connecting", async (context) => {
  const server = await fixture(context);
  const base = `http://localhost:${server.port}/v1`;
  let connections = 0;
  const transport = createNativeAwayTransport(base, "litellm", undefined, {
    resolve: async () => ["127.0.0.1", "192.0.2.4"],
    connect: async () => { connections++; throw new Error("unexpected connection"); },
  });
  await assert.rejects(transport(`${base}/chat/completions`, requestInit));
  assert.equal(connections, 0);
  assert.equal(server.bytes, 0);
});

test("direct HTTPS preserves certificate rejection without sending or retrying", async context => {
  const server = await fixture(context);
  const base = `https://127.0.0.1:${server.port}/v1`;
  let dials = 0;
  const transport = createNativeAwayTransport(base, "litellm", undefined, {
    connect: async () => {
      dials++;
      throw Object.assign(new Error("Synthetic certificate details"), { code: "ERR_TLS_CERT_ALTNAME_INVALID" });
    },
  });
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), error => {
    const diagnostic = nativeFailureDiagnostic(error);
    assert.equal(diagnostic.code, "provider-secure-connection");
    assert.equal(diagnostic.provider, undefined);
    return true;
  });
  assert.equal(dials, 1);
  assert.equal(server.bytes, 0);
});

test("different router MAC admits no home connection, request bytes or key", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  let connections = 0;
  const injected = deps(async () => otherMAC);
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, {
    ...injected, connect: async (options) => { connections++; return injected.connect!(options); },
  });
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Away from home/);
  assert.equal(connections, 0);
  assert.equal(home.bytes, 0);
  assert.deepEqual(home.requests, []);
});

test("saved router MAC uses home and checks again before writing", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  let reads = 0;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, deps(async () => { reads++; return homeMAC; }));
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.ok(reads >= 2, "the gateway is read before connecting and again on the open socket");
  assert.equal(home.requests[0].key, `Bearer ${fakeKey}`);
  assert.equal(home.requests[0].body, "fixture prompt");
});

test("each multi-round model request reports a bounded route decision, including refusal", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  let current = homeMAC, reads = 0;
  const decisions: NativeModelRouteDiagnostic[] = [];
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, {
    ...deps(async () => { reads++; return current; }),
    reportRoute: async (decision) => { decisions.push(decision); },
  });
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  current = otherMAC;
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Away from home/);
  assert.ok(reads >= 5, "gateway admission must run again for the later model request");
  assert.deepEqual(decisions, [
    { path: "Home", trigger: "saved-home" },
    { path: "Home", trigger: "saved-home" },
    { path: "Unavailable", trigger: "home-gateway-unavailable" },
  ]);
  assert.ok(!JSON.stringify(decisions).includes(homeMAC));
  assert.ok(!JSON.stringify(decisions).includes(fakeKey));
  assert.equal(home.requests.length, 2);
});

test("router changes after connect: no HTTP bytes or key are written", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  let reads = 0;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, deps(async () => ++reads === 1 ? homeMAC : otherMAC));
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Away from home/);
  assert.equal(home.bytes, 0);
  assert.deepEqual(home.requests, []);
});

test("Tailscale connects and verifies model list before sending the prompt", async (context) => {
  const tail = await tailFixture(context);
  const base = `http://node.example.ts.net:${tail.port}/v1`;
  const observedHosts: string[] = [];
  const injected = deps(async () => null);
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, {
    ...injected, connect: async (options) => { observedHosts.push(options.host); return injected.connect!(options); },
  });
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.deepEqual(tail.requests.map((request) => request.path), ["/v1/models", "/v1/chat/completions"]);
  assert.deepEqual(observedHosts, ["100.64.1.2", "100.64.1.2"]);
  // The readiness model list goes out without the key; only the admitted chat request carries it.
  assert.deepEqual(tail.requests.map((request) => request.key), [undefined, `Bearer ${fakeKey}`]);
});

test("failed connection before writes switches once to Tailscale and never back home", async (context) => {
  const home = await fixture(context), tail = await tailFixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const fallback = `http://100.64.1.2:${tail.port}/v1`;
  let current = homeMAC, homeAttempts = 0;
  const injected = deps(async () => current);
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC, fallbackBaseURL: fallback }, {
    ...injected, connect: async (options) => {
      if (options.port === home.port) { homeAttempts++; current = otherMAC; throw new Error("fixture refused"); }
      return injected.connect!(options);
    },
  });
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.equal(homeAttempts, 1);
  assert.equal(home.bytes, 0);
  assert.deepEqual(tail.requests.map((request) => request.path), ["/v1/models", "/v1/chat/completions", "/v1/chat/completions"]);
});

test("network changes after prompt bytes: failure never replays to another address", async (context) => {
  let current = homeMAC;
  const home = await fixture(context, (_path, socket) => { current = otherMAC; socket.destroy(); });
  const tail = await tailFixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC, fallbackBaseURL: `http://100.64.1.2:${tail.port}/v1` }, deps(async () => current));
  await assert.rejects(transport(`${base}/chat/completions`, requestInit));
  assert.equal(home.requests.length, 1);
  assert.equal(tail.bytes, 0);
});

test("Tailscale DNS cannot direct credentials to a public or home address", async () => {
  let connections = 0;
  const transport = createNativeAwayTransport("http://node.ts.net:8080/v1", "litellm", { path: "tailscale" }, {
    ...deps(async () => null), resolve: async () => ["8.8.8.8"],
    connect: async () => { connections++; throw new Error("must not connect"); },
  });
  await assert.rejects(transport("http://node.ts.net:8080/v1/chat/completions", requestInit));
  assert.equal(connections, 0);
});

test("transport rejects changed destinations and exposes only safe error messages", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, {
    ...deps(async () => homeMAC), connect: async () => { throw new Error(`secret ${fakeKey}`); },
  });
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), (error: unknown) => {
    assert.ok(error instanceof Error);
    assert.ok(!String(error).includes(fakeKey));
    assert.equal(error.cause, undefined);
    return true;
  });
  await assert.rejects(transport("http://127.0.0.1:1/v1/chat/completions", requestInit));
  assert.equal(home.bytes, 0);
});

test("local-name legacy route pins private DNS and rejects public DNS", async (context) => {
  const local = await fixture(context);
  const base = `http://node.local:${local.port}/v1`;
  let resolves = 0;
  const transport = createNativeAwayTransport(base, "litellm", { path: "local-name" }, {
    ...deps(async () => { throw new Error("must not inspect home state"); }),
    resolve: async () => ++resolves === 1 ? ["10.2.3.4"] : ["8.8.8.8"],
  });
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  await assert.rejects(transport(`${base}/chat/completions`, requestInit));
  assert.equal(local.requests.length, 1);
});

test("default connector directly uses the selected loopback socket", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, { readGateway: async () => ({ mac: homeMAC, networkInterface: "lo0" }), interfaces: () => ({ lo0: ["127.0.0.1"] }) });
  assert.deepEqual(await (await transport(`${base}/chat/completions`, requestInit)).json(), { ok: true });
  assert.equal(home.requests[0].key, `Bearer ${fakeKey}`);
});

test("a refused first Home connection warms up and delivers one prompt on the same loopback endpoint", { timeout: 5_000 }, async (context) => {
  const home = await fixture(context);
  await new Promise<void>(resolve => home.server.close(() => resolve()));
  const base = `http://127.0.0.1:${home.port}/v1`;
  let gatewayChecks = 0;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, {
    interfaces: () => ({ lo0: ["127.0.0.1"] }),
    readGateway: async () => {
      if (++gatewayChecks === 2) {
        // Only the retry's fresh admission check begins listening. The first
        // real loopback dial had no listener and could send no HTTP bytes.
        await new Promise<void>(resolve => home.server.listen(home.port, "127.0.0.1", resolve));
      }
      return { mac: homeMAC, networkInterface: "lo0" };
    },
  });
  const response = await transport(`${base}/chat/completions`, requestInit);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ok: true });
  assert.equal(gatewayChecks, 3);
  assert.deepEqual(home.requests, [{
    path: "/v1/chat/completions", key: `Bearer ${fakeKey}`, body: "fixture prompt",
  }]);
});

test("74X Home retries three connect failures before delivering a single POST", { timeout: 8_000 }, async context => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const errors = ["EHOSTUNREACH", "ENETUNREACH", "EADDRNOTAVAIL"];
  let connections = 0;
  let gatewayChecks = 0;
  const injected = deps(async () => { gatewayChecks++; return homeMAC; });
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, {
    ...injected,
    connect: async options => {
      const code = errors[connections++];
      assert.equal(home.bytes, 0);
      if (code) throw Object.assign(new Error("fixture connect failed"), { code, syscall: "connect" });
      return injected.connect!(options);
    },
  });
  assert.deepEqual(await (await transport(`${base}/chat/completions`, requestInit)).json(), { ok: true });
  assert.equal(connections, 4);
  assert.equal(gatewayChecks, 5, "each retry and the connected socket require home admission");
  assert.deepEqual(home.requests, [{
    path: "/v1/chat/completions", key: `Bearer ${fakeKey}`, body: "fixture prompt",
  }]);
});

test("74X retry can be cancelled during the connect wait", { timeout: 3_000 }, async context => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const stop = new AbortController();
  let connections = 0;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, {
    ...deps(async () => homeMAC),
    connect: async () => {
      connections++;
      setImmediate(() => stop.abort());
      throw Object.assign(new Error("fixture connect failed"), { code: "EHOSTUNREACH", syscall: "connect" });
    },
  });
  await assert.rejects(transport(`${base}/chat/completions`, { ...requestInit, signal: stop.signal }));
  assert.equal(stop.signal.aborted, true);
  assert.equal(connections, 1);
  assert.equal(home.bytes, 0);
});

test("74X a socket loss after the POST arrived gets no retry or fabricated connect errno", async context => {
  const home = await fixture(context, (_path, socket) => { socket.destroy(); return false; });
  const base = `http://127.0.0.1:${home.port}/v1`;
  let connections = 0;
  const injected = deps(async () => homeMAC);
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, {
    ...injected,
    connect: async options => { connections++; return injected.connect!(options); },
  });
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), error => {
    const failure = nativeFailureDiagnostic(error);
    assert.equal(failure.code, "provider-unreachable");
    assert.equal(failure.provider?.transportCode, undefined);
    return true;
  });
  assert.equal(connections, 1);
  assert.equal(home.requests.length, 1);
  assert.equal(home.requests[0].body, "fixture prompt");
});

test("a simultaneous fallback cannot reuse a home socket with Tailscale credentials", async (context) => {
  const home = await fixture(context), tail = await tailFixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  let current = homeMAC, attempts = 0;
  let started!: () => void, release!: () => void;
  const connected = new Promise<void>((resolve) => { started = resolve; });
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const injected = deps(async () => current);
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC, fallbackBaseURL: `http://100.64.1.2:${tail.port}/v1` }, {
    ...injected, connect: async (options) => {
      if (options.port !== home.port) return injected.connect!(options);
      if (++attempts > 1) { current = otherMAC; throw new Error("fixture refused"); }
      const socket = await injected.connect!(options);
      started();
      await gate;
      return socket;
    },
  });
  const first = transport(`${base}/chat/completions`, requestInit).catch((error: unknown) => error);
  await connected;
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  current = homeMAC;
  release();
  assert.ok(await first instanceof Error);
  assert.equal(home.bytes, 0);
  assert.equal(tail.requests.filter((request) => request.path.endsWith("chat/completions")).length, 1);
});

test("redirects and invalid model lists block the prompt", async (context) => {
  for (const redirect of [true, false]) {
    const tail = await tailFixture(context, (_path, _socket, response) => {
      response.statusCode = redirect ? 302 : 200;
      if (redirect) response.setHeader("location", "http://127.0.0.1:1/redirect");
      response.end('{"notModels":true}');
      return false;
    });
    const base = `http://100.64.1.2:${tail.port}/v1`;
    const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps(async () => null));
    await assert.rejects(transport(`${base}/chat/completions`, requestInit));
    assert.deepEqual(tail.requests.map((request) => request.path), ["/v1/models"]);
  }
});

test("Tailscale model-list verification has one three-second total deadline", async (context) => {
  const tail = await tailFixture(context, () => false);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps(async () => null));
  const started = performance.now();
  await assert.rejects(transport(`${base}/chat/completions`, requestInit));
  assert.ok(performance.now() - started < 3_600);
  assert.deepEqual(tail.requests.map((request) => request.path), ["/v1/models"]);
});

test("the bundled reader receives the saved identifier and returns only a validated interface", async (context) => {
  const directory = await mkdtemp(join(tmpdir(), "fusion-gateway-reader-"));
  const executable = join(directory, "FusionMac");
  const previous = process.env.FUSION_NATIVE_GATEWAY_READER;
  process.env.FUSION_NATIVE_GATEWAY_READER = executable;
  context.after(async () => {
    if (previous === undefined) delete process.env.FUSION_NATIVE_GATEWAY_READER;
    else process.env.FUSION_NATIVE_GATEWAY_READER = previous;
    await rm(directory, { recursive: true, force: true });
  });
  const script = async (body: string) => {
    await writeFile(executable, `#!/bin/sh\n[ "$1" = "--gateway-record" ] || exit 2\nIFS= read -r expected || exit 2\n[ "$expected" = "${homeMAC}" ] || exit 2\n${body}\n`);
    await chmod(executable, 0o700);
  };
  await script("printf 'en0\\n'");
  assert.deepEqual(await nativeGatewayRecordFromHelper(homeMAC), { mac: homeMAC, networkInterface: "en0" });
  await script("printf 'en0\\nen1\\n'");
  assert.equal(await nativeGatewayRecordFromHelper(homeMAC), null);
  await script("printf '../en0\\n'");
  assert.equal(await nativeGatewayRecordFromHelper(homeMAC), null);
  await script("exit 1");
  assert.equal(await nativeGatewayRecordFromHelper(homeMAC), null);
  delete process.env.FUSION_NATIVE_GATEWAY_READER;
  assert.equal(await nativeGatewayRecordFromHelper(homeMAC), null);
});

test("the default home transport rereads the bundled reader on the open socket", async (context) => {
  const home = await fixture(context);
  const directory = await mkdtemp(join(tmpdir(), "fusion-gateway-live-"));
  const executable = join(directory, "FusionMac");
  const marker = join(directory, "first-read");
  await writeFile(executable, `#!/bin/sh\n[ "$1" = "--gateway-record" ] || exit 2\nIFS= read -r expected || exit 2\n[ "$expected" = "${homeMAC}" ] || exit 2\nif [ -e "${marker}" ]; then printf 'en1\\n'; else touch "${marker}"; printf 'lo0\\n'; fi\n`);
  await chmod(executable, 0o700);
  const previous = process.env.FUSION_NATIVE_GATEWAY_READER;
  process.env.FUSION_NATIVE_GATEWAY_READER = executable;
  context.after(async () => {
    if (previous === undefined) delete process.env.FUSION_NATIVE_GATEWAY_READER;
    else process.env.FUSION_NATIVE_GATEWAY_READER = previous;
    await rm(directory, { recursive: true, force: true });
  });
  const base = `http://127.0.0.1:${home.port}/v1`;
  const injected = deps(async () => homeMAC);
  delete injected.readGateway;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, injected);
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Away from home/);
  assert.equal(home.bytes, 0);
  assert.deepEqual(home.requests, []);
});

test("a caller cannot mutate the admitted route to bypass the home check", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const route = { path: "home" as const, gatewayMAC: homeMAC };
  const transport = createNativeAwayTransport(base, "litellm", route, deps(async () => otherMAC));
  Object.assign(route, { path: "local-name", gatewayMAC: otherMAC });
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Away from home/);
  assert.equal(home.bytes, 0);
});
