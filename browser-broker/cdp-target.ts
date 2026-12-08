import type { BrowserCdpSocket } from "./cdp-screencast";

export interface BrowserCdpTarget {
  readonly id: string;
  readonly title: string;
  readonly url: string;
  readonly webSocketDebuggerUrl: string;
}

export interface ResolveBrowserCdpTargetOptions {
  readonly endpoint: string;
  readonly marker: string;
  readonly signal: AbortSignal;
  readonly fetcher?: typeof fetch;
  readonly probe?: (target: BrowserCdpTarget, signal: AbortSignal) => Promise<string | undefined>;
  readonly socketFactory?: (url: string) => BrowserCdpSocket;
}

type CdpTargetPayload = {
  readonly id?: unknown;
  readonly type?: unknown;
  readonly title?: unknown;
  readonly url?: unknown;
  readonly webSocketDebuggerUrl?: unknown;
};

const MAX_TARGET_RESPONSE_BYTES = 256 * 1024;
const MAX_TARGETS = 128;
const PROBE_TIMEOUT_MS = 2_500;

function validatedEndpoint(raw: string) {
  const endpoint = new URL(raw);
  if ((endpoint.protocol !== "http:" && endpoint.protocol !== "https:") || endpoint.username || endpoint.password || endpoint.hash) {
    throw new Error("The browser CDP endpoint must be a credential-free HTTP(S) URL.");
  }
  return endpoint;
}

function loopback(hostname: string) {
  return hostname === "localhost" || hostname === "127.0.0.1" || hostname === "::1" || hostname === "[::1]";
}

function sameCdpHost(endpoint: URL, target: URL) {
  if (endpoint.hostname === target.hostname) return true;
  return loopback(endpoint.hostname) && loopback(target.hostname);
}

function parsedTarget(value: CdpTargetPayload, endpoint: URL): BrowserCdpTarget | undefined {
  if (value.type !== "page" || typeof value.id !== "string" || !/^[a-z0-9-]{1,128}$/i.test(value.id)) return;
  if (typeof value.webSocketDebuggerUrl !== "string") return;
  const socket = new URL(value.webSocketDebuggerUrl);
  if ((socket.protocol !== "ws:" && socket.protocol !== "wss:") || socket.username || socket.password || socket.hash) return;
  if (!sameCdpHost(endpoint, socket) || !socket.pathname.startsWith("/devtools/page/")) return;
  return {
    id: value.id,
    title: typeof value.title === "string" ? value.title.slice(0, 512) : "",
    url: typeof value.url === "string" ? value.url.slice(0, 4_096) : "",
    webSocketDebuggerUrl: socket.toString(),
  };
}

function nativeSocketFactory(url: string): BrowserCdpSocket {
  if (typeof WebSocket !== "function") throw new Error("The browser broker runtime does not provide WebSocket support.");
  return new WebSocket(url) as BrowserCdpSocket;
}

async function probeWindowName(
  target: BrowserCdpTarget,
  signal: AbortSignal,
  socketFactory = nativeSocketFactory,
) {
  const socket = socketFactory(target.webSocketDebuggerUrl);
  return new Promise<string | undefined>((resolve, reject) => {
    let settled = false;
    const timer = setTimeout(() => finish(undefined), PROBE_TIMEOUT_MS);
    const cleanup = () => {
      clearTimeout(timer);
      socket.removeEventListener("open", handleOpen);
      socket.removeEventListener("message", handleMessage);
      socket.removeEventListener("close", handleClose);
      socket.removeEventListener("error", handleError);
      signal.removeEventListener("abort", handleAbort);
    };
    const finish = (value: string | undefined, error?: Error) => {
      if (settled) return;
      settled = true;
      cleanup();
      socket.close(1000, "Fusion CDP target probe complete");
      if (error) reject(error);
      else resolve(value);
    };
    const handleOpen = () => socket.send(JSON.stringify({
      id: 1,
      method: "Runtime.evaluate",
      params: { expression: "window.name", returnByValue: true, awaitPromise: false },
    }));
    const handleMessage = (event: unknown) => {
      if (!event || typeof event !== "object" || !("data" in event)) return;
      const data = (event as { data?: unknown }).data;
      if (typeof data !== "string") return;
      try {
        const payload = JSON.parse(data) as {
          id?: unknown;
          result?: { result?: { value?: unknown } };
          error?: { message?: unknown };
        };
        if (payload.id !== 1) return;
        if (payload.error) finish(undefined);
        else finish(typeof payload.result?.result?.value === "string" ? payload.result.result.value : undefined);
      } catch {
        finish(undefined, new Error("The browser CDP target returned invalid JSON."));
      }
    };
    const handleClose = () => finish(undefined);
    const handleError = () => finish(undefined);
    const handleAbort = () => finish(undefined, new Error("The browser CDP target lookup was cancelled."));
    socket.addEventListener("open", handleOpen);
    socket.addEventListener("message", handleMessage);
    socket.addEventListener("close", handleClose);
    socket.addEventListener("error", handleError);
    signal.addEventListener("abort", handleAbort, { once: true });
  });
}

