import { expect, type Page } from "@playwright/test";
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { chmod, mkdir, mkdtemp } from "node:fs/promises";
import { readFileSync, realpathSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { createServer as createHttpsServer, type Server as HttpsServer } from "node:https";
import { tmpdir } from "node:os";
import path from "node:path";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";
import { createRequire } from "node:module";
import { test } from "./local-network-fixture";

const nodeOrigin = "https://127.0.0.1:31998";
const nodeCheckout = process.env.FUSION_PHONE_PAIRING_NODE_CWD ?? "";
const legacyNode = process.env.FUSION_PHONE_PAIRING_LEGACY === "1";
const evidence = process.env.FUSION_PHONE_PAIRING_EVIDENCE;
const nodeArgs = ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
  "--import=./scripts/register-ts-test-loader.mjs", "control-node/fusion.mts", "node"];
const { DatabaseSync } = createRequire(path.resolve("package.json"))("node:sqlite") as {
  DatabaseSync: new (filename: string, options: { timeout: number }) => {
    prepare: (sql: string) => { run: () => { changes: number | bigint } };
    close: () => void;
  };
};
const wrongCodeMessage = "That pairing code is wrong or expired.";
const unconfirmedMessage = "Pairing could not be confirmed. Check the device list in the owner CLI before trying again.";
const randomCode = () => legacyNode ? randomBytes(16).toString("base64url")
  : Array.from(randomBytes(6), (byte) => "0123456789ABCDEFGHJKMNPQRSTVWXYZ"[byte & 31]).join("");

test.use({ loopbackNodeOrigin: nodeOrigin });
test.skip(!nodeCheckout, "Run with the dedicated phone pairing config and a local control-node checkout.");

function cli(args: string[]) {
  const result = spawnSync(process.execPath, [...nodeArgs, ...args], {
    cwd: nodeCheckout, encoding: "utf8", timeout: 12_000,
    env: { PATH: process.env.PATH, TMPDIR: process.env.TMPDIR ?? "/tmp", NODE_ENV: "test" },
  });
  expect(result.error).toBeUndefined();
  expect(result.status, result.stderr || "Synthetic node CLI failed").toBe(0);
  return result.stdout;
}

