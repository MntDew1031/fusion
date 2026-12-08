import "server-only";

import {
  BrowserActionQueueFullError,
  type BrowserActionReceipt,
  type BrowserQueuedAction,
} from "@/lib/browser-action-queue";
import type { BrowserFrameRead } from "@/lib/browser-frame-broker";
import { browserBrokerSessionCredentials } from "@/lib/browser-mcp-runtime";
import { browserBrokerRequestUrl } from "@/lib/browser-broker-url";
import type { BrowserControlLease } from "@/lib/browser-mcp-runtime";

type BrowserBrokerSession = {
  ownerId: string;
  threadId: string;
  workspaceKey: string;
};

type BrowserBrokerFrame = BrowserFrameRead & { durationMs: number };
type BrowserAgentPermit = {
  epoch: { leaseId: string; generation: number };
  control: BrowserControlLease;
  needsSnapshot: boolean;
};

export class BrowserControlBusyError extends Error {}
export class BrowserRecoveryRequiredError extends Error {}

const RETRYABLE_BROKER_STATUSES = new Set([502, 503, 504]);

function retryPause(delayMs: number, signal?: AbortSignal) {
  return new Promise<void>((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason ?? new DOMException("The browser request was aborted.", "AbortError"));
      return;
    }
    const onAbort = () => {
      clearTimeout(timer);
      reject(signal?.reason ?? new DOMException("The browser request was aborted.", "AbortError"));
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve();
    }, delayMs);
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}

async function brokerFetch(session: BrowserBrokerSession, path: string, init?: RequestInit) {
  const credentials = browserBrokerSessionCredentials(session.ownerId, session.threadId, session.workspaceKey);
  const url = browserBrokerRequestUrl(credentials.url, path);
  const headers = new Headers(init?.headers);
  headers.set("Authorization", `Bearer ${credentials.token}`);
  const method = (init?.method ?? "GET").toUpperCase();
  const retryable = method === "GET" || method === "HEAD";
  const delays = [60, 160];
  for (let attempt = 0; ; attempt += 1) {
    try {
      const response = await fetch(url, { ...init, headers, redirect: "manual", cache: "no-store" });
      if (!retryable || !RETRYABLE_BROKER_STATUSES.has(response.status) || attempt >= delays.length) {
        return response;
      }
      await response.body?.cancel().catch(() => undefined);
    } catch (error) {
      if (!retryable || attempt >= delays.length || init?.signal?.aborted || (error instanceof Error && error.name === "AbortError")) {
        throw error;
      }
    }
    await retryPause(delays[attempt], init?.signal ?? undefined);
  }
}

async function brokerError(response: Response) {
  const payload = await response.json().catch(() => null) as { error?: unknown; maxDepth?: unknown } | null;
  const message = typeof payload?.error === "string"
    ? payload.error
    : `The browser runtime request failed (HTTP ${response.status}).`;
  if (response.status === 429) {
    const maxDepth = typeof payload?.maxDepth === "number" ? payload.maxDepth : 32;
    throw new BrowserActionQueueFullError(maxDepth);
  }
  if (response.status === 409) throw new BrowserControlBusyError(message);
  if (response.status === 423) throw new BrowserRecoveryRequiredError(message);
  throw new Error(message);
}

function brokerJson(method: "POST", body: unknown, signal?: AbortSignal) {
  return { method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body), signal };
}

export async function readBrokerBrowserControl(session: BrowserBrokerSession): Promise<BrowserAgentPermit> {
  const response = await brokerFetch(session, "/control", { signal: AbortSignal.timeout(7_000) });
  if (!response.ok) await brokerError(response);
  return response.json();
}

export async function updateBrokerBrowserControl(session: BrowserBrokerSession, intent: { action: "claim"; minutes: number } | { action: "release" }) {
  const response = await brokerFetch(session, "/control", brokerJson("POST", intent, AbortSignal.timeout(7_000)));
  if (!response.ok) await brokerError(response);
  return ((await response.json()) as BrowserAgentPermit).control;
}

async function settleBrokerAction(session: BrowserBrokerSession, id: string) {
  // A lost response cannot establish that an already dispatched action stopped.
  for (;;) {
    const response = await brokerFetch(session, "/agent-action?" + new URLSearchParams({ id }), {
      method: "DELETE",
      signal: AbortSignal.timeout(3_000),
    }).catch(() => null);
    if (response?.status === 204) return;
    await response?.body?.cancel().catch(() => undefined);
    await retryPause(500);
  }
}

