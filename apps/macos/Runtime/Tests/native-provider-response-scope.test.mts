import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { test } from "node:test";
import { NativeProviderCleanupError, NativeProviderResponseScope } from "../../../../src/mastra/native-provider-response-scope";

const encode = (text: string) => new TextEncoder().encode(text);

function deferred<T,>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(resolvePromise => { resolve = resolvePromise; });
  return { promise, resolve };
}

function responseFromChunks(chunks: readonly Uint8Array[], init?: ResponseInit) {
  return new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) controller.enqueue(chunk);
      controller.close();
    },
  }), init);
}

test("response scope rejects invalid limits and preserves valid status, headers, and 204 null bodies", async () => {
  for (const invalid of [4095, 1_048_577, 1.5, Number.NaN]) {
    assert.throws(() => new NativeProviderResponseScope(invalid), /response limit is invalid/);
  }
  const scope = new NativeProviderResponseScope(4096);
  const original = new Response(null, { status: 204, headers: { "x-native-fixture": "present" } });
  const wrapped = await scope.wrap(original);
  assert.equal(wrapped, original);
  assert.equal(wrapped.status, 204);
  assert.equal(wrapped.headers.get("x-native-fixture"), "present");
  assert.equal(wrapped.body, null);
  assert.equal(await wrapped.text(), "");
  await scope.close();
});

test("response scope enforces the cumulative limit for one oversized chunk and many SSE/reasoning chunks", async () => {
  for (const chunks of [
    [encode("x".repeat(4097))],
    [encode("x".repeat(2048)), encode("y".repeat(2048)), encode("z")],
    Array.from({ length: 16 }, (_, index) => encode(`data: {\"reasoning\":\"${index}:${"x".repeat(300)}\"}\n\n`)),
  ]) {
    const scope = new NativeProviderResponseScope(4096);
    const wrapped = await scope.wrap(responseFromChunks(chunks));
    await assert.rejects(wrapped.arrayBuffer(), /response limit exceeded/);
    await scope.close();
  }
});

test("response scope preserves non-2xx response metadata while rejecting an oversized JSON body", async () => {
  const scope = new NativeProviderResponseScope(4096);
  const wrapped = await scope.wrap(responseFromChunks(
    [encode(`{\"error\":\"${"x".repeat(5000)}\"}`)],
    { status: 429, statusText: "Rate Limited", headers: { "content-type": "application/json", "x-request-id": "fixture" } },
  ));
  assert.equal(wrapped.status, 429);
  assert.equal(wrapped.statusText, "Rate Limited");
  assert.equal(wrapped.headers.get("content-type"), "application/json");
  assert.equal(wrapped.headers.get("x-request-id"), "fixture");
  await assert.rejects(wrapped.json(), /response limit exceeded/);
  await scope.close();
});

test("overflow waits for the original held cancel, and consumer cancellation and scope close cancel once", async () => {
  const overflowCancelStarted = deferred<void>();
  const releaseOverflowCancel = deferred<void>();
  let overflowCancels = 0;
  const overflowScope = new NativeProviderResponseScope(4096);
  const overflowWrapped = await overflowScope.wrap(new Response(new ReadableStream<Uint8Array>({
    pull(controller) { controller.enqueue(encode("x".repeat(4097))); },
    cancel() { overflowCancels++; overflowCancelStarted.resolve(); return releaseOverflowCancel.promise; },
  })));
  const overflowRead = overflowWrapped.arrayBuffer();
  await overflowCancelStarted.promise;
  let overflowReadSettled = false;
  let overflowCloseSettled = false;
  void overflowRead.then(() => { overflowReadSettled = true; }, () => { overflowReadSettled = true; });
  const overflowClose = overflowScope.close().then(() => { overflowCloseSettled = true; });
  await Promise.resolve();
  assert.equal(overflowCancels, 1);
  assert.equal(overflowReadSettled, false);
  assert.equal(overflowCloseSettled, false);
  releaseOverflowCancel.resolve();
  await assert.rejects(overflowRead, /response limit exceeded/);
  await overflowClose;

  const consumerCancelStarted = deferred<void>();
  const releaseConsumerCancel = deferred<void>();
  let consumerCancels = 0;
  const consumerScope = new NativeProviderResponseScope(4096);
  const consumerWrapped = await consumerScope.wrap(new Response(new ReadableStream<Uint8Array>({
    cancel() { consumerCancels++; consumerCancelStarted.resolve(); return releaseConsumerCancel.promise; },
  })));
  const consumerCancel = consumerWrapped.body!.cancel("consumer ended response");
  await consumerCancelStarted.promise;
  let consumerCloseSettled = false;
  const consumerClose = consumerScope.close().then(() => { consumerCloseSettled = true; });
  await Promise.resolve();
  assert.equal(consumerCancels, 1);
  assert.equal(consumerCloseSettled, false);
  releaseConsumerCancel.resolve();
  await consumerCancel;
  await consumerClose;
});