export function browserCdpTargetMarker(sessionId: string, generation: number) {
  if (!/^[a-f0-9]{64}$/.test(sessionId) || !Number.isSafeInteger(generation) || generation < 1) {
    throw new Error("Invalid browser CDP target marker input.");
  }
  return `fusion:${sessionId}:${generation}`;
}

export function browserCdpTargetMarkerScript(marker: string) {
  if (!/^fusion:[a-f0-9]{64}:[1-9]\d*$/.test(marker)) throw new Error("Invalid browser CDP target marker.");
  return `() => { window.name = ${JSON.stringify(marker)}; return window.name; }`;
}

export async function resolveBrowserCdpTarget(options: ResolveBrowserCdpTargetOptions) {
  if (!/^fusion:[a-f0-9]{64}:[1-9]\d*$/.test(options.marker)) throw new Error("Invalid browser CDP target marker.");
  const endpoint = validatedEndpoint(options.endpoint);
  const response = await (options.fetcher ?? fetch)(new URL("/json/list", endpoint), {
    cache: "no-store",
    redirect: "error",
    signal: options.signal,
    headers: { Accept: "application/json" },
  });
  if (!response.ok) throw new Error("The browser CDP target list is unavailable.");
  const body = new Uint8Array(await response.arrayBuffer());
  if (body.byteLength > MAX_TARGET_RESPONSE_BYTES) throw new Error("The browser CDP target list is too large.");
  let payload: unknown;
  try {
    payload = JSON.parse(new TextDecoder().decode(body));
  } catch {
    throw new Error("The browser CDP target list is invalid JSON.");
  }
  if (!Array.isArray(payload) || payload.length > MAX_TARGETS) throw new Error("The browser CDP target list is invalid.");
  const targets = payload
    .map((value) => parsedTarget(value as CdpTargetPayload, endpoint))
    .filter((value): value is BrowserCdpTarget => Boolean(value));
  const probe = options.probe ?? ((target, signal) => probeWindowName(target, signal, options.socketFactory));
  const matches: BrowserCdpTarget[] = [];
  for (const target of targets) {
    if (options.signal.aborted) throw new Error("The browser CDP target lookup was cancelled.");
    if (await probe(target, options.signal) === options.marker) matches.push(target);
    if (matches.length > 1) throw new Error("The browser CDP session marker matched multiple page targets.");
  }
  return matches[0];
}

export async function browserCdpContextList(raw: string) {
  const endpoint = validatedEndpoint(raw);
  const signal = AbortSignal.timeout(PROBE_TIMEOUT_MS);
  const response = await fetch(new URL("/json/version", endpoint), { redirect: "error", signal });
  if (!response.ok) throw new Error("Chromium context discovery is unavailable.");
  const { webSocketDebuggerUrl } = await response.json() as { webSocketDebuggerUrl?: string };
  if (!webSocketDebuggerUrl) throw new Error("Chromium did not advertise its browser socket.");
  const url = new URL(webSocketDebuggerUrl);
  if (url.protocol !== (endpoint.protocol === "https:" ? "wss:" : "ws:") || !sameCdpHost(endpoint, url)
    || url.port !== endpoint.port || url.username || url.password || url.hash || !url.pathname.startsWith("/devtools/browser/")) {
    throw new Error("Chromium advertised an invalid browser socket.");
  }
  signal.throwIfAborted();
  const socket = new WebSocket(url);
  try {
    return await new Promise<string[]>((resolve, reject) => {
      const fail = () => reject(new Error("Chromium did not confirm its browser contexts."));
      signal.addEventListener("abort", fail, { once: true });
      socket.addEventListener("error", fail, { once: true });
      socket.addEventListener("close", fail, { once: true });
      socket.addEventListener("open", () => {
        socket.send(JSON.stringify({ id: 1, method: "Target.getBrowserContexts" }));
      }, { once: true });
      socket.addEventListener("message", ({ data }) => {
        if (typeof data !== "string" || data.length > MAX_TARGET_RESPONSE_BYTES) return fail();
        try {
          const value = JSON.parse(data);
          if (value.id !== 1) return;
          const ids: unknown = value.result?.browserContextIds;
          if (!Array.isArray(ids) || ids.some((id) => typeof id !== "string" || !/^[a-z0-9-]{1,128}$/i.test(id))) return fail();
          resolve(ids);
        } catch {
          fail();
        }
      });
    });
  } finally {
    socket.close();
  }
}
