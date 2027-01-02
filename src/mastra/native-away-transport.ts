import { nativeOllamaURL } from "./native-ollama-chat";
import { execFile } from "node:child_process";
import { lookup } from "node:dns/promises";
import * as http from "node:http";
import * as https from "node:https";
import { BlockList, connect as tcpConnect, isIP, type LookupFunction, type Socket } from "node:net";
import { networkInterfaces } from "node:os";
import { isAbsolute } from "node:path";
import { connect as tlsConnect } from "node:tls";
import { setTimeout as delay } from "node:timers/promises";
import { validatePrivateModelBaseUrl } from "./native-model-endpoint";
import { nativeRecoveryStreamSuffix } from "./native-stream-recovery";

export type NativeNetworkRoute =
  | { path: "home"; gatewayMAC: string; fallbackBaseURL?: string }
  | { path: "tailscale" }
  | { path: "local-name" };

export type NativeModelRouteDiagnostic = { path: "Home" | "Tailscale" | "Unavailable";
  trigger: "saved-home" | "selected-tailscale" | "home-gateway-unavailable" | "home-socket-refused"
    | "home-connect-failed" | "fallback-tailscale" | "tailscale-down" | "legacy-local-name" | "request-rejected" };

type ConnectionOptions = {
  host: string;
  port: number;
  tls: boolean;
  servername: string;
  signal: AbortSignal;
  addresses?: readonly string[];
};
type GatewayRecord = { mac: string; networkInterface: string };
const recoveryTransports = new WeakMap<Response, typeof fetch>();

export function nativeAwayRecoveryTransport(response: Response): typeof fetch | undefined {
  return recoveryTransports.get(response);
}
export type NativeAwayTransportDependencies = {
  readGateway?: (expected: string) => Promise<GatewayRecord | null>;
  /** Interface name to its numeric addresses. Read from the local interface list only. */
  interfaces?: () => Record<string, string[]>;
  socketAddresses?: (socket: Socket) => { local?: string; remote?: string };
  recheckMs?: number;
  resolve?: (hostname: string) => Promise<string[]>;
  connect?: (options: ConnectionOptions) => Promise<Socket>;
  reportRoute?: (decision: NativeModelRouteDiagnostic) => Promise<void>;
};

class NativeAwayTransportError extends Error {
  readonly code: string;
  constructor(message = "The selected model address could not be reached.", code = "FUSION_MODEL_ROUTE_UNAVAILABLE") {
    super(message); this.code = code;
  }
}

type ReachabilityError = "EHOSTUNREACH" | "ENETUNREACH" | "EADDRNOTAVAIL";

const certificateCodes = new Set([
  "CERT_HAS_EXPIRED", "DEPTH_ZERO_SELF_SIGNED_CERT", "SELF_SIGNED_CERT_IN_CHAIN", "UNABLE_TO_VERIFY_LEAF_SIGNATURE",
  "UNABLE_TO_GET_ISSUER_CERT_LOCALLY", "ERR_TLS_CERT_ALTNAME_INVALID",
]);

export function isNativeModelCertificateCode(code: unknown): code is string {
  return typeof code === "string" && certificateCodes.has(code);
}

// Only the connection boundary can produce this evidence. An interrupted
// request on an open socket can have reached the provider and uses a different error.
export class NativePreRequestConnectionError extends NativeAwayTransportError {
  readonly beforeFirstRequest: boolean;
  readonly reachabilityCode?: ReachabilityError;
  readonly localNetworkEndpoint: boolean;
  constructor(beforeFirstRequest = false, reachabilityCode?: ReachabilityError, localNetworkEndpoint = false) {
    super("The model connection failed before the request was sent.", reachabilityCode);
    this.beforeFirstRequest = beforeFirstRequest;
    this.reachabilityCode = reachabilityCode;
    this.localNetworkEndpoint = localNetworkEndpoint;
  }
}

