// Real Chromium with the shipped network flags and the shipped proxy. Made-up names and local servers; nothing leaves this computer.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createSocket } from "node:dgram";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer, type RequestListener } from "node:http";
import { connect, type AddressInfo, type Socket } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { chromium, type Page } from "playwright";
import { chromiumNetworkArguments } from "../browser-broker/chromium-network.mjs";
import { createDestinationProxy } from "../browser-broker/destination-proxy";

const PUBLIC = "93.184.215.14";
const listen = async (handler: RequestListener) => { const server = createServer(handler); await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve)); return { server, port: (server.address() as AddressInfo).port }; };
const reached: string[] = []; let udp = 0, connections = 0, held = 0, most = 0, target = "";
const marker = await listen((request, response) => { reached.push(request.url!); response.setHeader("access-control-allow-origin", "*"); response.end("MARKER-PAGE"); });
marker.server.on("connection", () => { connections++; });
marker.server.on("upgrade", (request, socket) => { reached.push(`socket ${request.url}`); socket.destroy(); });
const datagram = createSocket("udp4").on("message", () => { udp++; }); await new Promise<void>((resolve) => datagram.bind(0, "127.0.0.1", resolve)); const udpPort = datagram.address().port;
const profile = await mkdtemp(path.join(tmpdir(), "fusion-browser-destinations-"));
let devtools = "";
const site = await listen((request, response) => {
  const to = (location: string) => void response.writeHead(302, { location }).end();
  const html = (body: string) => void response.writeHead(200, { "content-type": "text/html" }).end(`<!doctype html>${body}`);
  const url = new URL(request.url!, "http://site.example"), m = `127.0.0.1:${marker.port}`;
  if (url.pathname === "/to") return to(url.searchParams.get("url")!);
  if (url.pathname === "/link") return html(`<a id=go href="${url.searchParams.get("url")}">go</a>`);
  if (url.pathname === "/parts") return html(`<img src="http://${m}/img"><img src="http://localhost:${marker.port}/localhost"><img src="http://[::1]:${marker.port}/six"><iframe src="http://${m}/frame"></iframe><link rel=preconnect href="http://${m}">
    <script>window.results={};const note=(n,p)=>p.then(()=>results[n]="read",()=>results[n]="refused");
    note("fetch",fetch("http://${m}/fetch").then(r=>{if(!r.ok)throw 0}));note("list",fetch("http://127.0.0.1:${devtools}/json/list").then(r=>{if(!r.ok)throw 0}));
    for(const [n,a] of [["socket","ws://${m}/socket"],["debugger","ws://127.0.0.1:${devtools}/devtools/page/${target}"]])note(n,new Promise((y,f)=>{const s=new WebSocket(a);s.onopen=y;s.onerror=f}));
    navigator.sendBeacon("http://${m}/beacon","x");new Worker(URL.createObjectURL(new Blob(['fetch("http://${m}/worker")'])));
    try{new WebTransport("https://127.0.0.1:${udpPort}/").ready.catch(()=>{})}catch{}
    const c=new RTCPeerConnection({iceServers:[{urls:"stun:127.0.0.1:${udpPort}"},{urls:"turn:${m}?transport=tcp",username:"u",credential:"c"}]});c.createDataChannel("x");c.createOffer().then(o=>c.setLocalDescription(o))</script>`);
  if (url.pathname === "/login") { if (request.method === "POST") return void response.writeHead(303, { location: "/home", "set-cookie": "session=made-up; HttpOnly" }).end(); return html(`<form method=post><input name=user><button>Sign in</button></form>`); }
  if (url.pathname === "/home") return html(`<h1>${request.headers.cookie === "session=made-up" ? "Signed in" : "No session"}</h1>`);
  if (url.pathname === "/file") return void response.writeHead(200, { "content-disposition": "attachment; filename=report.bin" }).end(Buffer.alloc(3_000_000, 7));
  if (url.pathname === "/many") return html(`<script>Promise.all([...Array(60).keys()].map(i=>fetch("http://s"+i+".many.example/slow",{mode:"no-cors"}))).then(()=>document.title="all")</script>`);
  if (url.pathname === "/slow") { most = Math.max(most, ++held); return void setTimeout(() => { held--; response.end("ok"); }, 150); }
  return html(`<title>Private page of user B</title>`);
});
const dialed: string[] = [];
const names: Record<string, string> = { "site.example": PUBLIC, "inside.example": "127.0.0.1" };
// Chromium's own start-up requests get no address here, so they go nowhere.
const proxy = createDestinationProxy({
  lookup: async (name) => { const address = names[name] ?? (name.endsWith(".many.example") ? PUBLIC : undefined); if (!address) throw new Error("ENOTFOUND"); return [address]; },
  connect: (addresses, port): Socket => { dialed.push(addresses.join()); assert.deepEqual(addresses, [PUBLIC]); return connect(port === 80 ? site.port : 1, "127.0.0.1"); },
});
await new Promise<void>((resolve) => proxy.listen(0, "127.0.0.1", resolve));
const chrome = spawn(chromium.executablePath(), ["--headless=new", "--no-sandbox", "--disable-background-networking", "--disable-component-update", "--disable-extensions", "--disable-sync", "--no-first-run", "--use-mock-keychain",
  "--remote-debugging-port=0", "--remote-debugging-address=127.0.0.1", `--user-data-dir=${profile}`, ...chromiumNetworkArguments((proxy.address() as AddressInfo).port),
  // Chromium's own local-network protection is off, so only Fusion's protection is tested.
  // WebTransport exists on secure pages only.
  "--disable-features=LocalNetworkAccessChecks", "--unsafely-treat-insecure-origin-as-secure=http://site.example", "about:blank"], { stdio: "ignore" });
