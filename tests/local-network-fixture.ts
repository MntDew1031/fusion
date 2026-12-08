import { test as base, expect, request, type BrowserContext } from "@playwright/test";
import path from "node:path";
import { installLocalTestNetworkGuard, startBrowserTestProxy } from "../scripts/local-test-network.mjs";
import { testNodeOrigin } from "../src/lib/web-node-origin";

const monacoAssets = path.resolve("node_modules", "monaco-editor", "min", "vs");
const monacoUrl = (url: URL) => url.origin === "https://cdn.jsdelivr.net"
  && /^\/npm\/monaco-editor@[^/]+\/min\/vs\/[\w./-]+$/.test(url.pathname);

export async function guardBrowserNetwork(context: BrowserContext, appOrigin: string, denied: string[], extraOrigin?: string) {
  const origin = new URL(appOrigin);
  await context.route(
    monacoUrl,
    async (route) => {
      const asset = new URL(route.request().url()).pathname.split("/min/vs/")[1];
      const filename = path.resolve(monacoAssets, asset);
      if (filename.startsWith(monacoAssets + path.sep)) {
        await route.fulfill({ path: filename, headers: { "Access-Control-Allow-Origin": "*" } });
      } else {
        await route.abort("blockedbyclient");
      }
    },
  );
  await context.route(
    (url) => (url.protocol === "https:" || url.protocol === "http:") && url.origin !== origin.origin && url.origin !== extraOrigin && !monacoUrl(url),
    async (route) => {
      denied.push(new URL(route.request().url()).origin);
      await route.abort("blockedbyclient");
    },
  );
  await context.routeWebSocket((url) => url.host !== origin.host, async (socket) => {
    denied.push(new URL(socket.url()).origin);
    await socket.close();
  });
}

export const test = base.extend<{ localNodeNetwork: void; loopbackNodeOrigin: string | undefined }>({
  loopbackNodeOrigin: [undefined, { option: true }],
  request: async ({ baseURL, proxy }, runTest) => {
    if (!baseURL || !proxy) throw new Error("Local API tests require a fixture app origin.");
    const localApi = await request.newContext({
      baseURL,
      maxRedirects: 0,
      // Playwright's Node client matches the hostname only. The socket guard still checks the port.
      proxy: { server: proxy.server, bypass: new URL(baseURL).hostname },
    });
    try {
      await runTest(localApi);
    } finally {
      await localApi.dispose();
    }
  },
  proxy: async ({ baseURL, loopbackNodeOrigin }, runTest) => {
    if (!baseURL) throw new Error("Local web tests require a fixture app origin.");
    if (loopbackNodeOrigin && testNodeOrigin(loopbackNodeOrigin) !== loopbackNodeOrigin) {
      throw new Error("The extra browser fixture origin must be exact loopback.");
    }
    const denied: string[] = [];
    const proxy = await startBrowserTestProxy((message: string) => denied.push(message));
    try {
      await runTest(proxy.options(baseURL, ...(loopbackNodeOrigin ? [loopbackNodeOrigin] : [])));
    } finally {
      await proxy.close();
      expect(denied, "Browser proxy denied an outbound connection").toEqual([]);
    }
  },
  localNodeNetwork: [async ({ baseURL, loopbackNodeOrigin }, runTest) => {
    if (!baseURL) throw new Error("Local web tests require a fixture app origin.");
    const port = Number(new URL(baseURL).port);
    const denied: string[] = [];
    const extra = testNodeOrigin(loopbackNodeOrigin);
    const allowed = [port, ...(extra ? [Number(new URL(extra).port)] : [])];
    // The TLS fixture on 31998 forwards requests to the real loopback daemon on 31993.
    if (extra === "https://127.0.0.1:31998") allowed.push(31993);
    const restore = installLocalTestNetworkGuard(allowed, (message: string) => { denied.push(message); });
    try {
      await runTest();
    } finally {
      restore();
      expect(denied, "Playwright worker outbound network was blocked before connecting").toEqual([]);
    }
  }, { auto: true }],
  context: async ({ baseURL, context, loopbackNodeOrigin }, runTest) => {
    if (!baseURL) throw new Error("Local web tests require a fixture app origin.");
    const denied: string[] = [];
    await guardBrowserNetwork(context, baseURL, denied, loopbackNodeOrigin);
    await runTest(context);
    expect(denied, "Browser outbound network was blocked before connecting").toEqual([]);
  },
});
