import { test, expect, request, type APIRequestContext } from "@playwright/test";
import { createServer as createHttpServer, request as httpRequest } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import type { Server } from "node:net";
import { spawn, execFile } from "node:child_process";
import { promisify } from "node:util";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { randomBytes, randomUUID } from "node:crypto";
import { generateKeyPair, exportJWK, SignJWT } from "jose";
import { sealData } from "iron-session";
import { installLocalTestNetworkGuard, startBrowserTestProxy } from "../scripts/local-test-network.mjs";
import { guardBrowserNetwork } from "./local-network-fixture";

const execFileAsync = promisify(execFile);
const user = { id: "user_synthetic", email: "synthetic@example.test", emailVerified: true, firstName: "Synthetic", lastName: "User", object: "user", createdAt: "2024-01-01T00:00:00Z", updatedAt: "2024-01-01T00:00:00Z", lastSignInAt: "2024-01-01T00:00:00Z", profilePictureUrl: null, name: null, externalId: null, metadata: {}, locale: null };
const cookiePassword = "synthetic-browser-fixture-cookie-password-long-enough";
const listen = (server: Server) => new Promise<number>((resolve, reject) => { server.once("error", reject); server.listen(0, "127.0.0.1", () => resolve((server.address() as { port: number }).port)); });
const close = (server: Server) => new Promise<void>((resolve) => server.close(() => resolve()));
const opaque = () => randomBytes(32).toString("base64url");

