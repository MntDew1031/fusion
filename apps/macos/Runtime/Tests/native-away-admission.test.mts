import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import { connect, type Socket } from "node:net";
import test from "node:test";
import { createNativeAwayTransport, type NativeAwayTransportDependencies } from "../../../../src/mastra/native-away-transport";

// Build 305 admission: every check runs on the open socket before the request line.
// The network sources are injected, and every connection lands on a loopback fake.
const homeMAC = "02:11:22:33:44:55";
const otherMAC = "02:aa:bb:cc:dd:ee";
const fakeKey = "fixture-admission-key";
const tailLocal = "100.101.102.103";
const requestInit = { method: "POST", headers: { authorization: `Bearer ${fakeKey}` }, body: "fixture prompt" };

type Network = {
  interfaces?: Record<string, string[]>;
  local?: string;
  remote?: string;
  gateway?: () => { mac: string; networkInterface: string } | null;
  recheckMs?: number;
};

async function fixture(context: test.TestContext, hold = false) {
  const requests: { path: string; key: string | undefined }[] = [];
  let bytes = 0;
  const server: Server = createServer((request, response) => {
    requests.push({ path: request.url ?? "", key: request.headers.authorization });
    request.resume();
    if (hold && request.url?.endsWith("/chat/completions")) { response.writeHead(200); response.write("partial"); return; }
    response.setHeader("Content-Type", "application/json");
    response.end(JSON.stringify(request.url?.endsWith("/models") ? { data: [{ id: "fixture-model" }] } : { ok: true }));
  });
  server.on("connection", (socket) => socket.on("data", (chunk) => { bytes += chunk.length; }));
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  });
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return { port: address.port, requests, get bytes() { return bytes; } };
}

/** The cast keeps this file compiling against build 304, which ignores the new sources. */
function deps(network: Network, counter?: { connections: number }): NativeAwayTransportDependencies {
  return {
    readGateway: async () => network.gateway?.() ?? null,
    interfaces: () => network.interfaces ?? {},
    socketAddresses: () => ({ local: network.local, remote: network.remote }),
    recheckMs: network.recheckMs,
    resolve: async () => ["100.64.1.2"],
    connect: async (options: { port: number; signal: AbortSignal }) => new Promise<Socket>((resolve, reject) => {
      if (counter) counter.connections++;
      const socket = connect({ host: "127.0.0.1", port: options.port });
      const abort = () => socket.destroy(new Error("fixture cancelled"));
      options.signal.addEventListener("abort", abort, { once: true });
      socket.once("close", () => options.signal.removeEventListener("abort", abort));
      socket.once("error", reject);
      socket.once("connect", () => resolve(socket));
    }),
  } as unknown as NativeAwayTransportDependencies;
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 50));

test("RED 1: a Tailscale address reached through a non-Tailscale local address writes no bytes", async (context) => {
  const tail = await fixture(context);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps({
    interfaces: { en0: ["10.168.1.50"], utun4: [tailLocal, "fd7a:115c:a1e0::7"] }, local: "10.168.1.50", remote: "100.64.1.2",
  }));
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Tailscale isn't connected/);
  await settle();
  assert.equal(tail.bytes, 0);
  assert.deepEqual(tail.requests, []);
});

test("RED 2: Tailscale down sends nothing, opens no connection and reports the message", async (context) => {
  const tail = await fixture(context);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  const counter = { connections: 0 };
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps({
    interfaces: { lo0: ["127.0.0.1"], en0: ["10.168.1.50"], utun0: ["fe80::1"] }, local: "10.168.1.50", remote: "100.64.1.2",
  }, counter));
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), (error: unknown) => {
    assert.ok(error instanceof Error);
    assert.match(error.message, /Tailscale isn't connected/);
    assert.ok(!String(error).includes(fakeKey));
    return true;
  });
  await settle();
  assert.equal(counter.connections, 0);
  assert.equal(tail.bytes, 0);
});

test("a remote address outside the Tailscale ranges writes no bytes", async (context) => {
  const tail = await fixture(context);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps({
    interfaces: { utun4: [tailLocal, "fd7a:115c:a1e0::7"] }, local: tailLocal, remote: "10.168.1.146",
  }));
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Tailscale isn't connected/);
  await settle();
  assert.equal(tail.bytes, 0);
});

