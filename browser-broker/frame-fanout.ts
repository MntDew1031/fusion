export type BrowserFrameFanoutSubscription = {
  drain(): void;
  unsubscribe(): void;
};

type Subscriber = {
  readonly write: (packet: Uint8Array) => boolean;
  blocked: boolean;
  pending: Uint8Array | null;
};

/**
 * Broadcasts the newest browser frame to any number of UI consumers without
 * allowing one slow tab to delay Chromium or the other tabs. Node accepts a
 * packet into a response buffer before write() returns false, so later frames
 * are coalesced to a single pending packet until that response drains.
 */
export class BrowserFrameFanout {
  private readonly subscribers = new Map<symbol, Subscriber>();
  private latestPacket: Uint8Array | null = null;

  publish(packet: Uint8Array) {
    this.latestPacket = packet;
    for (const [id, subscriber] of this.subscribers) this.offer(id, subscriber, packet);
  }

  subscribe(write: (packet: Uint8Array) => boolean): BrowserFrameFanoutSubscription {
    const id = Symbol("browser-frame-subscriber");
    const subscriber: Subscriber = { write, blocked: false, pending: null };
    this.subscribers.set(id, subscriber);
    if (this.latestPacket) this.offer(id, subscriber, this.latestPacket);
    return {
      drain: () => {
        const current = this.subscribers.get(id);
        if (!current) return;
        current.blocked = false;
        const pending = current.pending;
        current.pending = null;
        if (pending) this.offer(id, current, pending);
      },
      unsubscribe: () => this.subscribers.delete(id),
    };
  }

  get size() {
    return this.subscribers.size;
  }

  private offer(id: symbol, subscriber: Subscriber, packet: Uint8Array) {
    if (!this.subscribers.has(id)) return;
    if (subscriber.blocked) {
      subscriber.pending = packet;
      return;
    }
    subscriber.blocked = !subscriber.write(packet);
  }
}
