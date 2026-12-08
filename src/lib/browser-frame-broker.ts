export type BrowserFrameValue = {
  src: string;
  data: Buffer;
  mimeType: string;
  width: number;
  height: number;
  target?: string;
};

export type BrowserFrameRead = {
  frame: BrowserFrameValue;
  revision: number;
  source: "capture" | "inflight" | "cache";
};

type BrowserFrameEntry = {
  generation: number;
  revision: number;
  cached: { frame: BrowserFrameValue; capturedAt: number; generation: number } | null;
  inflight: { promise: Promise<BrowserFrameRead>; generation: number } | null;
  usedAt: number;
};

export type BrowserFrameBrokerOptions = {
  maxAgeMs?: number;
  maxEntries?: number;
  nextRevision?: (key: string) => number;
};

/**
 * Coordinates expensive browser raster captures inside the session-owning
 * browser broker. Multiple docked/pop-out panes frequently request the same
 * frame at once; joining that work prevents duplicate Playwright screenshots
 * from competing with pointer and keyboard input.
 */
export class BrowserFrameBroker {
  private readonly entries = new Map<string, BrowserFrameEntry>();
  private readonly maxAgeMs: number;
  private readonly maxEntries: number;
  private readonly nextRevision?: (key: string) => number;

  constructor(options: BrowserFrameBrokerOptions = {}) {
    this.maxAgeMs = Math.max(0, options.maxAgeMs ?? 120);
    this.maxEntries = Math.max(1, options.maxEntries ?? 48);
    this.nextRevision = options.nextRevision;
  }

  async read(
    key: string,
    capture: () => Promise<BrowserFrameValue>,
    now = Date.now(),
  ): Promise<BrowserFrameRead> {
    const entry = this.entry(key, now);
    const cached = entry.cached;
    if (
      cached
      && cached.generation === entry.generation
      && now - cached.capturedAt <= this.maxAgeMs
    ) {
      return { frame: cached.frame, revision: entry.revision, source: "cache" };
    }

    if (entry.inflight?.generation === entry.generation) {
      const joined = await entry.inflight.promise;
      return { ...joined, source: "inflight" };
    }

    const generation = entry.generation;
    const promise = capture().then((frame) => {
      const current = this.entries.get(key);
      if (current && current.generation === generation) {
        const previous = current.cached?.generation === generation ? current.cached.frame : null;
        if (
          previous
          && previous.target === frame.target
          && previous.mimeType === frame.mimeType
          && previous.width === frame.width
          && previous.height === frame.height
          && previous.data.equals(frame.data)
        ) {
          current.cached = { frame, capturedAt: Date.now(), generation };
          current.usedAt = Date.now();
          return { frame, revision: current.revision, source: "capture" as const };
        }
        current.revision = this.nextRevision?.(key) ?? current.revision + 1;
        current.cached = { frame, capturedAt: Date.now(), generation };
        current.usedAt = Date.now();
        return { frame, revision: current.revision, source: "capture" as const };
      }
      return { frame, revision: current?.revision ?? entry.revision, source: "capture" as const };
    }).finally(() => {
      const current = this.entries.get(key);
      if (current?.inflight?.promise === promise) current.inflight = null;
    });

    entry.inflight = { promise, generation };
    return promise;
  }

  invalidate(key: string, now = Date.now()) {
    const entry = this.entry(key, now);
    entry.generation += 1;
    entry.cached = null;
    entry.usedAt = now;
  }

  remove(key: string) {
    this.entries.delete(key);
  }

  size() {
    return this.entries.size;
  }

  private entry(key: string, now: number) {
    const existing = this.entries.get(key);
    if (existing) {
      existing.usedAt = now;
      return existing;
    }
    while (this.entries.size >= this.maxEntries) {
      const oldest = [...this.entries.entries()].sort((left, right) => left[1].usedAt - right[1].usedAt)[0];
      if (!oldest) break;
      this.entries.delete(oldest[0]);
    }
    const created: BrowserFrameEntry = {
      generation: 0,
      revision: 0,
      cached: null,
      inflight: null,
      usedAt: now,
    };
    this.entries.set(key, created);
    return created;
  }
}

export function browserFrameKey(ownerId: string, threadId: string, workspaceKey: string) {
  return JSON.stringify([ownerId, threadId, workspaceKey]);
}