async function withNode(appOrigin: string, run: (node: { code: () => string; expire: () => void; corsRefusals: () => number }) => Promise<void>, allowOrigin = true) {
  const scratch = path.join(realpathSync(tmpdir()), "fusion-phone-pairing-nodes");
  await mkdir(scratch, { recursive: true, mode: 0o700 });
  const dataDir = await mkdtemp(path.join(scratch, "node-"));
  await chmod(dataDir, 0o700);
  let daemon: ChildProcess | undefined;
  let bridge: HttpsServer | undefined;
  let corsRefusals = 0;
  try {
    if (allowOrigin) cli(["web-origin", "add", appOrigin, "--data-dir", dataDir]);
    daemon = spawn(process.execPath, [...nodeArgs, "start", "--data-dir", dataDir, "--port", "31993"], {
      cwd: nodeCheckout, stdio: ["ignore", "pipe", "pipe"],
      env: { PATH: process.env.PATH, TMPDIR: process.env.TMPDIR ?? "/tmp", NODE_ENV: "test" },
    });
    daemon.stderr!.resume();
    const lines = createInterface({ input: daemon.stdout! });
    try {
      const ready = await Promise.race([
        once(lines, "line").then(([line]) => JSON.parse(line)),
        once(daemon, "exit").then(() => { throw new Error("Loopback node exited before listening."); }),
        delay(12_000).then(() => { throw new Error("Loopback node startup timed out."); }),
      ]);
      expect(ready).toMatchObject({ event: "listening", bind: "127.0.0.1", port: 31993 });
    } finally { lines.close(); }
    const keyPath = process.env.FUSION_PHONE_PAIRING_TLS_KEY;
    const certPath = process.env.FUSION_PHONE_PAIRING_TLS_CERT;
    if (!keyPath || !certPath) throw new Error("Phone pairing TLS fixture was not configured.");
    bridge = createHttpsServer({ key: readFileSync(keyPath), cert: readFileSync(certPath) }, (incoming, outgoing) => {
      const upstream = httpRequest({
        host: "127.0.0.1", port: 31993, path: incoming.url, method: incoming.method,
        headers: { ...incoming.headers, host: "127.0.0.1:31993" },
      }, (reply) => {
        if (incoming.headers.origin === appOrigin && !reply.headers["access-control-allow-origin"]) corsRefusals++;
        const chunks: Buffer[] = [];
        reply.on("data", (part: Buffer) => chunks.push(part));
        reply.on("end", () => {
          let body = Buffer.concat(chunks);
          if (reply.headers["content-type"]?.includes("application/json") && body.length) {
            try {
              const parsed = JSON.parse(body.toString("utf8")) as { issuer?: string };
              // The real daemon binds its issuer to HTTP loopback. Only this test TLS bridge
              // translates that one claim to its exact HTTPS loopback address.
              if (parsed.issuer === "http://127.0.0.1:31993") {
                parsed.issuer = nodeOrigin;
                body = Buffer.from(JSON.stringify(parsed));
              }
            } catch { /* Preserve any malformed daemon reply for the browser to reject. */ }
          }
          const headers = { ...reply.headers };
          delete headers.connection;
          delete headers["transfer-encoding"];
          delete headers["content-length"];
          outgoing.writeHead(reply.statusCode ?? 502, { ...headers, ...(body.length && { "content-length": String(body.length) }) });
          outgoing.end(body);
        });
      });
      upstream.on("error", () => outgoing.writeHead(502).end());
      incoming.pipe(upstream);
    });
    await new Promise<void>((resolve, reject) => {
      bridge!.once("error", reject);
      bridge!.listen(31998, "127.0.0.1", resolve);
    });
    await run({
      code: () => JSON.parse(cli(["pair", ...(legacyNode ? [] : ["--json"]), "--data-dir", dataDir])).code as string,
      expire: () => {
        // Touch only expiration timestamps in this run's newly-created node database.
        const database = new DatabaseSync(path.join(dataDir, "devices.sqlite"), { timeout: 1_000 });
        try {
          const changed = database.prepare("UPDATE pairing_tickets SET expires_at = 0 WHERE expires_at > 0").run();
          expect(changed.changes).toBe(1);
        } finally { database.close(); }
      },
      corsRefusals: () => corsRefusals,
    });
  } finally {
    if (bridge) {
      bridge.closeAllConnections();
      await new Promise<void>((resolve) => bridge!.close(() => resolve()));
    }
    if (daemon && daemon.exitCode === null && daemon.signalCode === null) {
      const exit = once(daemon, "exit");
      daemon.kill("SIGTERM");
      if (!await Promise.race([exit.then(() => true), delay(3_000).then(() => false)])) {
        daemon.kill("SIGKILL");
        await exit;
      }
    }
  }
}

async function capture(page: Page, name: string) {
  if (!evidence) return;
  await mkdir(evidence, { recursive: true });
  await page.screenshot({ path: path.join(evidence, `${test.info().project.name}-${name}.png`), animations: "disabled" });
}

async function openSettings(page: Page) {
  await page.goto("/");
  await expect(page.locator(".fusion-shell")).toHaveAttribute("data-hydrated", "true");
  await page.addStyleTag({ content: ":root { --safe-top: 59px; --safe-bottom: 34px; --safe-left: 6px; --safe-right: 6px; }" });
  await page.getByRole("navigation", { name: "Fusion", exact: true }).getByRole("button", { name: "Settings", exact: true }).click();
  await page.getByRole("button", { name: "Connected servers", exact: true }).click();
  return page.getByRole("dialog", { name: "Connected servers", exact: true });
}

async function addServer(page: Page, code: string, address = nodeOrigin) {
  const settings = page.getByRole("dialog", { name: "Connected servers", exact: true });
  await settings.getByRole("button", { name: "Add server", exact: true }).click();
  await settings.getByLabel("Server address").fill(address);
  await settings.getByLabel("Pairing code").fill(code);
  await settings.getByRole("button", { name: "Pair server", exact: true }).click();
  return settings;
}

async function visibleAlert(page: Page, expected: string, label: string) {
  const settings = page.getByRole("dialog", { name: "Connected servers", exact: true });
  const alert = settings.getByRole("alert");
  await expect(alert).toBeVisible();
  await capture(page, label);
  await expect(alert).toHaveText(expected);
  const geometry = await alert.evaluate((element) => {
    const rect = element.getBoundingClientRect();
    const button = document.querySelector('form[aria-label="Pair a control node"] button[type="submit"]')?.getBoundingClientRect();
    return { top: rect.top, bottom: rect.bottom, buttonBottom: button?.bottom ?? -1, viewport: innerHeight };
  });
  expect(geometry.top, "Feedback must follow the Pair server button").toBeGreaterThanOrEqual(geometry.buttonBottom);
  expect(geometry.bottom, "Feedback must be visible above the phone safe bottom inset").toBeLessThanOrEqual(geometry.viewport - 34);
  await expect(settings.getByLabel("Server address")).toHaveValue(nodeOrigin);
  await expect(settings.getByLabel("Pairing code")).toHaveValue("");
}

