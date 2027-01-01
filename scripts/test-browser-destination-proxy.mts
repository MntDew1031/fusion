import assert from "node:assert/strict";
import { createServer, request as httpRequest, type IncomingMessage } from "node:http";
import { connect, createServer as createTcpServer, type AddressInfo, type Socket } from "node:net";
import { test } from "node:test";
import { explainRefusedConnection } from "../src/lib/browser-tool-result";
import { connectToAny, createDestinationProxy, type DestinationProxyOptions } from "../browser-broker/destination-proxy";

// Made-up names and local servers only. `connect` stands in for the internet: a public address leads to the local site.
const PUBLIC = "93.184.215.14", PUBLIC6 = "2606:4700::1111";
const site = createServer({ maxHeaderSize: 131_072 }, (request, response) => {
  seen.push(request);
  if (request.url === "/login") return void response.writeHead(302, { location: "/home", "set-cookie": ["a=1; HttpOnly", "b=2"] }).end();
  if (request.url === "/big") { response.writeHead(200, { "content-type": "application/octet-stream" }); for (let i = 0; i < 64; i++) response.write(Buffer.alloc(65_536, i)); return void response.end(); }
  if (request.method === "POST") { const parts: Buffer[] = []; request.on("data", (part) => parts.push(part)).on("end", () => response.end(Buffer.concat(parts))); return; }
  response.setHeader("connection", "x-private-hop"); response.setHeader("x-private-hop", "1");
  response.end("SITE");
});
const seen: IncomingMessage[] = [];
const echo = createTcpServer((socket) => socket.on("error", () => undefined).pipe(socket));
await Promise.all([site, echo].map((server) => new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve))));
const sitePort = (site.address() as AddressInfo).port, echoPort = (echo.address() as AddressInfo).port;

const names: Record<string, string[]> = {
  "site.example": [PUBLIC], "both.example": [PUBLIC6, PUBLIC], "inside.example": ["127.0.0.1"], localhost: ["::1", "127.0.0.1"], "home.example": ["192.168.50.20"],
  "mixed.example": [PUBLIC, "10.0.0.4"], "six.example": ["fd00::9", PUBLIC], "mapped.example": ["::ffff:10.0.0.4"], "metadata.example": ["169.254.169.254"],
  "own.example": ["203.1.1.5"], "zone.example": ["fe80::1%en0"], "broken.example": ["not-an-address"], "nas.local": ["192.168.50.30"],
};
async function withProxy(options: Partial<DestinationProxyOptions>, run: (proxy: { port: number; dialed: string[]; looked: string[]; open(): number }) => Promise<void>) {
  const dialed: string[] = [], looked: string[] = [];
  const proxy = createDestinationProxy({
    lookup: async (name) => { looked.push(name); if (!names[name]) throw new Error("ENOTFOUND"); return names[name]; },
    ownAddresses: () => ["10.20.0.7", "203.1.1.5", "2a00:1:2::5"],
    connect: (addresses, port) => { dialed.push(`${addresses.join(",")}:${port}`); return connect(port === 443 || port === 8443 ? echoPort : sitePort, "127.0.0.1"); },
    ...options,
  });
  await new Promise<void>((resolve) => proxy.listen(0, "127.0.0.1", resolve));
  const open = () => { let count = 0; proxy.getConnections((_error, value) => { count = value; }); return count; };
  try { await run({ port: (proxy.address() as AddressInfo).port, dialed, looked, open }); }
  finally { proxy.closeAllConnections(); for (const socket of sockets.splice(0)) socket.destroy(); await new Promise((resolve) => proxy.close(resolve)); }
}
const sockets: Socket[] = [];
const get = (port: number, url: string, init: { method?: string; headers?: Record<string, string>; body?: string } = {}) => new Promise<{ status: number; headers: IncomingMessage["headers"]; body: Buffer }>((resolve, reject) => {
  const request = httpRequest({ host: "127.0.0.1", port, path: url, method: init.method, agent: false, headers: { host: "wrong.example", "proxy-connection": "keep-alive", ...init.headers } }, (response) => {
    const parts: Buffer[] = []; response.on("data", (part) => parts.push(part)).on("end", () => resolve({ status: response.statusCode!, headers: response.headers, body: Buffer.concat(parts) })).on("error", reject);
  });
  request.on("error", reject).end(init.body);
});
const raw = (port: number, text: string) => new Promise<{ socket: Socket; answer: string }>((resolve, reject) => {
  const socket = connect(port, "127.0.0.1", () => socket.write(text)); sockets.push(socket);
  let answer = ""; socket.on("error", reject).on("close", () => resolve({ socket, answer }));
  socket.on("data", (part) => { answer += part.toString("latin1"); if (answer.includes("\r\n\r\n")) resolve({ socket, answer }); });
});
const tunnel = (port: number, target: string) => raw(port, `CONNECT ${target} HTTP/1.1\r\nHost: ${target}\r\n\r\n`);

