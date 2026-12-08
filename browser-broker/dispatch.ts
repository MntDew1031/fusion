import { randomUUID } from "node:crypto";

export type BrowserEpoch = { leaseId: string; generation: number };

export class BrowserDispatchConflict extends Error {}

const userControl = () => new BrowserDispatchConflict("The user has control of the browser.");

type Waiting = {
  cancel: (reason: unknown) => void;
  start: () => void;
};

export class BrowserDispatch {
  private version = { leaseId: randomUUID(), generation: 0 };
  private expiresAt = 0;
  private expiry?: ReturnType<typeof setTimeout>;
  private takeover = false;
  private blocked = false;
  private restarting = false;
  private snapshotRequired = false;
  private snapshotCurrent = false;
  private waiting = new Set<Waiting>();
  private running?: Promise<unknown>;

  private readonly limit: number;
  private readonly takeoverWaitMs: number;
  private readonly onRotate?: () => void;

  constructor(limit: number, takeoverWaitMs = 5_000, onRotate?: () => void) {
    this.limit = limit;
    this.takeoverWaitMs = takeoverWaitMs;
    this.onRotate = onRotate;
  }

  get epoch(): BrowserEpoch {
    this.state();
    return { ...this.version };
  }

  get depth() { return this.waiting.size + Number(Boolean(this.running)); }
  get needsSnapshot() { return this.snapshotRequired && !this.snapshotCurrent; }
  get holdsControlSlot() { return this.takeover || this.state().mode === "user"; }
  get isFenced() { return this.blocked || this.restarting; }
  get canEvict() { return this.depth === 0 && !this.takeover && !this.isFenced && !this.expiresAt; }

  state(now = Date.now()) {
    if (this.expiresAt && this.expiresAt <= now) this.release();
    return {
      mode: this.expiresAt ? "user" as const : "shared" as const,
      expiresAt: this.expiresAt ? new Date(this.expiresAt).toISOString() : null,
      remainingSeconds: Math.ceil(Math.max(0, this.expiresAt - now) / 1_000),
    };
  }

  assertCurrent(epoch: BrowserEpoch, signal: AbortSignal | null, agent: boolean) {
    const state = this.state();
    if (epoch.leaseId !== this.version.leaseId || epoch.generation !== this.version.generation
      || this.takeover || (agent && state.mode === "user")) throw userControl();
    if (this.isFenced) throw new BrowserDispatchConflict("The browser runtime has an action whose completion is unconfirmed.");
    signal?.throwIfAborted();
  }

  private rotate() {
    this.version = { leaseId: randomUUID(), generation: this.version.generation + 1 };
    this.snapshotRequired = true;
    this.snapshotCurrent = false;
    for (const queued of this.waiting) queued.cancel(userControl());
    this.onRotate?.();
  }

  private clearExpiry() {
    clearTimeout(this.expiry);
    this.expiresAt = 0;
  }

  private hold(durationMs: number) {
    this.clearExpiry();
    this.expiresAt = Date.now() + durationMs;
    this.expiry = setTimeout(() => this.release(), durationMs);
    this.expiry.unref();
    return this.state();
  }

  async claim(durationMs: number) {
    const state = this.state();
    if (this.isFenced || this.takeover) throw new BrowserDispatchConflict("A browser action is finishing. Try taking control again shortly.");
    if (state.mode === "user") return this.hold(durationMs);
    this.takeover = true;
    this.rotate();
    let timeout: ReturnType<typeof setTimeout> | undefined;
    try {
      if (this.running) {
        await Promise.race([
          this.running.catch(() => undefined),
          new Promise<never>((_, reject) => {
            timeout = setTimeout(() => reject(new BrowserDispatchConflict("A browser action is still finishing. Try taking control again.")), this.takeoverWaitMs);
          }),
        ]);
      }
      if (this.blocked || this.depth !== 0) throw new BrowserDispatchConflict("The browser could not confirm an empty action queue.");
      return this.hold(durationMs);
    } finally {
      clearTimeout(timeout);
      this.takeover = false;
    }
  }

  release() {
    if (this.expiresAt) {
      this.clearExpiry();
      this.rotate();
    }
    return this.state();
  }

  fence() {
    this.blocked = true;
    this.rotate();
  }

  reset(): void;
  reset(teardown: () => Promise<void>): Promise<boolean>;
  reset(teardown?: () => Promise<void>) {
    if (this.restarting || this.takeover || this.running || (this.blocked && !teardown)) {
      throw new BrowserDispatchConflict("The browser still has an unsettled action.");
    }
    if (teardown) return this.restart(teardown);
    this.clearExpiry();
    this.rotate();
  }

  private async restart(teardown: () => Promise<void>) {
    const wasFenced = this.blocked;
    this.restarting = true;
    try {
      await teardown();
      this.blocked = false;
      this.clearExpiry();
      this.rotate();
      return wasFenced;
    } finally {
      this.restarting = false;
    }
  }

  async run<T>(
    epoch: BrowserEpoch,
    signal: AbortSignal | null,
    agent: boolean,
    execute: (check: () => void) => Promise<T>,
    snapshot = false,
  ): Promise<T> {
    const check = () => this.assertCurrent(epoch, signal, agent);
    check();
    if (this.depth >= this.limit) throw new BrowserDispatchConflict("The browser action queue is full.");
    return new Promise<T>((resolve, reject) => {
      const abort = () => entry.cancel(signal?.reason);
      const remove = () => {
        this.waiting.delete(entry);
        signal?.removeEventListener("abort", abort);
      };
      const entry: Waiting = {
        cancel: (reason) => { remove(); reject(reason); },
        start: () => {
          remove();
          // Defer execution until the running promise is visible to takeover.
          const work = Promise.resolve().then(async () => {
            check();
            if (agent && !snapshot && this.snapshotRequired && !this.snapshotCurrent) {
              throw new BrowserDispatchConflict("Take a fresh snapshot before using this browser session.");
            }
            const result = await execute(check);
            signal?.throwIfAborted();
            if (agent && snapshot && epoch.leaseId !== this.version.leaseId) throw userControl();
            if (agent && snapshot && epoch.leaseId === this.version.leaseId && !signal?.aborted
              && !(result && typeof result === "object" && "isError" in result && result.isError)) this.snapshotCurrent = true;
            return result;
          });
          this.running = work;
          const finish = () => {
            this.running = undefined;
            this.waiting.values().next().value?.start();
          };
          void work.then(
            (value) => { finish(); resolve(value); },
            (error) => { finish(); reject(error); },
          );
        },
      };
      this.waiting.add(entry);
      signal?.addEventListener("abort", abort, { once: true });
      if (!this.running) entry.start();
    });
  }
}
