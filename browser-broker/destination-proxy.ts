import { lookup as systemLookup } from "node:dns/promises";
import { createServer, request as httpRequest, type IncomingHttpHeaders, type ServerResponse } from "node:http";
import { connect as tcpConnect, isIP, type Socket } from "node:net";
import { networkInterfaces } from "node:os";
import { allowlisted, browserAddressAllowed, browserDestinationBlockReason } from "../src/lib/browser-network-policy";

// Chromium reaches the network only through this proxy. Every connection gets its own name lookup and
// address check, and goes to the checked address. Nothing about a destination is written to the log.

export type DestinationProxyOptions = {
  lookup: (name: string) => Promise<string[]>;
  ownAddresses: () => string[];
  /** Stands in for the network in tests. */
  connect: (addresses: string[], port: number) => Socket;
  connectMs: number;
  idleMs: number;
  maxConnections: number;
};

class Refused extends Error {}

const MAX_HEADER_BYTES = 64 * 1024;
const HOP_HEADERS = ["connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade"];

const pages = {
  400: ["This request is not supported", "The browser can open web pages only."],
  403: ["Fusion did not open this address", "It is not on the public internet. If it is a server you trust, ask the person who runs Fusion to add its host name to FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST."],
  502: ["This site can't be reached", "Check the address, or try again later."],
} as const;
type Failure = keyof typeof pages;

function failurePage(status: Failure) {
  const [title, text] = pages[status];
  const body = `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title><body style="font:16px system-ui;max-width:36rem;margin:4rem auto;padding:0 1rem"><h1 style="font-size:1.25rem">${title}</h1><p>${text}</p></body></html>`;
  return { body, headers: {
    "content-type": "text/html; charset=utf-8", "content-length": String(Buffer.byteLength(body)),
    "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'", "cache-control": "no-store", connection: "close",
  } };
}

const failureOf = (error: unknown): Failure => error instanceof Refused ? 403 : 502;

export function connectToAny(addresses: string[], port: number) {
  const checked = addresses.map((address) => ({ address, family: isIP(address) }));
  return tcpConnect({
    // Node asks this function instead of the system, so the name cannot lead anywhere else by now.
    host: "checked.invalid", port, autoSelectFamily: true, autoSelectFamilyAttemptTimeout: 500,
    lookup: (_name, options, done) => options.all ? done(null, checked) : done(null, checked[0].address, checked[0].family),
  });
}

function within<T>(promise: Promise<T>, milliseconds: number) {
  let timer!: ReturnType<typeof setTimeout>;
  const late = new Promise<never>((_resolve, reject) => { timer = setTimeout(() => reject(new Error("Timed out.")), milliseconds); });
  return Promise.race([promise, late]).finally(() => clearTimeout(timer));
}

function forwardedHeaders(headers: IncomingHttpHeaders) {
  const dropped = new Set([...HOP_HEADERS, ...(headers.connection ?? "").split(",").map((name) => name.trim().toLowerCase())]);
  return Object.fromEntries(Object.entries(headers).filter(([name, value]) => value !== undefined && !dropped.has(name)));
}

export function createDestinationProxy(overrides: Partial<DestinationProxyOptions> = {}) {
  const options: DestinationProxyOptions = {
    lookup: async (name) => (await systemLookup(name, { all: true, verbatim: true })).map(({ address }) => address),
    ownAddresses: () => Object.values(networkInterfaces()).flatMap((entries) => entries?.map(({ address }) => address) ?? []),
    connect: connectToAny,
    connectMs: 15_000,
    idleMs: 10 * 60_000,
    maxConnections: 1_024,
    ...Object.fromEntries(Object.entries(overrides).filter(([, value]) => value !== undefined)),
  };
  const tunnels = new Set<Socket>();

  async function open(url: URL, port: number) {
    if (browserDestinationBlockReason(url)) throw new Refused();
    const listed = allowlisted(url);
    const host = url.hostname.replace(/^\[|\]$/g, "");
    const addresses = isIP(host) ? [host] : await within(options.lookup(host), options.connectMs);
    const own = options.ownAddresses();
    // One private answer refuses the name: Chromium could otherwise be sent to either.
    if (!addresses.length || !addresses.every((address) => browserAddressAllowed(address, listed, own))) throw new Refused();
    const socket = options.connect(addresses, port);
    try {
      await within(new Promise<void>((resolve, reject) => socket.once("connect", resolve).once("error", reject)), options.connectMs);
    } catch (error) {
      socket.destroy();
      throw error;
    }
    socket.setNoDelay(true);
    socket.setTimeout(options.idleMs, () => socket.destroy());
    return socket;
  }

  function fail(response: ServerResponse, status: Failure) {
    if (response.headersSent) return void response.destroy();
    const { body, headers } = failurePage(status);
    response.writeHead(status, headers).end(body);
  }

  const server = createServer({ maxHeaderSize: MAX_HEADER_BYTES, requestTimeout: 0 }, async (request, response) => {
    response.on("error", () => undefined);
    request.on("error", () => undefined);
    if (request.url === "/healthz") return void response.end("ok");
    let url: URL;
    try { url = new URL(request.url ?? ""); } catch { return fail(response, 400); }
    // A WebSocket arrives as CONNECT. Anything that asks to change the protocol here is not one.
    if (url.protocol !== "http:" || request.headers.upgrade) return fail(response, 400);
    try {
      const socket = await open(url, Number(url.port || 80));
      if (response.destroyed) return void socket.destroy();
      const upstream = httpRequest({
        method: request.method, path: url.pathname + url.search, setHost: false, maxHeaderSize: MAX_HEADER_BYTES,
        headers: { ...forwardedHeaders(request.headers), host: url.host, connection: "close" }, createConnection: () => socket,
      }, (answer) => {
        try {
          response.writeHead(answer.statusCode ?? 502, answer.statusMessage, forwardedHeaders(answer.headers));
        } catch { socket.destroy(); return fail(response, 502); }
        response.flushHeaders();
        answer.on("error", () => response.destroy()).pipe(response);
      });
      upstream.on("error", () => fail(response, 502));
      response.on("close", () => socket.destroy());
      request.pipe(upstream);
    } catch (error) {
      fail(response, failureOf(error));
    }
  });

  // HTTPS and WebSockets, to any port: the same address check applies to all of them.
  server.on("connect", async (request, client: Socket, head: Buffer) => {
    tunnels.add(client);
    client.on("error", () => client.destroy()).on("close", () => tunnels.delete(client));
    client.setTimeout(options.idleMs, () => client.destroy());
    const end = (status: Failure) => {
      const { body, headers } = failurePage(status);
      client.end(`HTTP/1.1 ${status} Refused\r\n${Object.entries(headers).map(([name, value]) => `${name}: ${value}\r\n`).join("")}\r\n${body}`);
    };
    const port = Number(/^(?:\[[0-9a-f:.]+\]|[^\s/?#@:[\]]+):(\d{1,5})$/i.exec(request.url ?? "")?.[1] ?? 0);
    if (port < 1 || port > 65_535) return end(400);
    try {
      const socket = await open(new URL(`https://${request.url}`), port);
      if (client.destroyed) return void socket.destroy();
      socket.on("error", () => client.destroy()).on("close", () => client.destroy());
      client.on("close", () => socket.destroy());
      client.write("HTTP/1.1 200 Connection established\r\n\r\n");
      if (head.length) socket.write(head);
      socket.pipe(client).pipe(socket);
    } catch (error) {
      end(failureOf(error));
    }
  });
  server.maxConnections = options.maxConnections;
  server.on("close", () => { for (const client of tunnels) client.destroy(); });
  return server;
}