test("ordinary pages, sign-in redirects, uploads and downloads pass through", () => withProxy({}, async ({ port, dialed, looked }) => {
  seen.length = 0;
  const page = await get(port, "http://site.example/");
  assert.deepEqual([page.status, page.body.toString()], [200, "SITE"]);
  assert.equal(seen[0].headers.host, "site.example", "the host comes from the address, not from the sender");
  assert.equal(seen[0].headers["proxy-connection"], undefined);
  assert.equal(page.headers["x-private-hop"], undefined);
  const login = await get(port, "http://site.example/login");
  assert.deepEqual([login.status, login.headers.location, login.headers["set-cookie"]], [302, "/home", ["a=1; HttpOnly", "b=2"]]);
  assert.equal((await get(port, "http://site.example/post", { method: "POST", body: "hello", headers: { "transfer-encoding": "chunked" } })).body.toString(), "hello");
  assert.equal((await get(port, "http://site.example/big")).body.byteLength, 64 * 65_536);
  assert.equal((await get(port, `http://${PUBLIC}/`)).status, 200);
  assert.equal((await get(port, "http://both.example:8080/")).status, 200);
  assert.deepEqual(dialed, [...Array(5).fill(`${PUBLIC}:80`), `${PUBLIC6},${PUBLIC}:8080`]);
  assert.equal(looked.filter((name) => name === "site.example").length, 4, "one lookup for each connection");
}));

test("HTTPS and WebSocket tunnels work on any port of a public address", () => withProxy({}, async ({ port, dialed }) => {
  for (const target of ["site.example:443", "site.example:8443", `[${PUBLIC6}]:443`]) {
    const { socket, answer } = await tunnel(port, target);
    assert.match(answer, /^HTTP\/1\.1 200 /);
    const reply = new Promise<string>((resolve) => socket.once("data", (part) => resolve(part.toString())));
    socket.write("ping");
    assert.equal(await reply, "ping");
  }
  assert.deepEqual(dialed, [`${PUBLIC}:443`, `${PUBLIC}:8443`, `${PUBLIC6}:443`]);
}));

const refused = [
  "127.0.0.1", "127.9.9.9", "localhost", "a.localhost", "[::1]", "[::ffff:127.0.0.1]", "0.0.0.0", "[::]", "10.0.0.4", "192.168.50.1", "169.254.169.254", "[fd00::1]",
  "inside.example", "home.example", "mixed.example", "six.example", "mapped.example", "metadata.example", "zone.example", "broken.example", "nas.local",
  "own.example", "203.1.1.5", "[2a00:1:2::5]", "10.20.0.7",
];
test("private and own destinations are refused on every port, before any connection", () => withProxy({}, async ({ port, dialed }) => {
  for (const host of refused) for (const number of [80, 443, 8931, 8932, 9222, port, 50_000]) {
    const page = await get(port, `http://${host}:${number}/json/list`);
    assert.equal(page.status, 403, `${host}:${number}`);
    assert.match(page.body.toString(), /FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST/);
    assert.ok(!page.body.toString().includes(host.replace(/[[\]]/g, "")) && page.headers["access-control-allow-origin"] === undefined);
    assert.match((await tunnel(port, `${host}:${number}`)).answer, /^HTTP\/1\.1 403 /, `CONNECT ${host}:${number}`);
  }
  assert.deepEqual(dialed, []);
}));

test("a name is checked again for every connection", async () => {
  const answers = [[PUBLIC], ["127.0.0.1"], [PUBLIC]];
  await withProxy({ lookup: async () => answers.shift()! }, async ({ port, dialed }) => {
    assert.deepEqual([(await get(port, "http://change.example/")).status, (await get(port, "http://change.example/")).status, (await get(port, "http://change.example/")).status], [200, 403, 200]);
    assert.deepEqual(dialed, [`${PUBLIC}:80`, `${PUBLIC}:80`]);
  });
});

