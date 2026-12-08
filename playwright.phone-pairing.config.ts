import { defineConfig, devices } from "@playwright/test";
import { randomUUID } from "node:crypto";
import { execFileSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const port = 31991;
const nodeOrigin = "https://127.0.0.1:31998";
if (!process.env.FUSION_PHONE_PAIRING_NODE_CWD) {
  throw new Error("Set FUSION_PHONE_PAIRING_NODE_CWD to a local control-node checkout for this dedicated fixture.");
}
const dataRoot = path.join(tmpdir(), `fusion-phone-pairing-${randomUUID()}`);
const tlsDir = mkdtempSync(path.join(tmpdir(), "fusion-phone-pairing-tls-"));
const key = path.join(tlsDir, "key.pem");
const cert = path.join(tlsDir, "cert.pem");
execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256",
  "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=127.0.0.1",
  "-addext", "subjectAltName=IP:127.0.0.1"], { stdio: "ignore" });
process.env.FUSION_PHONE_PAIRING_TLS_KEY = key;
process.env.FUSION_PHONE_PAIRING_TLS_CERT = cert;

export default defineConfig({
  testDir: "./tests",
  testMatch: "phone-pairing.spec.ts",
  outputDir: process.env.FUSION_PHONE_PAIRING_RESULTS ?? path.join(tmpdir(), "fusion-phone-pairing-results"),
  workers: 1,
  fullyParallel: false,
  retries: 0,
  reporter: [["list"]],
  timeout: 60_000,
  expect: { timeout: 8_000 },
  use: {
    baseURL: `https://127.0.0.1:${port}`,
    ignoreHTTPSErrors: true,
    colorScheme: "dark",
    screenshot: "off",
    trace: "off",
    serviceWorkers: "block",
  },
  webServer: {
    command: `npm run dev -- --hostname 127.0.0.1 --port ${port} --experimental-https --experimental-https-key ${key} --experimental-https-cert ${cert}`,
    cwd: process.env.FUSION_PHONE_PAIRING_APP_CWD,
    env: {
      FUSION_TEST_NODE_ORIGIN: nodeOrigin,
      AI_BASE_URL: "http://127.0.0.1:31999/v1",
      AI_PROVIDER_KIND: "openai",
      AI_PROVIDER_ID: "openai",
      AI_MODEL: "fixture-unreachable",
      AI_API_KEY: "fixture-only",
      FUSION_WEB_CODE_WORKSPACE: "false",
      FUSION_ALLOW_LOCAL_OWNER_MUTATIONS: "true",
      FUSION_CONNECTION_SECRET: randomUUID() + randomUUID(),
      FUSION_PROVIDER_CONTEXT_DATA_ROOT: path.join(dataRoot, "provider-context"),
      FUSION_MODEL_BUDGET_DATA_ROOT: path.join(dataRoot, "model-budget"),
      FUSION_CITATION_DATA_ROOT: path.join(dataRoot, "citation"),
      NEXT_TELEMETRY_DISABLED: "1",
    },
    url: `https://127.0.0.1:${port}`,
    ignoreHTTPSErrors: true,
    reuseExistingServer: false,
    timeout: 120_000,
  },
  projects: [
    { name: "chromium", use: { ...devices["Desktop Chrome"] } },
    { name: "webkit", use: { ...devices["Desktop Safari"] } },
  ],
});