test("an admitted Tailscale socket asks for the model list without the key first", async (context) => {
  const tail = await fixture(context);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps({
    interfaces: { utun4: [tailLocal, "fd7a:115c:a1e0::7"] }, local: tailLocal, remote: "fd7a:115c:a1e0::1",
  }));
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.deepEqual(tail.requests, [
    { path: "/v1/models", key: undefined },
    { path: "/v1/chat/completions", key: `Bearer ${fakeKey}` },
  ]);
});

test("a home socket that leaves through another interface than the gateway's writes no bytes", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, deps({
    interfaces: { en0: ["10.168.1.50"], utun4: [tailLocal, "fd7a:115c:a1e0::7"] }, local: tailLocal,
    gateway: () => ({ mac: homeMAC, networkInterface: "en0" }),
  }));
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Away from home/);
  await settle();
  assert.equal(home.bytes, 0);
});

test("a home socket on the gateway's interface is admitted, and a changed gateway is not", async (context) => {
  const home = await fixture(context);
  const base = `http://127.0.0.1:${home.port}/v1`;
  let reads = 0;
  const network: Network = { interfaces: { en0: ["10.168.1.50"] }, local: "10.168.1.50",
    gateway: () => { reads++; return { mac: homeMAC, networkInterface: "en0" }; } };
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, deps(network));
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.ok(reads >= 2, "the gateway is read again on the open socket");
  const before = home.bytes;
  let later = 0;
  network.gateway = () => ({ mac: later++ === 0 ? homeMAC : otherMAC, networkInterface: "en0" });
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Away from home/);
  await settle();
  assert.equal(home.bytes, before);
});

test("a network change while a request is open cancels it and never resends the prompt", async (context) => {
  const tail = await fixture(context, true);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  const network: Network = { interfaces: { utun4: [tailLocal, "fd7a:115c:a1e0::7"] }, local: tailLocal, remote: "100.64.1.2", recheckMs: 20 };
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps(network));
  const response = await transport(`${base}/chat/completions`, requestInit);
  const reader = response.body!.getReader();
  await reader.read();
  network.interfaces = { en0: ["10.168.1.50"] };
  await assert.rejects(reader.read());
  await settle();
  assert.equal(tail.requests.filter((request) => request.path.endsWith("/chat/completions")).length, 1);
});

test("a model list that demands the key gets it only on an admitted socket", async (context) => {
  const requests: (string | undefined)[] = [];
  const server = createServer((request, response) => {
    requests.push(request.headers.authorization);
    request.resume();
    if (request.url?.endsWith("/models") && !request.headers.authorization) { response.writeHead(401); response.end(); return; }
    response.setHeader("Content-Type", "application/json");
    response.end(JSON.stringify(request.url?.endsWith("/models") ? { data: [{ id: "fixture-model" }] } : { ok: true }));
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(async () => { server.closeAllConnections(); await new Promise<void>((resolve) => server.close(() => resolve())); });
  const port = (server.address() as { port: number }).port;
  const base = `http://100.64.1.2:${port}/v1`;
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps({
    interfaces: { utun4: [tailLocal, "fd7a:115c:a1e0::7"] }, local: tailLocal, remote: "100.64.1.2",
  }));
  assert.equal((await transport(`${base}/chat/completions`, requestInit)).status, 200);
  assert.deepEqual(requests, [undefined, `Bearer ${fakeKey}`, `Bearer ${fakeKey}`]);
});

test("RED 6: a synthetic key through chat, a failure and a retry appears in no error or output", async (context) => {
  const key = "fz305redact7Qx9Lm2Kp4Vn8Wb3";
  const init = { method: "POST", headers: { authorization: `Bearer ${key}` }, body: "fixture prompt" };
  const written: string[] = [];
  const stdout = process.stdout.write.bind(process.stdout), stderr = process.stderr.write.bind(process.stderr);
  process.stdout.write = ((chunk: unknown, ...rest: unknown[]) => { written.push(String(chunk)); return (stdout as (...args: unknown[]) => boolean)(chunk, ...rest); }) as typeof process.stdout.write;
  process.stderr.write = ((chunk: unknown, ...rest: unknown[]) => { written.push(String(chunk)); return (stderr as (...args: unknown[]) => boolean)(chunk, ...rest); }) as typeof process.stderr.write;
  context.after(() => { process.stdout.write = stdout; process.stderr.write = stderr; });
  const tail = await fixture(context);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  const network: Network = { interfaces: { utun4: [tailLocal, "fd7a:115c:a1e0::7"] }, local: tailLocal, remote: "100.64.1.2" };
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps(network));
  const observed: string[] = [];
  const attempt = async () => {
    try { observed.push(JSON.stringify(await (await transport(`${base}/chat/completions`, init)).json())); }
    catch (error) {
      const failure = error as Error & { cause?: unknown; code?: unknown };
      observed.push(String(failure), failure.message, failure.stack ?? "", String(failure.cause), String(failure.code),
        JSON.stringify(failure, Object.getOwnPropertyNames(failure)));
    }
  };
  await attempt();                                         // chat succeeds
  network.interfaces = { en0: ["10.168.1.50"] };          // Tailscale drops: a failure
  await attempt();
  network.interfaces = { utun4: [tailLocal, "fd7a:115c:a1e0::7"] };             // and a retry succeeds
  await attempt();
  assert.equal(tail.requests.filter((request) => request.key === `Bearer ${key}`).length, 2, "the key-carrying requests did run");
  assert.ok(observed.some((text) => text.includes("Tailscale isn't connected")));
  for (const text of [...observed, ...written]) assert.ok(!text.includes(key), "the synthetic key appeared in an error or output");
});

