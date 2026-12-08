import { NativeAuthError } from "./errors";

/** The SDK clears its own deadline at headers; keep ours through the complete body. */
export function createNativeWorkosFetch(options: { fetchFn?: typeof fetch; timeoutMs?: number; maxBytes?: number } = {}): typeof fetch {
  const fetchFn = options.fetchFn ?? globalThis.fetch;
  const timeoutMs = options.timeoutMs ?? 5000;
  const maxBytes = options.maxBytes ?? 1_048_576;
  return async (input, init) => {
    const controller = new AbortController();
    const sourceSignal = init?.signal ?? (input instanceof Request ? input.signal : undefined);
    const abort = () => controller.abort();
    let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
    const expired = new Promise<never>((_, reject) => {
      controller.signal.addEventListener("abort", () => {
        void reader?.cancel().catch(() => undefined);
        reject(new NativeAuthError("backend_unavailable"));
      }, { once: true });
    });
    sourceSignal?.addEventListener("abort", abort, { once: true });
    if (sourceSignal?.aborted) abort();
    const timer = setTimeout(abort, timeoutMs);
    async function completeResponse() {
      if (controller.signal.aborted) throw new NativeAuthError("backend_unavailable");
      const response = await fetchFn(input, { ...init, signal: controller.signal, redirect: "error" });
      reader = response.body?.getReader();
      try {
        if (controller.signal.aborted) throw new NativeAuthError("backend_unavailable");
        const declared = Number(response.headers.get("content-length"));
        if (Number.isFinite(declared) && declared > maxBytes) throw new NativeAuthError("backend_unavailable");
        const chunks: Uint8Array[] = [];
        let length = 0;
        if (reader) while (true) {
          const next = await reader.read();
          if (next.done) break;
          length += next.value.byteLength;
          if (length > maxBytes) throw new NativeAuthError("backend_unavailable");
          chunks.push(next.value);
        }
        if (controller.signal.aborted) throw new NativeAuthError("backend_unavailable");
        const bytes = new Uint8Array(length);
        let offset = 0;
        for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
        return new Response(response.body ? bytes : null, { status: response.status, statusText: response.statusText, headers: response.headers });
      } finally {
        await reader?.cancel().catch(() => undefined);
        reader?.releaseLock();
      }
    }
    try { return await Promise.race([completeResponse(), expired]); }
    catch { controller.abort(); throw new NativeAuthError("backend_unavailable"); }
    finally { clearTimeout(timer); sourceSignal?.removeEventListener("abort", abort); }
  };
}
