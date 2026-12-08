export type BrowserSessionIdentity = {
  ownerId: string;
  threadId: string;
  workspaceKey: string;
};

type BrowserDestinationEntry = {
  url: string;
  usedAt: number;
};

export type BrowserSessionContinuityOptions = {
  maxEntries?: number;
  ttlMs?: number;
};

const DEFAULT_MAX_ENTRIES = 256;
const DEFAULT_TTL_MS = 30 * 60_000;

function identityKey(identity: BrowserSessionIdentity) {
  return JSON.stringify([identity.ownerId, identity.threadId, identity.workspaceKey]);
}

function recoverableHttpDestination(value: string) {
  try {
    const url = new URL(value);
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) return null;
    // Fragments are client-only state and frequently contain transient tokens.
    // They are unnecessary for recovering the loaded network document.
    url.hash = "";
    return url.href.slice(0, 2_048);
  } catch {
    return null;
  }
}

/**
 * Keeps only the last safe network destination for a live Fusion browser
 * identity. This deliberately remains process-local: it survives an isolated
 * browser worker replacement without writing URLs, cookies, page content, or
 * screenshots to disk.
 */
export class BrowserSessionContinuity {
  private readonly destinations = new Map<string, BrowserDestinationEntry>();
  private readonly restores = new Map<string, Promise<boolean>>();
  private readonly maxEntries: number;
  private readonly ttlMs: number;

  constructor(options: BrowserSessionContinuityOptions = {}) {
    this.maxEntries = Math.max(1, options.maxEntries ?? DEFAULT_MAX_ENTRIES);
    this.ttlMs = Math.max(1_000, options.ttlMs ?? DEFAULT_TTL_MS);
  }

  remember(identity: BrowserSessionIdentity, value: string, now = Date.now()) {
    const url = recoverableHttpDestination(value);
    if (!url) return false;
    const key = identityKey(identity);
    this.destinations.delete(key);
    this.destinations.set(key, { url, usedAt: now });
    this.prune(now);
    return true;
  }

  recall(identity: BrowserSessionIdentity, now = Date.now()) {
    const key = identityKey(identity);
    const entry = this.destinations.get(key);
    if (!entry) return null;
    if (now - entry.usedAt > this.ttlMs) {
      this.destinations.delete(key);
      return null;
    }
    entry.usedAt = now;
    return entry.url;
  }

  forget(identity: BrowserSessionIdentity) {
    const key = identityKey(identity);
    this.destinations.delete(key);
    this.restores.delete(key);
  }

  async restore(
    identity: BrowserSessionIdentity,
    currentUrl: string,
    navigate: (url: string) => Promise<void>,
    now = Date.now(),
  ) {
    if (this.remember(identity, currentUrl, now)) return false;
    const destination = this.recall(identity, now);
    if (!destination) return false;

    const key = identityKey(identity);
    const existing = this.restores.get(key);
    if (existing) return existing;

    const restore = navigate(destination)
      .then(() => true)
      .finally(() => {
        if (this.restores.get(key) === restore) this.restores.delete(key);
      });
    this.restores.set(key, restore);
    return restore;
  }

  size() {
    return this.destinations.size;
  }

  private prune(now: number) {
    for (const [key, entry] of this.destinations) {
      if (now - entry.usedAt > this.ttlMs) this.destinations.delete(key);
    }
    while (this.destinations.size > this.maxEntries) {
      const oldest = this.destinations.keys().next().value as string | undefined;
      if (!oldest) break;
      this.destinations.delete(oldest);
    }
  }
}

export const browserSessionContinuity = new BrowserSessionContinuity();
