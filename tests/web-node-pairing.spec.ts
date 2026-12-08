import { expect, type Page } from "@playwright/test";
import { randomBytes, randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { test } from "./local-network-fixture";

const origin = process.env.FUSION_TEST_NODE_ORIGIN;
test.skip(process.env.FUSION_WEB_CODE_WORKSPACE !== "false" || !origin, "Use the companion and loopback node fixture build.");
test.use({ loopbackNodeOrigin: origin, trace: "off", screenshot: "off" });

const invalidCode = "That pairing code is wrong or expired.";
const codeAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const randomCode = () => Array.from(randomBytes(6), (byte) => codeAlphabet[byte & 31]).join("");

async function openServers(page: Page) {
  await page.getByRole("navigation", { name: "Fusion", exact: true }).getByRole("button", { name: "Settings", exact: true }).click();
  await page.getByRole("button", { name: "Connected servers", exact: true }).click();
  return page.getByRole("dialog", { name: "Connected servers", exact: true });
}

async function enterCode(page: Page, code: string, nodeOrigin = origin!) {
  const settings = page.getByRole("dialog", { name: "Connected servers", exact: true });
  await settings.getByRole("button", { name: "Add server", exact: true }).click();
  await settings.getByLabel("Server address").fill(nodeOrigin);
  await settings.getByLabel("Pairing code").fill(code);
  await settings.getByRole("button", { name: "Pair server", exact: true }).click();
  return settings;
}

function fakeNode(webOrigin: string) {
  const nodeId = randomUUID();
  const deviceId = randomUUID();
  const bearer = "fna1_" + randomBytes(32).toString("base64url");
  const valid = randomCode();
  const expired = randomCode();
  const paths = new Map([
    ["/node/v1/pair", { method: "POST", headers: "content-type" }],
    ["/api/native/v1/handshake", { method: "GET", headers: "authorization" }],
    ["/node/v1/pair/revoke", { method: "POST", headers: "authorization" }],
  ]);
  let paired = false;
  const state = { wrongScope: false, revoked: false, busy: false, redirect: false, oversize: false, atWrongPath: 0, pairs: 0, handshakes: 0, revocations: 0, expired: 0, invalid: 0 };
  const server = createServer(async (request, response) => {
    const route = paths.get(request.url ?? "");
    if (!route) {
      state.atWrongPath++;
      response.writeHead(404).end();
      return;
    }
    if (request.headers.origin !== webOrigin) {
      response.writeHead(403).end();
      return;
    }
    response.setHeader("Access-Control-Allow-Origin", webOrigin);
    response.setHeader("Vary", "Origin, Access-Control-Request-Method, Access-Control-Request-Headers");
    if (request.method === "OPTIONS") {
      if (request.headers["access-control-request-method"] !== route.method
        || request.headers["access-control-request-headers"] !== route.headers) {
        response.writeHead(403).end();
        return;
      }
      response.setHeader("Access-Control-Allow-Methods", route.method);
      response.setHeader("Access-Control-Allow-Headers", route.headers);
      response.writeHead(204).end();
      return;
    }
    const json = (status: number, body: unknown) => response
      .writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store" })
      .end(JSON.stringify(body));
    const error = (status: number, code: string) => json(status, {
      protocolVersion: 1, error: { code, message: "Private server diagnostic" },
    });
    if (route.method !== request.method || request.headers.cookie) return error(400, "invalid_request");
    if (request.url === "/node/v1/pair") {
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const input = JSON.parse(Buffer.concat(chunks).toString());
      if (request.headers.authorization || input.deviceName !== "Fusion Web") return error(400, "invalid_request");
      if (input.code !== valid || paired) {
        if (input.code === expired) state.expired++;
        else state.invalid++;
        return error(400, "invalid_grant");
      }
      paired = true;
      state.pairs++;
      return json(201, { issuer: origin, nodeId, deviceId, deviceToken: bearer, scope: state.wrongScope ? "chat" : "pairing-management" });
    }
    if (!paired || state.revoked || request.headers.authorization !== "Bearer " + bearer) return error(401, "session_revoked");
    if (state.busy) return error(409, "revocation_pending");
    if (request.url === "/node/v1/pair/revoke") {
      state.revocations++;
      state.revoked = true;
      response.writeHead(204).end();
      return;
    }
    state.handshakes++;
    if (state.redirect) {
      response.writeHead(307, { Location: "/wrong-destination" }).end();
      return;
    }
    return json(200, {
      issuer: origin, nodeId, protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1,
      scope: "pairing-management", ...(state.oversize && { extra: " ".repeat(20_000) }),
    });
  });
  return { server, state, valid, expired };
}

async function withNode(baseURL: string, run: (node: ReturnType<typeof fakeNode>) => Promise<void>) {
  const node = fakeNode(baseURL);
  await new Promise<void>((resolve, reject) => {
    node.server.once("error", reject);
    node.server.listen(Number(new URL(origin!).port), "127.0.0.1", resolve);
  });
  try {
    await run(node);
  } finally {
    node.server.closeAllConnections();
    await new Promise<void>((resolve) => node.server.close(() => resolve()));
  }
}

test.describe.configure({ mode: "serial" });

test("pairs, renames and reloads, then disconnects only after revocation", async ({ page, baseURL }) => {
  await withNode(baseURL!, async ({ state, valid }) => {
    await page.goto("/");
    await openServers(page);
    const settings = await enterCode(page, `${valid.slice(0, 3)}-${valid.slice(3)}`.toLowerCase());
    const row = settings.getByRole("listitem").filter({ hasText: origin! });
    await expect(row.getByText("Paired", { exact: true })).toBeVisible();
    await row.getByRole("button", { name: "Rename", exact: true }).click();
    await row.getByLabel("Display name").fill("Studio fixture");
    await row.getByRole("button", { name: "Save name" }).click();
    await expect(row.getByText("Studio fixture", { exact: true })).toBeVisible();
    await page.reload();
    await openServers(page);
    await expect(row.getByText("Studio fixture", { exact: true })).toBeVisible();
    await expect(row.getByText("Paired", { exact: true })).toBeVisible();
    expect(state.pairs).toBe(1);
    expect(state.handshakes).toBeGreaterThanOrEqual(2);
    state.busy = true;
    await row.getByRole("button", { name: "Disconnect" }).click();
    await settings.getByRole("button", { name: "Confirm disconnect" }).click();
    await expect(settings.getByRole("alert")).toContainText("Try again");
    expect(state.revocations).toBe(0);
    state.busy = false;
    await settings.getByRole("button", { name: "Confirm disconnect" }).click();
    await expect(row).toHaveCount(0);
    expect(state.revocations).toBe(1);
    await page.reload();
    await openServers(page);
    await expect(settings.getByRole("button", { name: "Add server", exact: true })).toBeVisible();
    await expect(row).toHaveCount(0);
  });
});

test("wrong and expired codes use the same plain message", async ({ page, baseURL }) => {
  await withNode(baseURL!, async ({ state, expired }) => {
    await page.goto("/");
    const settings = await openServers(page);
    await enterCode(page, randomCode());
    await expect(settings.getByRole("alert")).toHaveText(invalidCode);
    await settings.getByLabel("Pairing code").fill(expired);
    await settings.getByRole("button", { name: "Pair server" }).click();
    await expect(settings.getByRole("alert")).toHaveText(invalidCode);
    expect([state.invalid, state.expired, state.pairs]).toEqual([1, 1, 0]);
  });
});

test("durable revocation clears pairing while temporary and invalid responses retain it", async ({ page, baseURL }) => {
  await withNode(baseURL!, async ({ state, valid }) => {
    await page.goto("/");
    await openServers(page);
    const settings = await enterCode(page, valid);
    const row = settings.getByRole("listitem").filter({ hasText: origin! });
    await expect(row.getByText("Paired", { exact: true })).toBeVisible();
    for (const failure of ["busy", "redirect", "oversize"] as const) {
      state[failure] = true;
      await page.reload();
      await openServers(page);
      await expect(row.getByText("Unavailable", { exact: true })).toBeVisible();
      state[failure] = false;
    }
    expect(state.atWrongPath).toBe(0);
    state.revoked = true;
    await page.reload();
    await openServers(page);
    await expect(row.getByText("Not paired", { exact: true })).toBeVisible();
    await expect(row.getByText("Pairing was revoked on the server.")).toBeVisible();
    await row.getByRole("button", { name: "Disconnect" }).click();
    await settings.getByRole("button", { name: "Confirm disconnect" }).click();
    await expect(row).toHaveCount(0);
    expect(state.revocations).toBe(0);
  });
});

test("rejects non-exact addresses and stale browser account scope before pairing", async ({ page, baseURL }) => {
  await withNode(baseURL!, async ({ state, valid }) => {
    await page.goto("/");
    const settings = await openServers(page);
    await enterCode(page, valid, origin! + "/different-path");
    await expect(settings.getByRole("alert")).toContainText("Enter an exact HTTPS server address");
    await page.route("**/api/connected-servers?pairingScope=1", (route) => route.fulfill({ json: { pairingScope: "b".repeat(64) } }));
    await settings.getByLabel("Server address").fill(origin!);
    await settings.getByLabel("Pairing code").fill(valid);
    await settings.getByRole("button", { name: "Pair server" }).click();
    await expect(settings.getByRole("alert")).toContainText("session changed");
    expect(state.pairs).toBe(0);
  });
});

test("two tabs keep one live pairing per account and origin", async ({ page, context, baseURL }) => {
  await withNode(baseURL!, async ({ state, valid }) => {
    const second = await context.newPage();
    try {
      await Promise.all([page.goto("/"), second.goto("/")]);
      await Promise.all([openServers(page), openServers(second)]);
      await Promise.all([enterCode(page, valid), enterCode(second, valid)]);
      const firstSettings = page.getByRole("dialog", { name: "Connected servers", exact: true });
      const secondSettings = second.getByRole("dialog", { name: "Connected servers", exact: true });
      await expect(firstSettings.getByText("Paired", { exact: true })).toBeVisible();
      await expect(secondSettings.getByText("Paired", { exact: true })).toBeVisible();
      expect([state.pairs, state.invalid]).toEqual([1, 0]);
    } finally {
      await second.close();
    }
  });
});

test("revokes an enrollment that fails response validation", async ({ page, baseURL }) => {
  await withNode(baseURL!, async ({ state, valid }) => {
    state.wrongScope = true;
    await page.goto("/");
    await openServers(page);
    const settings = await enterCode(page, valid);
    await expect(settings.getByRole("alert")).toContainText("Could not contact the server.");
    expect([state.pairs, state.handshakes, state.revocations]).toEqual([1, 0, 1]);
    await expect(settings.getByRole("list", { name: "Paired servers" })).toHaveCount(0);
  });
});

for (const stage of ["pairs", "handshakes"] as const) {
  test(`rolls back a new node device if the browser account changes after ${stage}`, async ({ page, baseURL }) => {
    await withNode(baseURL!, async ({ state, valid }) => {
      await page.route("**/api/connected-servers?pairingScope=1", (route) => state[stage] === 0
        ? route.fallback()
        : route.fulfill({ json: { pairingScope: "b".repeat(64) } }));
      await page.goto("/");
      await openServers(page);
      const settings = await enterCode(page, valid);
      await expect(settings.getByRole("form", { name: "Pair a control node" }).getByRole("alert")).toContainText("session changed");
      await expect(settings.getByLabel("Server address")).toHaveValue(origin!);
      expect([state.pairs, state.handshakes, state.revocations]).toEqual([1, stage === "handshakes" ? 1 : 0, 1]);
      await expect(settings.getByRole("list", { name: "Paired servers" })).toHaveCount(0);
    });
  });
}