test("malformed JSON consumption plus scope close joins a held cancel without awaiting the open body", async () => {
  const secondPull = deferred<void>();
  const releaseOpenBody = deferred<void>();
  const cancelStarted = deferred<void>();
  const releaseCancel = deferred<void>();
  let pulls = 0;
  const scope = new NativeProviderResponseScope(4096);
  const wrapped = await scope.wrap(new Response(new ReadableStream<Uint8Array>({
    pull(controller) {
      if (pulls++ === 0) { controller.enqueue(encode("{malformed")); return; }
      secondPull.resolve();
      return releaseOpenBody.promise;
    },
    cancel() { cancelStarted.resolve(); return releaseCancel.promise; },
  })));
  const consuming = wrapped.json();
  await secondPull.promise;
  let closeSettled = false;
  const closing = scope.close().then(() => { closeSettled = true; });
  await cancelStarted.promise;
  await Promise.resolve();
  assert.equal(closeSettled, false);
  releaseCancel.resolve();
  releaseOpenBody.resolve();
  await closing;
  await assert.rejects(consuming);
});

test("scope close reports typed cleanup failure when an owned reader cancel rejects", async () => {
  const scope = new NativeProviderResponseScope(4096);
  await scope.wrap(new Response(new ReadableStream<Uint8Array>({
    cancel() { return Promise.reject(new Error("fixture cancel rejected")); },
  })));
  await assert.rejects(scope.close(), NativeProviderCleanupError);
});

test("scope close aborts and joins an in-flight fetch before response headers in an isolated child", () => {
  const scopeModule = new URL("../../../../src/mastra/native-provider-response-scope.ts", import.meta.url).href;
  const source = `
    import assert from "node:assert/strict";
    import { NativeProviderResponseScope } from ${JSON.stringify(scopeModule)};
    let release;
    let aborted = false;
    const pending = new Promise((_resolve, reject) => { release = () => reject(new Error("fixture transport settled")); });
    globalThis.fetch = (_input, init) => {
      init.signal.addEventListener("abort", () => { aborted = true; }, { once: true });
      return pending;
    };
    const scope = new NativeProviderResponseScope(4096);
    const flight = scope.fetch("http://127.0.0.1:1/pending");
    void flight.catch(() => {});
    await Promise.resolve();
    await Promise.resolve();
    let closed = false;
    const closing = scope.close().then(() => { closed = true; });
    await Promise.resolve();
    assert.equal(aborted, true);
    assert.equal(closed, false);
    release();
    await closing;
    await assert.rejects(flight, /fixture transport settled/);
    process.stdout.write("child fetch scope proof passed\\n");
  `;
  const child = spawnSync(process.execPath, [
    "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
    "--experimental-strip-types",
    "--input-type=module",
    "--eval",
    source,
  ], { encoding: "utf8", timeout: 10_000 });
  assert.equal(child.status, 0, `${child.stdout}\n${child.stderr}`);
  assert.match(child.stdout, /child fetch scope proof passed/);
});