function preRequestModelConnectionError(error: unknown, localNetworkEndpoint: boolean): NativePreRequestConnectionError | undefined {
  const errors: unknown[] = error instanceof AggregateError ? error.errors : [error];
  let reachabilityCode: ReachabilityError | undefined;
  for (const failure of errors) {
    if (!(failure instanceof Error)) return undefined;
    const { code, syscall } = failure as NodeJS.ErrnoException;
    if (syscall === "connect" && (code === "EHOSTUNREACH" || code === "ENETUNREACH" || code === "EADDRNOTAVAIL")) {
      reachabilityCode ??= code;
    } else if (code !== "UND_ERR_CONNECT_TIMEOUT" && !(code === "ECONNREFUSED" && syscall === "connect")) {
      return undefined;
    }
  }
  return errors.length ? new NativePreRequestConnectionError(false, reachabilityCode, localNetworkEndpoint) : undefined;
}

const reachabilityRetryTimes = [500, 2_000, 5_000];
async function retryLocalModelConnection<T>(attempt: () => Promise<T>, signal?: AbortSignal,
  canRetry?: () => Promise<boolean>): Promise<T> {
  let waitingSince: number | undefined;
  for (let retries = 0; ; retries++) {
    signal?.throwIfAborted();
    try { return await attempt(); }
    catch (error) {
      if (!(error instanceof NativePreRequestConnectionError) || signal?.aborted) throw error;
      let wait = 250;
      if (error.reachabilityCode) {
        const retryTime = reachabilityRetryTimes[retries];
        const now = performance.now();
        waitingSince ??= now;
        if (retryTime === undefined || now - waitingSince >= 5_000) throw error;
        wait = Math.max(0, waitingSince + retryTime - now);
      } else if (retries > 0) {
        throw error;
      }
      await delay(wait, undefined, { signal });
      if (canRetry && !await canRetry()) throw error;
    }
  }
}

function canonicalMAC(value: string | null): string | null {
  if (!value || !/^(?:[0-9a-f]{1,2}:){5}[0-9a-f]{1,2}$/i.test(value)) return null;
  const bytes = value.split(":").map((part) => Number.parseInt(part, 16));
  if ((bytes[0] & 1) !== 0 || bytes.every((byte) => byte === 0)) return null;
  return bytes.map((byte) => byte.toString(16).padStart(2, "0")).join(":");
}

export function nativeGatewayRecordFromHelper(expected: string): Promise<GatewayRecord | null> {
  const executable = process.env.FUSION_NATIVE_GATEWAY_READER;
  if (canonicalMAC(expected) !== expected || !executable || !isAbsolute(executable)) return Promise.resolve(null);
  return new Promise((resolve) => {
    let inputFinished = false;
    let inputFailed = false;
    const child = execFile(executable, ["--gateway-record"], {
      cwd: "/", timeout: 1_000, maxBuffer: 128, encoding: "utf8",
      env: { PATH: "/usr/bin:/bin:/usr/sbin:/sbin", LC_ALL: "C", NODE_ENV: "production" },
    }, (error, stdout) => {
      const match = stdout.match(/^([a-zA-Z][a-zA-Z0-9]{0,15})\n?$/);
      resolve(error || !inputFinished || inputFailed || !match ? null : { mac: expected, networkInterface: match[1] });
    });
    if (!child.stdin) { child.kill(); resolve(null); return; }
    child.stdin.once("finish", () => { inputFinished = true; });
    child.stdin.once("error", () => { inputFailed = true; child.kill(); });
    child.stdin.end(`${expected}\n`);
  });
}

function localInterfaces(): Record<string, string[]> {
  return Object.fromEntries(Object.entries(networkInterfaces()).map(([name, entries]) =>
    [name, (entries ?? []).map((entry) => entry.address)]));
}

const plainAddress = (address: string | undefined) => (address ?? "").replace(/^::ffff:/i, "").replace(/%.*$/, "").toLowerCase();