test("the real connection uses the checked addresses and no second lookup", async () => {
  // 127.0.0.2 does not answer on a Mac and has no listener elsewhere, so the second checked address is used.
  const socket = connectToAny(["127.0.0.2", "127.0.0.1"], echoPort); sockets.push(socket);
  await new Promise<void>((resolve, reject) => socket.once("connect", resolve).once("error", reject));
  assert.equal(socket.remoteAddress, "127.0.0.1");
  socket.destroy();
});

test("the exception list opens named private hosts, never the browser's own addresses", async () => {
  process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST = "home.example,nas.local:8080,10.0.0.4,localhost,127.0.0.1,inside.example,own.example,10.20.0.7,[::1]:9222,mapped.example,0.0.0.0,metadata.example";
  try {
    await withProxy({}, async ({ port, dialed }) => {
      for (const [host, status] of [
        ["home.example", 200], ["nas.local:8080", 200], ["nas.local", 403], ["10.0.0.4", 200], ["192.168.50.20", 403], ["metadata.example", 200],
        ["localhost:9222", 403], ["127.0.0.1:9222", 403], ["inside.example:9222", 403], ["own.example", 403], ["10.20.0.7:8932", 403], ["[::1]:9222", 403], ["mapped.example", 403], ["0.0.0.0", 403],
      ] as const) assert.equal((await get(port, `http://${host}/`)).status, status, host);
      assert.deepEqual(dialed, ["192.168.50.20:80", "192.168.50.30:8080", "10.0.0.4:80", "169.254.169.254:80"]);
    });
  } finally { delete process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST; }
});

test("other requests are refused", () => withProxy({}, async ({ port, dialed }) => {
  for (const url of ["/", "/json/list", "https://site.example/", "ftp://site.example/", "file:///etc/hosts", "http://user:pass@site.example/", "*"]) assert.ok([400, 403].includes((await get(port, url)).status), url);
  for (const target of ["site.example", "site.example:0", "site.example:99999", "user@site.example:443", "site.example:443/path", ":443"]) assert.match((await tunnel(port, target)).answer, /^HTTP\/1\.1 40[03] /, target);
  assert.match((await raw(port, "GET http://site.example/ HTTP/1.1\r\nHost: site.example\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")).answer, /^HTTP\/1\.1 400 /, "WebSockets use CONNECT");
  assert.deepEqual(dialed, []);
  assert.equal((await get(port, "/healthz")).status, 200);
  assert.equal((await get(port, "http://unknown.example/")).status, 502);
  assert.match((await tunnel(port, "unknown.example:443")).answer, /^HTTP\/1\.1 502 /);
}));

test("header size, idle time, connect time and open connections are limited", async () => {
  await withProxy({ idleMs: 150, connectMs: 150, maxConnections: 3 }, async ({ port }) => {
    assert.equal((await get(port, "http://site.example/", { headers: { cookie: "x".repeat(40_000) } })).status, 200);
    assert.match((await raw(port, `GET http://site.example/ HTTP/1.1\r\nHost: a\r\nX: ${"x".repeat(80_000)}\r\n\r\n`)).answer, /^HTTP\/1\.1 431 /);
    const { socket } = await tunnel(port, "site.example:443");
    await new Promise((resolve) => socket.once("close", resolve));
    const held = await Promise.all([1, 2, 3].map(() => tunnel(port, "site.example:443")));
    const extra = connect(port, "127.0.0.1"); sockets.push(extra); extra.on("error", () => undefined).resume();
    await new Promise((resolve) => extra.once("close", resolve));
    for (const { socket: each } of held) each.destroy();
  });
  const silent = new (await import("node:net")).Socket();
  await withProxy({ connectMs: 100, connect: () => silent }, async ({ port }) => assert.equal((await get(port, "http://site.example/")).status, 502));
  await withProxy({ connectMs: 100, lookup: () => new Promise(() => undefined) }, async ({ port }) => assert.equal((await get(port, "http://site.example/")).status, 502));
});

test("a refused HTTPS site is explained in the tool result", () => {
  const failed = (text: string) => explainRefusedConnection({ isError: true, content: [{ type: "text", text }] }).content.length;
  assert.equal(failed("page.goto: net::ERR_TUNNEL_CONNECTION_FAILED at https://home.example/"), 2);
  assert.equal(failed("page.goto: net::ERR_ABORTED"), 1);
  assert.equal(explainRefusedConnection({ content: [{ type: "text", text: "A page about ERR_TUNNEL_CONNECTION_FAILED" }] }).content.length, 1);
});

test.after(() => { site.closeAllConnections(); site.close(); echo.close(); });
