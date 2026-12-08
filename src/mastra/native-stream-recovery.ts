import { setTimeout as pause } from "node:timers/promises";
import { NativeProviderStreamDisconnectedError } from "./native-reasoning-response";

const recovery = "fusion-stream-recovery";
const run = "fusion-run-id";
const protocol = "sse-v1";
const validID = /^[A-Za-z0-9_-]{1,128}$/;
const serial = /^(?:0|[1-9][0-9]{0,14})$/;
const eventLimit = 1_048_576;
const delays = [0, 250, 750, 1750, 3500, 5000];

export function nativeRecoveryStreamSuffix(target: string, completion: string, cursor: string | null): string | undefined {
  if (cursor === null || !serial.test(cursor) || !target.startsWith(completion + "/") || !target.endsWith("/stream")) return;
  const id = target.slice(completion.length + 1, -"/stream".length);
  return validID.test(id) ? "/" + id + "/stream" : undefined;
}

function isEventStream(response: Response): boolean {
  return response.ok && response.body !== null &&
    response.headers.get("content-type")?.split(";")[0].trim().toLowerCase() === "text/event-stream";
}

function disconnected(): NativeProviderStreamDisconnectedError {
  return new NativeProviderStreamDisconnectedError();
}

function parseRecord(record: string) {
  let sequence: string | undefined;
  let data: string | undefined;
  for (const line of record.split(/\r?\n/)) {
    if (!line || line.startsWith(":")) continue;
    const separator = line.indexOf(":");
    const value = line.slice(separator + 1).replace(/^ /, "");
    if (separator === 2 && line.startsWith("id:") && sequence === undefined) sequence = value;
    else if (separator === 4 && line.startsWith("data:") && data === undefined) data = value;
    else throw disconnected();
  }
  if (sequence === undefined && data === undefined) return;
  if (data === undefined || sequence === undefined || sequence === "0" || !serial.test(sequence)) throw disconnected();
  const done = data === "[DONE]";
  let frame;
  if (!done) {
    try { frame = JSON.parse(data); } catch { throw disconnected(); }
    if (!frame || typeof frame !== "object") throw disconnected();
  }
  const terminal = Boolean(frame?.error || (Array.isArray(frame?.choices)
    && frame.choices.some((choice: { finish_reason?: unknown }) => typeof choice?.finish_reason === "string" && choice.finish_reason)));
  return { sequence: Number(sequence), data, terminal, done };
}

/** Only the original endpoint can advertise a retained numbered SSE stream. */
export function nativeRecoverableResponse(
  initial: Response, completion: string, transport: typeof fetch, initialHeaders: HeadersInit | undefined, parent?: AbortSignal | null,
): Response {
  const id = initial.headers.get(run);
  if (!id || !validID.test(id) || initial.headers.get(recovery) !== protocol || !isEventStream(initial)) return initial;
  const destination = completion + "/" + id + "/stream";
  const stop = new AbortController();
  const signal = parent ? AbortSignal.any([parent, stop.signal]) : stop.signal;
  const authorization = new Headers(initialHeaders).get("authorization");
  let cursor = 0;
  let terminal = false;
  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  const encoder = new TextEncoder();

  async function* read(response: Response): AsyncGenerator<Uint8Array> {
    const current = response.body!.getReader();
    reader = current;
    const decoder = new TextDecoder("utf-8", { fatal: true });
    let pending = "";
    try {
      for (;;) {
        signal.throwIfAborted();
        let next;
        try { next = await current.read(); }
        catch { signal.throwIfAborted(); return; }
        if (next.done) return;
        pending += decoder.decode(next.value, { stream: true });
        let separator;
        while ((separator = /\r?\n\r?\n/.exec(pending))) {
          if (separator.index > eventLimit) throw disconnected();
          const event = parseRecord(pending.slice(0, separator.index));
          pending = pending.slice(separator.index + separator[0].length);
          if (!event || event.sequence <= cursor) continue;
          if (event.sequence !== cursor + 1) throw disconnected();
          cursor = event.sequence;
          terminal ||= event.terminal;
          yield encoder.encode("data: " + event.data + "\n\n");
          if (event.done) {
            if (!terminal) throw disconnected();
            return;
          }
        }
        if (pending.length > eventLimit) throw disconnected();
      }
    } finally {
      await current.cancel().catch(() => undefined);
      if (reader === current) reader = undefined;
    }
  }

  async function* frames(): AsyncGenerator<Uint8Array> {
    yield* read(initial);
    if (terminal) return;
    for (const delay of delays) {
      if (delay) await pause(delay, undefined, { signal });
      signal.throwIfAborted();
      const attempt = new AbortController();
      const timer = setTimeout(() => attempt.abort(), 2000);
      let response: Response;
      try {
        const headers = new Headers({ accept: "text/event-stream", "last-event-id": String(cursor) });
        if (authorization !== null) headers.set("authorization", authorization);
        response = await transport(destination, { method: "GET", headers, redirect: "error",
          signal: AbortSignal.any([signal, attempt.signal]) });
      } catch {
        signal.throwIfAborted();
        continue;
      } finally { clearTimeout(timer); }
      if (!isEventStream(response) || response.headers.get(recovery) !== protocol || response.headers.get(run) !== id) {
        await response.body?.cancel().catch(() => undefined);
        if (response.status !== 202 && response.status !== 204 && response.status !== 503) throw disconnected();
        continue;
      }
      yield* read(response);
      if (terminal) return;
    }
    throw disconnected();
  }

  const source = frames();
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      try {
        const next = await source.next();
        if (next.done) controller.close();
        else controller.enqueue(next.value);
      } catch (error) { controller.error(error); }
    },
    async cancel() {
      stop.abort();
      await reader?.cancel().catch(() => undefined);
      await source.return(undefined);
    },
  });
  return new Response(body, { status: initial.status, statusText: initial.statusText, headers: initial.headers });
}