const tailscaleRange = new BlockList();
tailscaleRange.addSubnet("100.64.0.0", 10, "ipv4");
tailscaleRange.addSubnet("fd7a:115c:a1e0::", 48, "ipv6");
function tailscaleRemote(address: string): boolean {
  const family = isIP(address);
  return family !== 0 && tailscaleRange.check(address, family === 4 ? "ipv4" : "ipv6");
}

/**
 * This Mac's Tailscale addresses: 100.64.0.0/10 on a utun interface that also carries Tailscale's
 * fd7a:115c:a1e0::/48 address. Other VPNs use utun and may use 100.64.0.0/10, but not that prefix.
 * Read from the interface list only; Tailscale itself is never called.
 */
function tailscaleLocal(interfaces: Record<string, string[]>): string[] {
  return Object.entries(interfaces).filter(([name, addresses]) => /^utun\d+$/.test(name)
    && addresses.map(plainAddress).some((address) => isIP(address) === 6 && tailscaleRemote(address)))
    .flatMap(([, addresses]) => addresses.map(plainAddress)).filter(tailscaleIP);
}

function tailscaleIP(address: string): boolean {
  if (isIP(address) !== 4) return false;
  const [first, second] = address.split(".").map(Number);
  return first === 100 && second >= 64 && second <= 127;
}

function tailscaleName(host: string): boolean {
  return dnsName(host, ".ts.net");
}

function dnsName(host: string, suffix: string): boolean {
  return host.length <= 253 && host.endsWith(suffix) && host.split(".").every((part) =>
    /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(part));
}

function baseURL(input: string, tail: boolean): URL {
  try {
    const url = new URL(input);
    const host = url.hostname.toLowerCase();
    if (tail && !tailscaleIP(host) && !tailscaleName(host)) throw new NativeAwayTransportError();
    // DNS names are admitted only through this transport's pinned numeric connection.
    const named = (tail && tailscaleName(host)) || (!tail && dnsName(host, ".local"));
    const validationInput = named ? input.replace(host, "100.64.0.1") : input;
    const validated = new URL(validatePrivateModelBaseUrl(validationInput));
    if (named) validated.hostname = host;
    return validated;
  } catch { throw new NativeAwayTransportError("The selected model address is invalid."); }
}

function abortable<T>(operation: Promise<T>, signal?: AbortSignal): Promise<T> {
  if (!signal) return operation;
  if (signal.aborted) return Promise.reject(new NativeAwayTransportError("Model request cancelled."));
  return new Promise((resolve, reject) => {
    const abort = () => reject(new NativeAwayTransportError("Model request cancelled."));
    signal.addEventListener("abort", abort, { once: true });
    operation.then(resolve, reject).finally(() => signal.removeEventListener("abort", abort));
  });
}

function directConnect(options: ConnectionOptions): Promise<Socket> {
  return new Promise((resolve, reject) => {
    // Keep Node's IPv6/IPv4 fallback for localhost with only the already validated DNS answers.
    const addresses = options.addresses?.map(address => ({ address, family: isIP(address) }));
    const pinnedLookup: LookupFunction | undefined = addresses && ((_host, options, callback) => {
      if (options.all) callback(null, addresses);
      else callback(null, addresses[0].address, addresses[0].family);
    });
    const connection = { host: options.host, port: options.port, lookup: pinnedLookup, autoSelectFamily: true };
    const socket = options.tls
      ? tlsConnect({ ...connection, servername: isIP(options.servername) ? undefined : options.servername,
        rejectUnauthorized: true })
      : tcpConnect(connection);
    const abort = () => socket.destroy(new NativeAwayTransportError("Model request cancelled."));
    options.signal.addEventListener("abort", abort, { once: true });
    socket.once("error", error => {
      options.signal.removeEventListener("abort", abort);
      reject(error);
    });
    socket.once(options.tls ? "secureConnect" : "connect", () => {
      options.signal.removeEventListener("abort", abort);
      if (options.signal.aborted) { socket.destroy(); reject(new NativeAwayTransportError()); }
      else resolve(socket);
    });
    if (options.signal.aborted) abort();
  });
}