for (const decision of ["allow", "deny"] as const) test(`real ${decision} consent follows the native callback without CSP violations`, async ({ browser }, testInfo) => {
  const root = await mkdtemp(path.join(tmpdir(), "fusion-native-consent-browser-"));
  const { privateKey, publicKey } = await generateKeyPair("RS256");
  const jwk = { ...(await exportJWK(publicKey)), kid: "synthetic-key", alg: "RS256", use: "sig" };
  const keyPath = path.join(root, "key.pem"); const certPath = path.join(root, "cert.pem");
  await execFileAsync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", keyPath, "-out", certPath, "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1", "-days", "1"]);
  const certificate = { key: await readFile(keyPath), cert: await readFile(certPath) };
  const mock = createHttpsServer(certificate, (request, response) => {
    const url = new URL(request.url ?? "/", "http://127.0.0.1");
    let body: unknown;
    if (url.pathname === "/sso/jwks/client_synthetic") body = { keys: [jwk] };
    else if (url.pathname === "/user_management/users/user_synthetic") body = { object: "user", id: user.id, email: user.email, email_verified: true, first_name: user.firstName, last_name: user.lastName, created_at: user.createdAt, updated_at: user.updatedAt };
    else if (url.pathname === "/user_management/users/user_synthetic/sessions") body = { data: [{ id: "session_synthetic", user_id: user.id, status: "active", expires_at: new Date(Date.now() + 3_600_000).toISOString() }], list_metadata: { after: null } };
    else { response.writeHead(404); response.end(); return; }
    response.writeHead(200, { "Content-Type": "application/json" }); response.end(JSON.stringify(body));
  });
  let proxy: Server | undefined;
  let child: ReturnType<typeof spawn> | undefined;
  let restoreNetwork: (() => void) | undefined;
  const denied: string[] = [];
  const browserProxy = await startBrowserTestProxy((message: string) => denied.push(message));
  let context: Awaited<ReturnType<typeof browser.newContext>> | undefined;
  let localApi: APIRequestContext | undefined;
  const networkReport = path.join(root, "test-network-denied.txt");
  try {
    const mockPort = await listen(mock);
    const appPortServer = createHttpServer();
    const appPort = await listen(appPortServer); await close(appPortServer);
    const received: Array<{ origin: string | undefined; status: number; policy: string | string[] | undefined; csp: string[] }> = [];
    proxy = createHttpsServer(certificate, (request, response) => {
      const upstream = httpRequest({ hostname: "127.0.0.1", port: appPort, path: request.url, method: request.method, headers: { ...request.headers, "x-forwarded-host": request.headers.host, "x-forwarded-proto": "https" } }, (result) => {
        const send = () => { response.writeHead(result.statusCode ?? 502, result.headers); result.pipe(response); };
        if (request.method === "POST" && request.url?.startsWith("/native/auth/authorize") && result.statusCode === 303) {
          received.push({ origin: request.headers.origin, status: result.statusCode, policy: result.headers["referrer-policy"], csp: result.rawHeaders.flatMap((header, index) => index % 2 === 0 && header.toLowerCase() === "content-security-policy" ? [result.rawHeaders[index + 1]] : []) });
        }
        send();
      });
      upstream.on("error", () => { response.writeHead(502); response.end(); }); request.pipe(upstream);
    });
    const tlsPort = await listen(proxy);
    const issuer = `https://127.0.0.1:${tlsPort}`;
    context = await browser.newContext({ ignoreHTTPSErrors: true, proxy: browserProxy.options(issuer), serviceWorkers: "block" });
    await guardBrowserNetwork(context, issuer, denied);
    const page = await context.newPage();
    restoreNetwork = installLocalTestNetworkGuard([appPort, mockPort, tlsPort], (message: string) => { denied.push(message); });
    child = spawn(process.execPath, ["scripts/start-device-server.mjs"], { cwd: process.cwd(), env: {
      ...process.env, HOSTNAME: "127.0.0.1", PORT: String(appPort), FUSION_PUBLIC_MODE: "enabled", FUSION_PUBLIC_URL: issuer,
      NEXT_PUBLIC_WORKOS_REDIRECT_URI: `${issuer}/callback`, WORKOS_CLIENT_ID: "client_synthetic", WORKOS_API_KEY: "sk_test_synthetic",
      WORKOS_COOKIE_PASSWORD: cookiePassword, WORKOS_API_HOSTNAME: "127.0.0.1", WORKOS_API_PORT: String(mockPort), WORKOS_API_HTTPS: "true", NODE_EXTRA_CA_CERTS: certPath,
      FUSION_ACCESS_ALLOWED_EMAILS: user.email, FUSION_NATIVE_AUTH_DATA_ROOT: path.join(root, "native-auth"),
      FUSION_CONNECTION_SECRET: "synthetic-browser-fixture-connection-secret-long-enough",
      FUSION_TEST_WORKOS_PORT: String(mockPort),
      FUSION_TEST_NETWORK_REPORT: networkReport,
    }, stdio: ["ignore", "pipe", "pipe"] });
    let output = ""; child.stdout?.on("data", (data) => { output += String(data); }); child.stderr?.on("data", (data) => { output += String(data); });
    for (let attempt = 0; attempt < 100; attempt++) {
      if (child.exitCode !== null) throw new Error(`Next exited: ${output}`);
      try { await fetch(`http://127.0.0.1:${appPort}/api/native/v1/capabilities`); break; } catch { /* startup */ }
      if (attempt === 99) throw new Error(`Next did not start: ${output}`);
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    const token = await new SignJWT({ sub: user.id, sid: "session_synthetic" }).setProtectedHeader({ alg: "RS256", kid: "synthetic-key" }).setIssuedAt().setExpirationTime("1h").sign(privateKey);
    const cookie = await sealData({ accessToken: token, refreshToken: "synthetic-only", user }, { password: cookiePassword });
    await page.context().addCookies([{ name: "wos-session", value: cookie, url: issuer, secure: true, httpOnly: true }]);
    localApi = await request.newContext({ storageState: await context.storageState(), ignoreHTTPSErrors: true, maxRedirects: 0 });
    const state = opaque(); const challenge = opaque();
    const capabilities = await localApi.get(`${issuer}/api/native/v1/capabilities`);
    expect(capabilities.headers()["referrer-policy"]).toBe("no-referrer");
    const startedResponse = await localApi.post(`${issuer}/api/native/v1/auth/start`, { data: { protocolVersion: 1, state, codeChallenge: challenge, codeChallengeMethod: "S256" }, headers: { "Content-Type": "application/json" } });
    expect(startedResponse.status()).toBe(200);
    const started = await startedResponse.json();
    const navigations: string[] = [];
    const violations: Array<{ directive: string; blockedURI: string }> = [];
    if (browser.browserType().name() === "chromium") {
      const cdp = await context.newCDPSession(page);
      await cdp.send("Network.enable");
      // Playwright's routed request events omit Chromium's custom-scheme redirect.
      cdp.on("Network.requestWillBeSent", ({ request, type }) => {
        if (type === "Document" && request.url.startsWith("com.obsidian-raven.fusion.mac.dev:")) navigations.push(request.url);
      });
    } else {
      page.on("request", (request) => {
        if (request.isNavigationRequest() && request.url().startsWith("com.obsidian-raven.fusion.mac.dev:")) navigations.push(request.url());
      });
    }
    await page.exposeFunction("recordConsentViolation", (value: { directive: string; blockedURI: string }) => violations.push(value));
    await page.addInitScript(() => document.addEventListener("securitypolicyviolation", (event) => {
      (window as unknown as { recordConsentViolation: (value: { directive: string; blockedURI: string }) => void }).recordConsentViolation({ directive: event.effectiveDirective, blockedURI: event.blockedURI });
    }));
    const consent = await page.goto(started.authorizationUrl);
    expect(consent?.status()).toBe(200);
    expect.soft(consent?.headers()["referrer-policy"]).toBe("same-origin");
    await expect(page.getByText(user.email)).toBeVisible();
    const nonce = await page.locator('input[name="nonce"]').inputValue();
    const submitStates: Array<{ disabled: boolean; returning: boolean; prevented: boolean }> = [];
    await page.exposeFunction("recordSubmitState", (value: typeof submitStates[number]) => submitStates.push(value));
    await page.evaluate(() => { let retried = false; document.addEventListener("submit", (event) => {
      const state = { disabled: Array.from(document.querySelectorAll("button")).every((button) => button.disabled), returning: document.getElementById("return-status")?.textContent === "Returning to Fusion…", prevented: event.defaultPrevented };
      (window as unknown as { recordSubmitState: (value: typeof state) => void }).recordSubmitState(state);
      if (!retried && state.disabled) { retried = true; setTimeout(() => document.querySelector("form")!.requestSubmit(document.querySelector("button")!), 0); }
    }); });
    await page.getByRole("button", { name: decision === "allow" ? "Connect Fusion Mac" : "Cancel", exact: true }).click({ noWaitAfter: true });
    await expect.poll(() => received.length).toBe(1);
    await expect.soft.poll(() => submitStates).toEqual([{ disabled: true, returning: true, prevented: false }, { disabled: true, returning: true, prevented: true }]);
    if (testInfo.project.name === "webkit") {
      const nativeStartResponse = await localApi.post(`${issuer}/api/native/v1/auth/start`, { data: { protocolVersion: 1, state, codeChallenge: opaque(), codeChallengeMethod: "S256" } });
      const nativeStart = await nativeStartResponse.json();
      const nativeResult = await new Promise<{ navigation: string | null; violations: typeof violations; buttonsDisabled: boolean; returning: boolean }>((resolve, reject) => {
        const runner = spawn("swift", ["scripts/test-native-consent-webkit.swift"], { stdio: ["pipe", "pipe", "pipe"] });
        let stdout = ""; let stderr = "";
        runner.stdout.on("data", (data) => { stdout += String(data); }); runner.stderr.on("data", (data) => { stderr += String(data); });
        runner.on("error", reject);
        runner.on("exit", (code) => { try { if (code !== 0) throw new Error(stderr); resolve(JSON.parse(stdout)); } catch (error) { reject(error); } });
        runner.stdin.end(JSON.stringify({ cookie, url: nativeStart.authorizationUrl, decision }));
      });
      await testInfo.attach("webkit-native-navigation.json", { body: JSON.stringify({ navigationPresent: Boolean(nativeResult.navigation), violationDirectives: nativeResult.violations.map((value) => value.directive), buttonsDisabled: nativeResult.buttonsDisabled, returning: nativeResult.returning }, null, 2), contentType: "application/json" });
      if (nativeResult.navigation) navigations.push(nativeResult.navigation);
      violations.push(...nativeResult.violations);
      expect.soft(nativeResult.buttonsDisabled).toBe(true);
      expect.soft(nativeResult.returning).toBe(true);
    }
    await expect.soft.poll(() => navigations.length, { timeout: 5_000 }).toBe(1);
    expect.soft(violations).toEqual([]);
    await testInfo.attach("browser-navigation.json", { body: JSON.stringify({ navigationCount: navigations.length, violationDirectives: violations.map((value) => value.directive) }, null, 2), contentType: "application/json" });
    const callback = navigations[0] ? new URL(navigations[0]) : null;
    await testInfo.attach("synthetic-consent-receipt.json", { body: JSON.stringify({ browser: testInfo.project.name, issuer, policy: consent?.headers()["referrer-policy"], origin: received[0].origin, status: received[0].status, redirectPolicy: received[0].policy, callbackScheme: callback?.protocol, codePresent: Boolean(callback?.searchParams.get("code")) }, null, 2), contentType: "application/json" });
    expect.soft(received[0].origin).toBe(issuer);
    expect.soft(received[0].status).toBe(303);
    expect.soft(received[0].policy).toBe("same-origin");
    expect.soft(callback && `${callback.protocol}${callback.pathname}`).toBe("com.obsidian-raven.fusion.mac.dev:/auth/callback");
    expect.soft(callback?.searchParams.get("state")).toBe(state);
    expect.soft(callback?.searchParams.get("issuer")).toBe(issuer);
    if (decision === "allow") expect.soft(callback?.searchParams.get("code") ?? "").toMatch(/^[A-Za-z0-9_-]{43}$/);
    else { expect.soft(callback?.searchParams.get("error")).toBe("access_denied"); expect.soft(callback?.searchParams.has("code")).toBe(false); }
    const documentCsp = (await consent!.headersArray()).filter((header) => header.name.toLowerCase() === "content-security-policy").map((header) => header.value);
    expect.soft(documentCsp).toHaveLength(1);
    expect.soft(documentCsp[0]).toContain("form-action 'self' com.obsidian-raven.fusion.mac.dev:");
    expect.soft(documentCsp[0]).not.toContain("'unsafe-inline'");
    expect.soft(received[0].csp).toEqual(documentCsp);
    expect.soft(capabilities.headers()["content-security-policy"]).toContain("form-action 'self';");
    expect.soft(capabilities.headers()["content-security-policy"]).not.toContain("com.obsidian-raven");
    const repeated = await localApi.post(`${issuer}/native/auth/authorize`, { headers: { Origin: issuer }, form: { transactionId: started.transactionId, nonce, decision } });
    expect.soft(repeated.status()).toBe(400);
    expect.soft(await repeated.text()).toContain("This sign-in already finished or was cancelled. Return to Fusion and start again.");
    const rejected = await localApi.post(`${issuer}/native/auth/authorize`, { headers: { Origin: "null", "Content-Type": "application/x-www-form-urlencoded" }, data: "decision=allow" });
    expect.soft(rejected.status()).toBe(403);
    const errorPage = await rejected.text();
    expect.soft(errorPage.includes("the request didn't come from this site")).toBe(true);
    expect.soft(errorPage.includes(user.email)).toBe(true);
    await page.goto(`${issuer}/access-denied?email=forged@example.test`);
    await expect.soft(page.getByText(user.email)).toBeVisible();
    await expect.soft(page.locator(".access-denied-card [role=alert]")).toContainText("not on this server");
    await expect.soft(page.getByText("forged@example.test", { exact: true })).toHaveCount(0);
    const expired = await localApi.get(`${issuer}/native/auth/authorize?transactionId=${randomUUID()}`);
    expect.soft(expired.status()).toBe(400);
    const expiredHtml = await expired.text();
    expect.soft(expiredHtml.includes("This sign-in attempt is invalid or expired. Start again.")).toBe(true);
    expect.soft(expiredHtml.includes(user.email)).toBe(true);
  } finally {
    await localApi?.dispose();
    await context?.close();
    await browserProxy.close();
    if (child && child.exitCode === null && child.signalCode === null) { child.kill(); await new Promise((resolve) => child!.once("exit", resolve)); }
    restoreNetwork?.();
    if (proxy) await close(proxy);
    await close(mock);
    const report = await readFile(networkReport, "utf8").catch((error: NodeJS.ErrnoException) => {
      if (error.code !== "ENOENT") throw error;
      return "";
    });
    await rm(root, { recursive: true, force: true });
    expect(denied.concat(report ? [report.trim()] : []), "Consent fixtures must only reach their approved local origins").toEqual([]);
  }
});
