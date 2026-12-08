import { createHash } from "node:crypto";

export type BrowserQueuedAction =
  | { kind: "click-point"; x: number; y: number; frameTarget?: string }
  | { kind: "scroll"; deltaX: number; deltaY: number; frameTarget?: string }
  | { kind: "resize"; width: number; height: number };

export type BrowserActionStatus = "queued" | "running" | "succeeded" | "failed";

export type BrowserActionReceipt = {
  id: string;
  kind: BrowserQueuedAction["kind"];
  status: BrowserActionStatus;
  queuedAt: string;
  startedAt: string | null;
  completedAt: string | null;
  queueDepth: number;
  coalescedCount: number;
  error: string | null;
};

export type QueuedBrowserAction = {
  receipt: BrowserActionReceipt;
  completion: Promise<void>;
};

type QueueEntry = {
  action: BrowserQueuedAction;
  receiptId: string;
  completion: Promise<void>;
  resolve: () => void;
  reject: (error: unknown) => void;
  execute: (action: BrowserQueuedAction) => Promise<unknown>;
};

type SessionQueue = {
  running: QueueEntry | null;
  pending: QueueEntry[];
};

type ReceiptWaiter = {
  resolve: (receipt: BrowserActionReceipt | null) => void;
  timer: ReturnType<typeof setTimeout>;
};

export class BrowserActionQueueFullError extends Error {
  readonly maxDepth: number;

  constructor(maxDepth: number) {
    super(`The browser input queue is full (${maxDepth} actions). Wait for the page to catch up and retry.`);
    this.name = "BrowserActionQueueFullError";
    this.maxDepth = maxDepth;
  }
}

export class BrowserFrameTargetChangedError extends Error {
  constructor() {
    super("The active tab changed. Wait for the new frame and try again.");
  }
}

export type BrowserActionQueueOptions = {
  maxDepth?: number;
  receiptTtlMs?: number;
};

function coalesceAction(previous: BrowserQueuedAction, next: BrowserQueuedAction): BrowserQueuedAction | null {
  if (previous.kind === "scroll" && next.kind === "scroll" && previous.frameTarget === next.frameTarget) {
    return {
      ...next,
      deltaX: Math.max(-4_000, Math.min(4_000, previous.deltaX + next.deltaX)),
      deltaY: Math.max(-4_000, Math.min(4_000, previous.deltaY + next.deltaY)),
    };
  }
  if (previous.kind === "resize" && next.kind === "resize") return next;
  return null;
}

function safeFailureMessage(error: unknown) {
  if (error instanceof BrowserActionQueueFullError || error instanceof BrowserFrameTargetChangedError) return error.message;
  return "The browser action failed before the page could update.";
}

export class BrowserActionQueue {
  private readonly sessions = new Map<string, SessionQueue>();
  private readonly receipts = new Map<string, Map<string, BrowserActionReceipt>>();
  private readonly receiptWaiters = new Map<string, Map<string, Set<ReceiptWaiter>>>();
  private sequence = 0;
  readonly maxDepth: number;
  readonly receiptTtlMs: number;

  constructor(options: BrowserActionQueueOptions = {}) {
    this.maxDepth = Math.max(1, Math.min(128, options.maxDepth ?? 32));
    this.receiptTtlMs = Math.max(5_000, Math.min(600_000, options.receiptTtlMs ?? 60_000));
  }

  depth(sessionKey: string) {
    const session = this.sessions.get(sessionKey);
    return session ? session.pending.length + (session.running ? 1 : 0) : 0;
  }

  cancelPending(sessionKey: string, error: Error) {
    const session = this.sessions.get(sessionKey);
    if (!session) return;
    for (const entry of session.pending.splice(0)) {
      const receipt = this.receipts.get(sessionKey)?.get(entry.receiptId);
      if (receipt) this.writeReceipt(sessionKey, {
        ...receipt,
        status: "failed",
        completedAt: new Date().toISOString(),
        queueDepth: this.depth(sessionKey),
        error: error.message,
      });
      entry.reject(error);
    }
  }

  receipt(sessionKey: string, receiptId: string, now = Date.now()) {
    this.pruneReceipts(sessionKey, now);
    const receipt = this.receipts.get(sessionKey)?.get(receiptId);
    return receipt ? { ...receipt } : null;
  }

  async waitForReceipt(sessionKey: string, receiptId: string, timeoutMs = 20_000) {
    const current = this.receipt(sessionKey, receiptId);
    if (!current || current.status === "succeeded" || current.status === "failed") return current;
    const boundedTimeout = Math.max(25, Math.min(30_000, Math.floor(timeoutMs)));
    return new Promise<BrowserActionReceipt | null>((resolve) => {
      const byReceipt = this.receiptWaiters.get(sessionKey) ?? new Map<string, Set<ReceiptWaiter>>();
      const waiters = byReceipt.get(receiptId) ?? new Set<ReceiptWaiter>();
      const waiter: ReceiptWaiter = {
        resolve,
        timer: setTimeout(() => {
          waiters.delete(waiter);
          if (waiters.size === 0) byReceipt.delete(receiptId);
          if (byReceipt.size === 0) this.receiptWaiters.delete(sessionKey);
          resolve(this.receipt(sessionKey, receiptId));
        }, boundedTimeout),
      };
      waiters.add(waiter);
      byReceipt.set(receiptId, waiters);
      this.receiptWaiters.set(sessionKey, byReceipt);
    });
  }