function send(socket: Socket, url: URL, method: string, headers: Headers, body: Buffer | undefined, signal?: AbortSignal): Promise<Response> {
  return new Promise((resolve, reject) => {
    const secure = url.protocol === "https:";
    const agent = secure ? new https.Agent({ keepAlive: false }) : new http.Agent({ keepAlive: false });
    agent.createConnection = () => socket;
    const safeHeaders = new Headers(headers);
    for (const name of ["host", "connection", "transfer-encoding", "content-length", "proxy-authorization", "proxy-connection"]) safeHeaders.delete(name);
    safeHeaders.set("accept-encoding", "identity");
    if (body) safeHeaders.set("content-length", String(body.length));
    const request = (secure ? https.request : http.request)(url, { method, headers: Object.fromEntries(safeHeaders), agent });
    const abort = () => request.destroy(new NativeAwayTransportError("Model request cancelled."));
    signal?.addEventListener("abort", abort, { once: true });
    const cleanup = () => { signal?.removeEventListener("abort", abort); agent.destroy(); };
    request.once("error", () => { cleanup(); reject(new NativeAwayTransportError()); });
    request.once("response", (incoming) => {
      const status = incoming.statusCode ?? 0;
      if (status < 200 || status > 599 || (status >= 300 && status < 400)) {
        incoming.destroy(); cleanup(); reject(new NativeAwayTransportError("The model address returned an invalid response.")); return;
      }
      incoming.once("close", cleanup);
      const responseHeaders = new Headers();
      for (let index = 0; index < incoming.rawHeaders.length; index += 2) responseHeaders.append(incoming.rawHeaders[index], incoming.rawHeaders[index + 1]);
      const iterator = incoming[Symbol.asyncIterator]();
      const stream = new ReadableStream<Uint8Array>({
        async pull(controller) {
          try {
            const chunk = await iterator.next();
            if (chunk.done) { controller.close(); cleanup(); } else controller.enqueue(new Uint8Array(chunk.value));
          } catch { controller.error(new NativeAwayTransportError()); cleanup(); }
        },
        async cancel() { incoming.destroy(); cleanup(); },
      });
      resolve(new Response([204, 205, 304].includes(status) ? null : stream, { status, headers: responseHeaders }));
    });
    if (signal?.aborted) { abort(); return; }
    request.end(body);
  });
}

