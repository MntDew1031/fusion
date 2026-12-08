import { expect } from "@playwright/test";
import { createServer } from "node:http";
import { startBrowserTestProxy } from "../scripts/local-test-network.mjs";
import { test as localTest } from "./local-network-fixture";

const test = localTest.extend<{ authTarget: string }>({
  authTarget: async ({}, runTest) => {
    const server = createServer((_request, response) => {
      response.writeHead(200, { "Content-Type": "text/html" });
      response.end("<h1>AuthKit fixture</h1>");
    });
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", resolve);
    });
    try {
      const address = server.address();
      if (!address || typeof address === "string") throw new Error("Expected a local AuthKit fixture port.");
      await runTest(`http://127.0.0.1:${address.port}/authorize`);
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
    }
  },
  proxy: async ({ baseURL, authTarget }, runTest) => {
    if (!baseURL) throw new Error("Expected a local app origin.");
    const denied: string[] = [];
    const proxy = await startBrowserTestProxy((message: string) => denied.push(message));
    try {
      const options = proxy.options(baseURL);
      await runTest({ ...options, bypass: `${options.bypass},${new URL(authTarget).host}` });
    } finally {
      await proxy.close();
      expect(denied).toEqual([]);
    }
  },
});

test("Continue to sign in follows the external redirect under the global CSP", async ({ page, authTarget }) => {
  const navigations: string[] = [];
  const cspViolations: string[] = [];
  page.on("request", (request) => {
    if (request.isNavigationRequest()) navigations.push(new URL(request.url()).pathname);
  });
  page.on("console", (message) => {
    if (/content security policy|form-action/i.test(message.text())) cspViolations.push(message.text());
  });
  await page.route((url) => url.pathname === "/sign-in/start", (route) =>
    route.fulfill({ status: 307, headers: { Location: authTarget } }),
  );
  await page.route(authTarget, (route) => route.continue());

  const response = await page.goto("/sign-in");
  expect(response?.headers()["content-security-policy"]).toContain("form-action 'self';");
  await page.getByText("Continue to sign in", { exact: true }).click();

  await expect.soft(page.getByRole("heading", { name: "AuthKit fixture" })).toBeVisible();
  expect(navigations).toContain("/sign-in/start");
  expect(cspViolations).toEqual([]);
  await expect(page).toHaveURL(authTarget);
});