test("another VPN with a 100.64.0.0/10 address on utun is not Tailscale", async (context) => {
  const tail = await fixture(context);
  const base = `http://100.64.1.2:${tail.port}/v1`;
  // A VPN such as WARP: utun with a CGNAT IPv4 address but no fd7a:115c:a1e0::/48 address.
  const transport = createNativeAwayTransport(base, "litellm", { path: "tailscale" }, deps({
    interfaces: { utun3: ["100.96.0.4", "fd01:5ca1:ab1e::4"] }, local: "100.96.0.4", remote: "100.64.1.2",
  }));
  await assert.rejects(transport(`${base}/chat/completions`, requestInit), /Tailscale isn't connected/);
  await settle();
  assert.equal(tail.bytes, 0);
});

test("an unreadable gateway while a home request is open cancels it", async (context) => {
  const home = await fixture(context, true);
  const base = `http://127.0.0.1:${home.port}/v1`;
  let readable = true;
  const network: Network = { interfaces: { lo0: ["127.0.0.1"] }, local: "127.0.0.1", recheckMs: 20,
    gateway: () => (readable ? { mac: homeMAC, networkInterface: "lo0" } : null) };
  const transport = createNativeAwayTransport(base, "litellm", { path: "home", gatewayMAC: homeMAC }, deps(network));
  const reader = (await transport(`${base}/chat/completions`, requestInit)).body!.getReader();
  await reader.read();
  readable = false;
  await assert.rejects(reader.read());
  assert.equal(home.requests.filter((request) => request.path.endsWith("/chat/completions")).length, 1);
});

test("a .local provider without a checked home route is refused before any lookup", async () => {
  const { createNativeProviderModel } = await import("../../../../src/mastra/native-model");
  assert.throws(() => createNativeProviderModel({ kind: "litellm", providerId: "litellm", modelId: "fixture-model",
    baseUrl: "http://node.local:4000/v1", apiKey: fakeKey } as never), /home network/);
});

test("recovery stays with the admitted generation peer and authorization", async (context) => {
  const { nativeAwayRecoveryTransport } = await import("../../../../src/mastra/native-away-transport");
  const endpoint = await fixture(context);
  const base = "http://100.64.1.2:" + endpoint.port + "/v1";
  const network: Network = { interfaces: { utun4: [tailLocal, "fd7a:115c:a1e0::7"] },
    local: tailLocal, remote: "100.64.1.2" };
  const transport = createNativeAwayTransport(base, "llamacpp", { path: "tailscale" }, deps(network));
  const initial = await transport(base + "/chat/completions", requestInit);
  const reattach = nativeAwayRecoveryTransport(initial);
  assert(reattach);
  await initial.body?.cancel();
  const endpointPath = base + "/chat/completions/fixture-run/stream";
  const init = { method: "GET", headers: { "last-event-id": "5", ...requestInit.headers } };
  await assert.rejects(reattach(endpointPath, { method: "GET", headers: { "last-event-id": "5" } }));
  network.remote = "100.64.1.3";
  await assert.rejects(reattach(endpointPath, init), /peer changed/);
  network.remote = "100.64.1.2";
  const readback = await reattach(endpointPath, init);
  assert.equal(readback.status, 200);
  await readback.body?.cancel();
  assert.deepEqual(endpoint.requests.map(request => request.path), [
    "/v1/models", "/v1/chat/completions", "/v1/chat/completions/fixture-run/stream",
  ]);
});