/** One selected route, direct sockets, and no retry after HTTP bytes can be written. */
export function createNativeAwayTransport(inputBaseURL: string, kind: string, route: NativeNetworkRoute | undefined,
  deps: NativeAwayTransportDependencies = {}, resource: "/chat/completions" | "/messages" | "/api/chat" = "/chat/completions") {
  if (route && !["home", "tailscale", "local-name"].includes(route.path)) throw new NativeAwayTransportError();
  const path = route?.path ?? "direct";
  const original = route ? baseURL(inputBaseURL, path === "tailscale") : new URL(validatePrivateModelBaseUrl(inputBaseURL));
  if (path === "local-name" && !dnsName(original.hostname, ".local")) throw new NativeAwayTransportError();
  const gateway = route?.path === "home" ? canonicalMAC(route.gatewayMAC) : null;
  if (route?.path === "home" && !gateway) throw new NativeAwayTransportError("The home network identifier is invalid.");
  const fallback = route?.path === "home" && route.fallbackBaseURL ? baseURL(route.fallbackBaseURL, true) : null;
  const observeGateway = deps.readGateway ?? nativeGatewayRecordFromHelper;
  const resolve = deps.resolve ?? (async (host: string) => (await lookup(host, { all: true, family: tailscaleName(host) ? 4 : 0 })).map((answer) => answer.address));
  const connect = deps.connect ?? directConnect;
  const listInterfaces = deps.interfaces ?? localInterfaces;
  const socketAddresses = deps.socketAddresses ?? ((socket: Socket) => ({ local: socket.localAddress, remote: socket.remoteAddress }));
  const notConnected = () => new NativeAwayTransportError("Tailscale isn't connected.", "FUSION_TAILSCALE_DISCONNECTED");
  let selected = original;
  let tail = path === "tailscale";
  let homeBlocked = false;
  let ready: Promise<void> | undefined;
  let tailResolution: Promise<string[]> | undefined;

  /**
   * The single admission check for every key-carrying request on this transport.
   * With a socket it runs on the open connection, before the request line is written.
   * Without one it is the same rule minus the socket facts, used to avoid connecting at all.
   */
  const admitted = async (socket: Socket | undefined, isTail: boolean, signal?: AbortSignal): Promise<boolean> => {
    const interfaces = listInterfaces();
    const facts = socket ? socketAddresses(socket) : undefined;
    const local = plainAddress(facts?.local);
    if (isTail) {
      const mine = tailscaleLocal(interfaces);
      return mine.length > 0 && (!socket || (mine.includes(local) && tailscaleRemote(plainAddress(facts?.remote))));
    }
    const record = await abortable(observeGateway(gateway ?? ""), signal);
    return !homeBlocked && record !== null && canonicalMAC(record.mac) === gateway
      && (!socket || (interfaces[record.networkInterface] ?? []).map(plainAddress).includes(local));
  };
  const isHome = (signal?: AbortSignal) => admitted(undefined, false, signal);
  /** A network change while a request is open closes its socket. Nothing is resent. */
  const watch = (socket: Socket, isTail: boolean) => {
    const still = async () => {
      const interfaces = listInterfaces();
      const local = plainAddress(socketAddresses(socket).local);
      if (isTail) return tailscaleLocal(interfaces).includes(local);
      if (homeBlocked) return false;
      // The same rule as admission: the saved router, and this socket on that router's interface.
      // An unreadable gateway counts as a change.
      const record = await observeGateway(gateway ?? "").catch(() => null);
      return record !== null && canonicalMAC(record.mac) === gateway
        && (interfaces[record.networkInterface] ?? []).map(plainAddress).includes(local);
    };
    // ponytail: one-second polling. Push the app's NWPathMonitor events over IPC if that window matters.
    const timer = setInterval(() => { still().then((ok) => { if (!ok) socket.destroy(); }, () => socket.destroy()); }, deps.recheckMs ?? 1_000);
    timer.unref();
    socket.once("close", () => clearInterval(timer));
  };
  const open = async (target: URL, isTail: boolean, signal?: AbortSignal) => {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 3_000);
    const cancel = () => controller.abort();
    signal?.addEventListener("abort", cancel, { once: true });
    if (signal?.aborted) controller.abort();
    try {
      if (isTail && !await admitted(undefined, true)) throw notConnected();
      const host = target.hostname.replace(/^\[|\]$/g, "");
      const addresses = isIP(host) ? [host] : await abortable(
        isTail ? tailResolution ??= resolve(host).then((addresses) => [...addresses]) : resolve(host), controller.signal);
      if (!addresses.length || addresses.some((address) => {
        if (isTail) return !tailscaleIP(address);
        try { validatePrivateModelBaseUrl(`http://${isIP(address) === 6 ? `[${address}]` : address}`); return !isIP(address); }
        catch { return true; }
      })) throw new NativeAwayTransportError();
      const useAddressFamilies = path === "direct" && addresses.length > 1;
      const operation = connect({
        host: useAddressFamilies ? host : addresses[0],
        addresses: useAddressFamilies ? addresses : undefined,
        port: Number(target.port || (target.protocol === "https:" ? 443 : 80)),
        tls: target.protocol === "https:", servername: host, signal: controller.signal,
      }).then((socket) => {
        if (controller.signal.aborted) { socket.destroy(); throw new NativeAwayTransportError(); }
        return socket;
      });
      let socket: Socket;
      try { socket = await abortable(operation, controller.signal); }
      catch (error) {
        if (signal?.aborted) throw error;
        if (controller.signal.aborted) throw new NativePreRequestConnectionError();
        const code = error instanceof Error ? (error as NodeJS.ErrnoException).code : undefined;
        if (target.protocol === "https:" && isNativeModelCertificateCode(code)) {
          throw new NativeAwayTransportError("The model server's certificate could not be verified.", code);
        }
        throw preRequestModelConnectionError(error, !isTail && addresses.every(address => !tailscaleRemote(plainAddress(address))))
          ?? new NativeAwayTransportError();
      }
      if (isTail || path === "home") {
        let ok = false;
        // A cancelled or failed check writes nothing and is not evidence of being away.
        try { ok = await admitted(socket, isTail, controller.signal); }
        catch { socket.destroy(); throw new NativeAwayTransportError(); }
        if (!ok) {
          socket.destroy();
          if (isTail) throw notConnected();
          homeBlocked = true;
          throw new NativeAwayTransportError("Away from home.");
        }
        watch(socket, isTail);
      }
      return socket;
    } finally { clearTimeout(timeout); signal?.removeEventListener("abort", cancel); }
  };

  const ensureReady = (headers: Headers, signal?: AbortSignal) => {
    if (!ready) ready = (async () => {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 3_000);
      const cancel = () => controller.abort();
      signal?.addEventListener("abort", cancel, { once: true });
      if (signal?.aborted) controller.abort();
      try {
        const catalog = new URL(selected);
        catalog.pathname = kind === "ollama" ? `${catalog.pathname.replace(/\/v1\/?$/, "")}/api/tags` : `${catalog.pathname.replace(/\/$/, "")}/models`;
        // The model list is asked for without the key. Only a server that demands it gets the key,
        // and only on a socket that passed the admission check in open().
        const fetchList = async (withKey: boolean) => send(await open(catalog, true, controller.signal), catalog, "GET",
          withKey ? headers : new Headers({ accept: "application/json" }), undefined, controller.signal);
        let response = await fetchList(false);
        if (response.status === 401 || response.status === 403) {
          await response.body?.cancel();
          response = await fetchList(true);
        }
        if (!response.ok || !response.body) {
          await response.body?.cancel();
          throw new NativeAwayTransportError();
        }
        const reader = response.body.getReader();
        const chunks: Uint8Array[] = [];
        let length = 0;
        try {
          for (;;) {
            const chunk = await abortable(reader.read(), controller.signal);
            if (chunk.done) break;
            length += chunk.value.byteLength;
            if (length > 1_048_576) throw new NativeAwayTransportError();
            chunks.push(chunk.value);
          }
        } finally { await reader.cancel().catch(() => undefined); }
        const list = JSON.parse(Buffer.concat(chunks).toString("utf8")) as { data?: unknown; models?: unknown };
        const models = kind === "ollama" ? list.models : list.data;
        if (!Array.isArray(models) || !models.every((model: unknown) => typeof model === "object" && model !== null
          && typeof (kind === "ollama" ? (model as { name?: unknown }).name : (model as { id?: unknown }).id) === "string")) throw new NativeAwayTransportError();
      } finally { clearTimeout(timer); signal?.removeEventListener("abort", cancel); }
    })().catch((error: unknown) => { ready = undefined; throw error; });
    return ready;
  };
  return async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    let diagnostic: NativeModelRouteDiagnostic = { path: "Unavailable", trigger: "request-rejected" };
    try {
      const request = new Request(input, init);
      const nativeOllama = resource === "/api/chat";
      const completion = nativeOllama
        ? nativeOllamaURL(original.href, "/api/chat") : `${original.href.replace(/\/$/, "")}${resource}`;
      const readOllama = nativeOllama && request.method === "GET"
        && request.url === nativeOllamaURL(original.href, "/api/ps");
      if (!readOllama && (request.url !== completion || request.method !== "POST")) {
        throw new NativeAwayTransportError("Model request destination is invalid.");
      }
      const body = readOllama ? undefined : Buffer.from(await request.arrayBuffer());
      request.signal.throwIfAborted();
      let requestBase = selected;
      let requestTail = tail;
      let socket: Socket;
      if (requestTail) {
        diagnostic = { path: "Tailscale", trigger: "selected-tailscale" };
        await ensureReady(request.headers, request.signal);
        socket = await open(requestBase, true, request.signal);
      } else if (path === "local-name" || path === "direct") {
        if (path === "local-name") diagnostic = { path: "Home", trigger: "legacy-local-name" };
        socket = await retryLocalModelConnection(() => open(requestBase, false, request.signal), request.signal);
      } else {
        const atHome = await isHome(request.signal);
        if (homeBlocked || !atHome) {
          diagnostic = { path: "Unavailable", trigger: "home-gateway-unavailable" };
          throw new NativeAwayTransportError("Away from home.");
        }
        diagnostic = { path: "Home", trigger: "saved-home" };
        try {
          socket = await retryLocalModelConnection(() => open(requestBase, false, request.signal),
            request.signal, () => isHome(request.signal));
        }
        catch (error) {
          // Only a connection that failed may switch addresses. A home socket refused by the
          // admission check ends this request, as the post-connect check did in build 304.
          const refused = error instanceof NativeAwayTransportError && error.message === "Away from home.";
          diagnostic = { path: refused ? "Unavailable" : "Home", trigger: refused ? "home-socket-refused" : "home-connect-failed" };
          if (refused || request.signal.aborted || !fallback || await isHome(request.signal)) {
            throw error instanceof NativeAwayTransportError ? error : new NativeAwayTransportError();
          }
          homeBlocked = true;
          selected = fallback;
          tail = true;
          requestBase = fallback;
          requestTail = true;
          diagnostic = { path: "Tailscale", trigger: "fallback-tailscale" };
          await ensureReady(request.headers, request.signal);
          socket = await open(requestBase, true, request.signal);
        }
      }
      // Ollama's native chat lives at the server root, not under the /v1 base path.
      const target = resource === "/api/chat"
        ? new URL(nativeOllamaURL(requestBase.href, readOllama ? "/api/ps" : "/api/chat"))
        : new URL(`${requestBase.href.replace(/\/$/, "")}${resource}`);
      const responsePeer = plainAddress(socketAddresses(socket).remote);
      const response = await send(socket, target, request.method, request.headers, body, request.signal);
      if (resource === "/messages" || resource === "/api/chat") return response;
      // Bind readback to this physical response route even if later POSTs select
      // a different endpoint. Reconnect runs the same socket admission again.
      const responseBase = requestBase, responseTail = requestTail;
      recoveryTransports.set(response, async (source, requestInit) => {
        const readback = new Request(source, requestInit);
        const suffix = nativeRecoveryStreamSuffix(readback.url, completion, readback.headers.get("last-event-id"));
        if (!suffix || readback.method !== "GET" || readback.body !== null || !responsePeer ||
            readback.headers.get("authorization") !== request.headers.get("authorization")) {
          throw new NativeAwayTransportError("Model request destination is invalid.");
        }
        const reconnect = await open(responseBase, responseTail, readback.signal);
        if (plainAddress(socketAddresses(reconnect).remote) !== responsePeer) {
          reconnect.destroy();
          throw new NativeAwayTransportError("The model response peer changed.");
        }
        return await send(reconnect, new URL(target.href + suffix), "GET", readback.headers, undefined, readback.signal);
      });
      return response;
    } catch (error) {
      if (error instanceof NativeAwayTransportError && error.code === "FUSION_TAILSCALE_DISCONNECTED") {
        diagnostic = { path: "Unavailable", trigger: "tailscale-down" };
      }
      throw error instanceof NativeAwayTransportError ? error : new NativeAwayTransportError();
    } finally {
      try { await deps.reportRoute?.(diagnostic); } catch { /* A diagnostic cannot change request outcome. */ }
    }
  };
}