  enqueue(
    sessionKey: string,
    action: BrowserQueuedAction,
    execute: (action: BrowserQueuedAction) => Promise<unknown>,
    now = Date.now(),
  ): QueuedBrowserAction {
    this.pruneReceipts(sessionKey, now);
    const session = this.sessions.get(sessionKey) ?? { running: null, pending: [] };
    this.sessions.set(sessionKey, session);

    const tail = session.pending.at(-1);
    if (tail) {
      const coalesced = coalesceAction(tail.action, action);
      if (coalesced) {
        tail.action = coalesced;
        const current = this.receipts.get(sessionKey)?.get(tail.receiptId);
        if (current) {
          this.writeReceipt(sessionKey, {
            ...current,
            queueDepth: this.depth(sessionKey),
            coalescedCount: current.coalescedCount + 1,
          });
        }
        return {
          receipt: this.receipt(sessionKey, tail.receiptId, now)!,
          completion: tail.completion,
        };
      }
    }

    if (this.depth(sessionKey) >= this.maxDepth) throw new BrowserActionQueueFullError(this.maxDepth);

    this.sequence += 1;
    const receiptId = createHash("sha256")
      .update(sessionKey)
      .update("\0")
      .update(String(now))
      .update("\0")
      .update(String(this.sequence))
      .digest("hex")
      .slice(0, 24);
    let resolve!: () => void;
    let reject!: (error: unknown) => void;
    const completion = new Promise<void>((complete, fail) => {
      resolve = complete;
      reject = fail;
    });
    const entry: QueueEntry = { action, receiptId, completion, resolve, reject, execute };
    session.pending.push(entry);
    this.writeReceipt(sessionKey, {
      id: receiptId,
      kind: action.kind,
      status: "queued",
      queuedAt: new Date(now).toISOString(),
      startedAt: null,
      completedAt: null,
      queueDepth: this.depth(sessionKey),
      coalescedCount: 1,
      error: null,
    });
    void this.drain(sessionKey);
    return { receipt: this.receipt(sessionKey, receiptId, now)!, completion };
  }

  private async drain(sessionKey: string) {
    const session = this.sessions.get(sessionKey);
    if (!session || session.running) return;
    const entry = session.pending.shift();
    if (!entry) {
      this.sessions.delete(sessionKey);
      return;
    }
    session.running = entry;
    const startedAt = Date.now();
    const current = this.receipts.get(sessionKey)?.get(entry.receiptId);
    if (current) {
      this.writeReceipt(sessionKey, {
        ...current,
        status: "running",
        startedAt: new Date(startedAt).toISOString(),
        queueDepth: this.depth(sessionKey),
      });
    }
    try {
      await entry.execute(entry.action);
      this.completeReceipt(sessionKey, entry.receiptId, "succeeded", null);
      entry.resolve();
    } catch (error) {
      this.completeReceipt(sessionKey, entry.receiptId, "failed", safeFailureMessage(error));
      entry.reject(error);
    } finally {
      session.running = null;
      if (session.pending.length === 0) this.sessions.delete(sessionKey);
      else void this.drain(sessionKey);
    }
  }

  private completeReceipt(sessionKey: string, receiptId: string, status: "succeeded" | "failed", error: string | null) {
    const current = this.receipts.get(sessionKey)?.get(receiptId);
    if (!current) return;
    this.writeReceipt(sessionKey, {
      ...current,
      status,
      completedAt: new Date().toISOString(),
      queueDepth: Math.max(0, this.depth(sessionKey) - 1),
      error,
    });
  }

  private writeReceipt(sessionKey: string, receipt: BrowserActionReceipt) {
    const sessionReceipts = this.receipts.get(sessionKey) ?? new Map<string, BrowserActionReceipt>();
    sessionReceipts.set(receipt.id, receipt);
    this.receipts.set(sessionKey, sessionReceipts);
    if (receipt.status !== "succeeded" && receipt.status !== "failed") return;
    const waiters = this.receiptWaiters.get(sessionKey)?.get(receipt.id);
    if (!waiters) return;
    for (const waiter of waiters) {
      clearTimeout(waiter.timer);
      waiter.resolve({ ...receipt });
    }
    this.receiptWaiters.get(sessionKey)?.delete(receipt.id);
    if (this.receiptWaiters.get(sessionKey)?.size === 0) this.receiptWaiters.delete(sessionKey);
  }

  private pruneReceipts(sessionKey: string, now: number) {
    const sessionReceipts = this.receipts.get(sessionKey);
    if (!sessionReceipts) return;
    for (const [receiptId, receipt] of sessionReceipts) {
      if (!receipt.completedAt) continue;
      if (now - Date.parse(receipt.completedAt) >= this.receiptTtlMs) sessionReceipts.delete(receiptId);
    }
    if (sessionReceipts.size === 0) this.receipts.delete(sessionKey);
  }
}