for (const viewport of [{ width: 375, height: 812 }, { width: 430, height: 932 }]) {
  test.describe(`${viewport.width}x${viewport.height} forced standalone insets`, () => {
    test.use({ viewport, isMobile: true, hasTouch: true });

    test("drawer covers the bottom edge and stays above its scrim", async ({ page }) => {
      await page.goto("/");
      await expect(page.locator(".fusion-shell")).toHaveAttribute("data-hydrated", "true");
      await page.addStyleTag({ content: ":root { --safe-top: 59px; --safe-bottom: 34px; --safe-left: 6px; --safe-right: 6px; } nextjs-portal { display: none !important; }" });
      await page.getByRole("button", { name: "Toggle navigation" }).click();
      const sidebar = page.locator(".app-sidebar");
      await expect(sidebar.getByRole("button", { name: "Close navigation" })).toBeVisible();
      await capture(page, `${viewport.width}-drawer-baseline`);
      const edge = await sidebar.evaluate((element) => {
        const bounds = element.getBoundingClientRect();
        const atBottom = document.elementFromPoint(Math.min(bounds.right - 15, innerWidth - 55), innerHeight - 2);
        const atContent = document.elementFromPoint(Math.min(bounds.right - 15, innerWidth - 55), innerHeight - 36);
        return { bottom: bounds.bottom, viewport: innerHeight, bottomCovered: atBottom === element || element.contains(atBottom), contentCovered: atContent === element || element.contains(atContent) };
      });
      expect(edge.bottom).toBeGreaterThanOrEqual(edge.viewport);
      expect(edge.bottomCovered, "Drawer background must cover the physical bottom edge").toBe(true);
      expect(edge.contentCovered, "Drawer must stay above the page and scrim at the safe-area edge").toBe(true);
    });

    test("drawer and scrim cover a forced viewport-unit shortfall", async ({ page }) => {
      await page.goto("/");
      await expect(page.locator(".fusion-shell")).toHaveAttribute("data-hydrated", "true");
      await page.addStyleTag({ content: ":root { --safe-top: 59px; --safe-bottom: 34px; --safe-left: 6px; --safe-right: 6px; } nextjs-portal { display: none !important; }" });
      // Induce the 62 CSS px discrepancy measured in the hardware screenshot.
      // This stresses explicit 100dvh declarations; it does not claim to emulate iOS.
      const rewritten = await page.evaluate(() => {
        let count = 0;
        const visit = (rules: CSSRuleList) => {
          for (const rule of Array.from(rules)) {
            if (rule instanceof CSSStyleRule) {
              for (const property of Array.from(rule.style)) {
                const value = rule.style.getPropertyValue(property);
                if (!value.includes("100dvh")) continue;
                rule.style.setProperty(property, value.replaceAll("100dvh", "calc(100dvh - 62px)"), rule.style.getPropertyPriority(property));
                count++;
              }
            } else if ("cssRules" in rule) visit((rule as CSSGroupingRule).cssRules);
          }
        };
        for (const sheet of Array.from(document.styleSheets)) {
          try { visit(sheet.cssRules); } catch { /* Cross-origin styles are outside the app fixture. */ }
        }
        return count;
      });
      expect(rewritten, "The fixture must shorten at least one 100dvh declaration").toBeGreaterThan(0);
      await page.getByRole("button", { name: "Toggle navigation" }).click();
      const sidebar = page.locator(".app-sidebar");
      const scrim = page.locator(".sidebar-scrim");
      await expect(scrim).toBeVisible();
      await capture(page, `${viewport.width}-drawer-dvh-shortfall`);
      const edge = await sidebar.evaluate((element) => {
        const drawer = element.getBoundingClientRect();
        const scrim = document.querySelector(".sidebar-scrim")!;
        const inside = document.elementFromPoint(drawer.right - 15, innerHeight - 2);
        const outside = document.elementFromPoint(innerWidth - 2, innerHeight - 2);
        return {
          drawerBottom: drawer.bottom,
          scrimBottom: scrim.getBoundingClientRect().bottom,
          viewport: innerHeight,
          paddingBottom: parseFloat(getComputedStyle(element).paddingBottom),
          drawerTopmost: inside === element || element.contains(inside),
          scrimTopmost: outside === scrim,
        };
      });
      expect(edge.scrimBottom).toBe(edge.viewport);
      expect(edge.drawerBottom).toBe(edge.viewport);
      expect(edge.paddingBottom).toBeGreaterThanOrEqual(34);
      expect(edge.drawerTopmost).toBe(true);
      expect(edge.scrimTopmost).toBe(true);
    });

    test("real node reports wrong and expired codes, then pairs with clear status", async ({ page, baseURL }) => {
      await withNode(baseURL!, async ({ code, expire }) => {
        const settings = await openSettings(page);
        await addServer(page, randomCode());
        await visibleAlert(page, wrongCodeMessage, `${viewport.width}-wrong-code`);
        if (!legacyNode) {
          const input = settings.getByLabel("Pairing code");
          await expect(input).toHaveAttribute("type", "text");
          await expect(input).toHaveAttribute("autocomplete", "one-time-code");
          await expect(input).toHaveAttribute("autocapitalize", "characters");
          await expect(input).toHaveAttribute("inputmode", "text");
          await expect(input).toHaveAttribute("maxlength", "7");
          await expect(input).toHaveAttribute("placeholder", "ABC123");
        }
        const expired = code();
        expire();
        await settings.getByLabel("Pairing code").fill(expired);
        await settings.getByRole("button", { name: "Pair server", exact: true }).click();
        await visibleAlert(page, wrongCodeMessage, `${viewport.width}-expired-code`);
        const valid = code();
        await settings.getByLabel("Pairing code").fill(valid);
        if (!legacyNode) {
          let release!: () => void;
          let intercepted!: () => void;
          const gate = new Promise<void>((resolve) => { release = resolve; });
          const requestSeen = new Promise<void>((resolve) => { intercepted = resolve; });
          await page.route(nodeOrigin + "/node/v1/pair", async (route) => {
            if (route.request().method() !== "POST") return route.continue();
            intercepted();
            await gate;
            await route.continue();
          });
          const click = settings.getByRole("button", { name: "Pair server", exact: true }).click();
          try {
            await requestSeen;
            const pending = settings.getByRole("button", { name: "Pairing…", exact: true });
            await expect(pending).toBeDisabled();
            await expect(pending).toHaveAttribute("aria-busy", "true");
            await expect(pending.locator("svg")).toBeVisible();
            await expect(settings.getByLabel("Server address")).toHaveValue(nodeOrigin);
            await expect(settings.getByLabel("Pairing code")).toHaveValue("");
            await capture(page, `${viewport.width}-pending`);
          } finally {
            release();
            await click;
            await page.unroute(nodeOrigin + "/node/v1/pair");
          }
        } else {
          await settings.getByRole("button", { name: "Pair server", exact: true }).click();
        }
        const row = settings.getByRole("listitem").filter({ hasText: nodeOrigin });
        await expect(row.getByText("Paired", { exact: true })).toBeVisible();
        await capture(page, `${viewport.width}-paired`);
        await expect(settings.getByRole("status").filter({ hasText: /^Paired with 127\.0\.0\.1\.$/ })).toHaveText("Paired with 127.0.0.1.");
        await row.getByRole("button", { name: "Disconnect" }).click();
        await settings.getByRole("button", { name: "Confirm disconnect" }).click();
        await expect(row).toHaveCount(0);
        await addServer(page, valid);
        await visibleAlert(page, wrongCodeMessage, `${viewport.width}-consumed-code`);
      });
    });

    test("no-listener node shows visible recovery feedback", async ({ page }) => {
      await openSettings(page);
      await addServer(page, randomCode());
      await visibleAlert(page, unconfirmedMessage, `${viewport.width}-unreachable`);
    });

    test("CORS-refused real node shows visible recovery feedback", async ({ page, baseURL }) => {
      await withNode(baseURL!, async ({ corsRefusals }) => {
        await openSettings(page);
        await addServer(page, randomCode());
        await visibleAlert(page, unconfirmedMessage, `${viewport.width}-cors-refused`);
        expect(corsRefusals(), "The real daemon must reply without allowing the app origin").toBeGreaterThan(0);
      }, false);
    });
  });
}