const ended = new Promise((resolve) => chrome.once("exit", resolve));
try {
  for (let i = 0; i < 150 && !devtools; i++) { devtools = (await readFile(path.join(profile, "DevToolsActivePort"), "utf8").catch(() => "")).split("\n")[0]; await new Promise((resolve) => setTimeout(resolve, 100)); }
  const browser = await chromium.connectOverCDP(`http://127.0.0.1:${devtools}`);
  const [userA, userB] = await Promise.all([1, 2].map(async () => (await browser.newContext({ acceptDownloads: true })).newPage()));
  await userB.goto("http://site.example/mail?secret=B-ONLY");
  const list = await (await fetch(`http://127.0.0.1:${devtools}/json/list`)).json() as { id: string; url: string }[];
  target = list.find(({ url }) => url.includes("B-ONLY"))!.id;
  assert.ok(target, "the other user's tab exists in the list that must stay hidden");

  const refused = async (label: string, open: (page: Page) => Promise<unknown>) => {
    await open(userA).catch(() => undefined);
    await userA.waitForLoadState().catch(() => undefined);
    const text = await userA.evaluate(() => document.body.innerText);
    assert.ok(!text.includes("B-ONLY") && !text.includes("MARKER-PAGE"), `${label}: ${text}`);
    assert.match(text, /Fusion did not open this address/, `${label}: ${text}`);
  };
  for (const host of ["127.0.0.1", "localhost", "[::1]", "[::ffff:127.0.0.1]", "inside.example"]) for (const address of [`http://${host}:${devtools}/json/list`, `http://${host}:${devtools}/json/close/${target}`, `http://${host}:${marker.port}/`, `http://${host}:8931/mcp`, `http://${host}:8932/healthz`]) {
    await refused(`typed ${address}`, (page) => page.goto(address));
    await refused(`redirect ${address}`, (page) => page.goto(`http://site.example/to?url=${encodeURIComponent(address)}`));
    await refused(`link ${address}`, async (page) => { await page.goto(`http://site.example/link?url=${encodeURIComponent(address)}`); await Promise.all([page.waitForURL((url) => url.hostname !== "site.example"), page.click("#go")]); });
  }
  await userA.goto("http://site.example/parts");
  await userA.waitForFunction(() => Object.keys((window as never as { results: object }).results).length === 4);
  await userA.waitForTimeout(1_500);
  assert.deepEqual(await userA.evaluate(() => (window as never as { results: object }).results), { fetch: "refused", list: "refused", socket: "refused", debugger: "refused" });
  const other = await userA.context().newPage();
  await assert.rejects(other.goto(`https://inside.example:${marker.port}/`), /ERR_TUNNEL_CONNECTION_FAILED/);
  assert.deepEqual([reached, connections, udp, userB.isClosed()], [[], 0, 0, false], "nothing reached a private server, also not by UDP");

  await userA.goto("http://site.example/login");
  await userA.fill("input", "made-up"); await userA.click("button"); await userA.waitForURL("**/home");
  assert.equal(await userA.textContent("h1"), "Signed in");
  await userB.goto("http://site.example/home");
  assert.equal(await userB.textContent("h1"), "No session");
  const [download] = await Promise.all([userA.waitForEvent("download"), userA.goto("http://site.example/file").catch(() => undefined)]);
  assert.equal((await readFile(await download.path())).byteLength, 3_000_000);
  await Promise.all([userA, userB].map(async (page) => { await page.goto("http://site.example/many"); await page.waitForFunction(() => document.title === "all"); }));
  console.log(`most connections at once for two users with 60 sites each: ${most}`);

  proxy.closeAllConnections(); await new Promise((resolve) => proxy.close(resolve));
  for (const address of ["http://site.example/", `http://127.0.0.1:${marker.port}/`, `http://127.0.0.1:${devtools}/json/list`, `http://localhost:${devtools}/json/list`, `http://[::1]:${marker.port}/`]) await assert.rejects((await userA.context().newPage()).goto(address), /ERR_PROXY_CONNECTION_FAILED/, `without the proxy: ${address}`);
  assert.deepEqual([reached, connections, udp], [[], 0, 0]);
  await browser.close();
} finally {
  chrome.kill("SIGTERM"); await ended;
  await rm(profile, { recursive: true, force: true, maxRetries: 5 });
  for (const { server } of [marker, site]) { server.closeAllConnections(); server.close(); }
  datagram.close();
}
console.log("browser destinations with real Chromium passed");
process.exit(0);
