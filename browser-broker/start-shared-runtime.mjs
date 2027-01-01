import { spawn } from "node:child_process";
import { mkdirSync } from "node:fs";
import { createRequire } from "node:module";
import { chromiumNetworkArguments } from "./chromium-network.mjs";

const require = createRequire(import.meta.url);
const { chromium } = require("/app/node_modules/playwright-core");

const chromePort = 9222;
const mcpPort = 8931;
const brokerPort = 8932;
const proxyPort = 8930;
const children = new Set();
let stopping = false;

const runtimeHome = "/tmp/browser-home";
mkdirSync(runtimeHome, { recursive: true });
mkdirSync(`${runtimeHome}/.cache`, { recursive: true });
mkdirSync(`${runtimeHome}/.local/share`, { recursive: true });

function launch(command, args, environment = {}) {
  const child = spawn(command, args, {
    stdio: "inherit",
    env: { ...process.env, ...environment },
  });
  children.add(child);
  child.once("exit", (code, signal) => {
    children.delete(child);
    if (!stopping) shutdown(code || signal ? 1 : 0);
  });
  return child;
}

async function waitFor(
  url,
  label,
  maximumMs = 20_000,
  accepts = (response) => response.ok,
) {
  const deadline = Date.now() + maximumMs;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(url, { cache: "no-store", signal: AbortSignal.timeout(1_000) });
      if (accepts(response)) return;
    } catch {
      // The bounded startup probe retries without emitting per-attempt noise.
    }
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(`${label} did not become ready.`);
}

function shutdown(exitCode) {
  if (stopping) return;
  stopping = true;
  for (const child of children) child.kill("SIGTERM");
  const force = setTimeout(() => {
    for (const child of children) child.kill("SIGKILL");
  }, 5_000);
  force.unref();
  Promise.all([...children].map((child) => new Promise((resolve) => child.once("exit", resolve))))
    .finally(() => process.exit(exitCode));
}

process.once("SIGTERM", () => shutdown(0));
process.once("SIGINT", () => shutdown(0));

async function start() {
  launch(process.execPath, ["/opt/fusion/browser-proxy.cjs"], { FUSION_BROWSER_PROXY_PORT: String(proxyPort) });
  await waitFor(`http://127.0.0.1:${proxyPort}/healthz`, "Fusion browser proxy");

  launch(chromium.executablePath(), [
    "--headless=new",
    "--no-sandbox",
    "--disable-dev-shm-usage",
    "--disable-background-networking",
    "--disable-component-update",
    "--disable-breakpad",
    "--disable-crash-reporter",
    "--disable-default-apps",
    "--disable-extensions",
    "--disable-sync",
    "--metrics-recording-only",
    "--no-first-run",
    `--remote-debugging-port=${chromePort}`,
    "--remote-debugging-address=127.0.0.1",
    "--user-data-dir=/tmp/fusion-browser-profile",
    ...chromiumNetworkArguments(proxyPort),
    "about:blank",
  ], {
    HOME: runtimeHome,
    XDG_CACHE_HOME: `${runtimeHome}/.cache`,
    XDG_DATA_HOME: `${runtimeHome}/.local/share`,
  });
  await waitFor(`http://127.0.0.1:${chromePort}/json/version`, "Chromium CDP");

  launch(process.execPath, [
    "/app/cli.js",
    "--headless",
    "--browser", "chromium",
    "--no-sandbox",
    "--isolated",
    "--block-service-workers",
    "--codegen", "none",
    "--caps", "vision",
    "--cdp-endpoint", `http://127.0.0.1:${chromePort}`,
    "--port", String(mcpPort),
    "--host", "127.0.0.1",
    "--allowed-hosts", `127.0.0.1:${mcpPort},localhost:${mcpPort}`,
  ], {
    HOME: runtimeHome,
    XDG_CACHE_HOME: `${runtimeHome}/.cache`,
    XDG_DATA_HOME: `${runtimeHome}/.local/share`,
  });
  await waitFor(
    `http://127.0.0.1:${mcpPort}/mcp`,
    "Playwright MCP",
    20_000,
    (response) => response.status < 500,
  );

  launch(process.execPath, ["/opt/fusion/browser-broker.cjs"], {
    FUSION_BROWSER_BROKER_PORT: String(brokerPort),
    FUSION_BROWSER_UPSTREAM_MCP_URL: `http://127.0.0.1:${mcpPort}/mcp`,
    FUSION_BROWSER_CDP_ENDPOINT: `http://127.0.0.1:${chromePort}`,
  });
  await waitFor(`http://127.0.0.1:${brokerPort}/healthz`, "Fusion browser broker");
  console.log(`Fusion shared browser runtime ready on broker port ${brokerPort}.`);
}

start().catch((error) => {
  console.error(error instanceof Error ? error.message : "Fusion browser runtime startup failed.");
  shutdown(1);
});