export async function executeBrokerAgentAction(
  session: BrowserBrokerSession,
  permit: BrowserAgentPermit,
  toolName: string,
  input: Record<string, unknown>,
  signal?: AbortSignal,
) {
  signal?.throwIfAborted();
  const grant = await brokerFetch(session, "/agent-reservation", brokerJson("POST", permit.epoch, AbortSignal.timeout(7_000)));
  if (!grant.ok) await brokerError(grant);
  const { id } = await grant.json() as { id: string };
  let cancellation: Promise<void> | undefined;
  const cancel = () => { cancellation ??= settleBrokerAction(session, id); };
  signal?.addEventListener("abort", cancel, { once: true });
  try {
    signal?.throwIfAborted();
    // Only the broker times out queue admission. A running tool must settle before returning.
    const response = await brokerFetch(session, "/agent-action", brokerJson("POST", { id, toolName, input }));
    if (!response.ok) await brokerError(response);
    const { result } = await response.json() as { result: { isError?: boolean; content?: unknown; structuredContent?: unknown } };
    signal?.throwIfAborted();
    return result;
  } catch (error) {
    cancel();
    await cancellation;
    throw error;
  } finally {
    signal?.removeEventListener("abort", cancel);
  }
}

export async function enqueueBrokerBrowserAction(session: BrowserBrokerSession, action: BrowserQueuedAction) {
  const response = await brokerFetch(session, "/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action }),
  });
  if (!response.ok) await brokerError(response);
  return await response.json() as { receipt: BrowserActionReceipt };
}

export async function readBrokerBrowserActionReceipt(
  session: BrowserBrokerSession,
  actionId: string,
  waitMs = 0,
) {
  const query = new URLSearchParams({ actionId, waitMs: String(waitMs) });
  const response = await brokerFetch(session, `/receipt?${query}`);
  if (response.status === 404) return null;
  if (!response.ok) await brokerError(response);
  const payload = await response.json() as { receipt: BrowserActionReceipt };
  return payload.receipt;
}

export async function readBrokerBrowserFrame(
  session: BrowserBrokerSession,
  knownRevision?: number,
): Promise<BrowserBrokerFrame | { revision: number; unchanged: true; durationMs: number }> {
  const query = new URLSearchParams();
  if (Number.isSafeInteger(knownRevision)) query.set("frameRevision", String(knownRevision));
  const response = await brokerFetch(session, `/frame?${query}`);
  if (!response.ok && response.status !== 204) await brokerError(response);
  const revision = Number.parseInt(response.headers.get("X-Fusion-Frame-Revision") ?? "0", 10);
  const durationMs = Number.parseInt(response.headers.get("X-Fusion-Frame-Duration") ?? "0", 10);
  if (response.status === 204) return { revision, unchanged: true, durationMs };
  const data = Buffer.from(await response.arrayBuffer());
  const mimeType = response.headers.get("Content-Type") ?? "image/jpeg";
  const width = Number.parseInt(response.headers.get("X-Fusion-Viewport-Width") ?? "1280", 10);
  const height = Number.parseInt(response.headers.get("X-Fusion-Viewport-Height") ?? "720", 10);
  return {
    frame: {
      src: `data:${mimeType};base64,${data.toString("base64")}`, data, mimeType, width, height,
      target: response.headers.get("X-Fusion-Frame-Target") ?? undefined,
    },
    revision,
    source: (response.headers.get("X-Fusion-Frame-Source") ?? "capture") as BrowserFrameRead["source"],
    durationMs,
  };
}

export async function invalidateBrokerBrowserFrame(session: BrowserBrokerSession) {
  const response = await brokerFetch(session, "/frame", { method: "DELETE" });
  if (!response.ok) await brokerError(response);
}

export async function resetBrokerBrowserSession(session: BrowserBrokerSession) {
  const response = await brokerFetch(session, "/session", { method: "DELETE" });
  if (!response.ok) await brokerError(response);
  if (response.status === 204) return undefined;
  return ((await response.json()) as { notice?: string }).notice;
}
