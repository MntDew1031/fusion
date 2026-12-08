type OwnedResponse = {
  reader: ReadableStreamDefaultReader<Uint8Array>;
  complete: boolean;
  cancellation?: Promise<void>;
};

export class NativeProviderCleanupError extends Error {
  constructor() { super("Native summary response cleanup could not be confirmed."); this.name = "NativeProviderCleanupError"; }
}

/** One nested inference owns every returned response reader until close joins
 * cancellation, even if the SDK rejects before finishing its own cleanup. */
export class NativeProviderResponseScope {
  readonly maximumBytes: number;
  readonly #responses: OwnedResponse[] = [];
  readonly #requests = new Set<Promise<Response>>();
  readonly #abort = new AbortController();
  #closed = false;
  #closing?: Promise<void>;
  constructor(maximumBytes: number) {
    if (!Number.isSafeInteger(maximumBytes) || maximumBytes < 4096 || maximumBytes > 1_048_576) {
      throw new Error("Native provider response limit is invalid.");
    }
    this.maximumBytes = maximumBytes;
  }
  #cancel(response: OwnedResponse): Promise<void> {
    if (response.cancellation) return response.cancellation;
    if (response.complete) return Promise.resolve();
    response.cancellation = Promise.resolve().then(() => response.reader.cancel("Native summary response ended."))
      .finally(() => { response.complete = true; });
    return response.cancellation;
  }
  fetch(input: RequestInfo | URL, init?: RequestInit, transport = fetch): Promise<Response> {
    if (this.#closed) return Promise.reject(new Error("Native summary response ended."));
    const callerSignal = init?.signal ?? (input instanceof Request ? input.signal : undefined);
    const signal = callerSignal ? AbortSignal.any([callerSignal, this.#abort.signal]) : this.#abort.signal;
    const flight = Promise.resolve().then(() => transport(input, { ...init, signal })).then(response => this.wrap(response));
    this.#requests.add(flight);
    void flight.then(() => this.#requests.delete(flight), () => this.#requests.delete(flight));
    return flight;
  }
  async wrap(response: Response): Promise<Response> {
    if (!response.body) {
      if (this.#closed) throw new Error("Native summary response ended.");
      return response;
    }
    const owned: OwnedResponse = { reader: response.body.getReader(), complete: false };
    this.#responses.push(owned);
    if (this.#closed) {
      await this.#cancel(owned);
      throw new Error("Native summary response ended.");
    }
    let bytes = 0;
    const body = new ReadableStream<Uint8Array>({
      pull: async controller => {
        try {
          const next = await owned.reader.read();
          if (next.done) {
            // A concurrent cancellation may resolve read before its underlying
            // cancel callback settles. Keep that original promise authoritative.
            if (owned.cancellation) await owned.cancellation;
            owned.complete = true; controller.close(); return;
          }
          bytes += next.value.byteLength;
          if (bytes > this.maximumBytes) {
            await this.#cancel(owned);
            controller.error(new Error("Native provider response limit exceeded."));
            return;
          }
          controller.enqueue(next.value);
        } catch (error) { controller.error(error); }
      },
      cancel: async () => { await this.#cancel(owned); },
    });
    return new Response(body, { status: response.status, statusText: response.statusText, headers: response.headers });
  }
  close(): Promise<void> {
    this.#closed = true;
    this.#abort.abort();
    return this.#closing ??= (async () => {
      // Include fetches still waiting for headers, not just existing readers.
      await Promise.allSettled([...this.#requests]);
      const results = await Promise.allSettled(this.#responses.map(response => this.#cancel(response)));
      if (results.some(result => result.status === "rejected")) throw new NativeProviderCleanupError();
    })();
  }
}
