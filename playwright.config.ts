import { defineConfig, devices } from "@playwright/test";
import { randomUUID } from "node:crypto";
import { tmpdir } from "node:os";
import path from "node:path";

const port = Number(process.env.FUSION_TEST_PORT ?? 3100);
process.env.FUSION_TEST_NETWORK_REPORT ??= path.join(tmpdir(), `fusion-test-egress-${randomUUID()}.txt`);

export default defineConfig({
  testDir: "./tests",
  testIgnore: ["**/immutable-*.spec.ts", "**/signed-in-production-*.spec.ts", "**/phone-pairing.spec.ts"],
  outputDir: "test-results",
  fullyParallel: false,
  workers: 2,
  globalTeardown: "./scripts/check-local-test-network.mjs",
  forbidOnly: Boolean(process.env.CI),
  retries: process.env.CI ? 1 : 0,
  reporter: [["list"], ["html", { open: "never" }]],
  timeout: 30_000,
  expect: { timeout: 5_000 },
  use: {
    baseURL: `http://127.0.0.1:${port}`,
    colorScheme: "dark",
    screenshot: "only-on-failure",
    trace: "retain-on-failure",
    serviceWorkers: "block",
  },
  webServer: {
    command: "node scripts/start-device-server.mjs",
    env: {
      HOSTNAME: "127.0.0.1",
      PORT: String(port),
      FUSION_TEST_NETWORK_REPORT: process.env.FUSION_TEST_NETWORK_REPORT,
      FUSION_PROVIDER_CONTEXT_DATA_ROOT: process.env.FUSION_PROVIDER_CONTEXT_DATA_ROOT ??
        path.join(tmpdir(), `fusion-test-provider-context-${randomUUID()}`),
      // Chat admission and branching use encrypted owner data even with a fake model.
      FUSION_CONNECTION_SECRET: randomUUID() + randomUUID(),
      FUSION_MODEL_BUDGET_DATA_ROOT: path.join(tmpdir(), `fusion-test-model-budget-${randomUUID()}`),
      FUSION_CITATION_DATA_ROOT: path.join(tmpdir(), `fusion-test-citation-${randomUUID()}`),
      FUSION_ALLOW_LOCAL_OWNER_MUTATIONS: "true",
      FUSION_WEB_CODE_WORKSPACE: process.env.FUSION_WEB_CODE_WORKSPACE ?? "true",
    },
    url: `http://127.0.0.1:${port}`,
    reuseExistingServer: false,
    timeout: 120_000,
  },
  projects: [
    {
      name: "chromium",
      use: { ...devices["Desktop Chrome"] },
    },
    {
      name: "webkit",
      testMatch: [
        "**/mobile-web.spec.ts", "**/phone-shell.spec.ts", "**/web-node-pairing.spec.ts",
        "**/mobile-connect-server-shortcut.spec.ts", "**/deployment-status-request-count.spec.ts",
      ],
      use: { ...devices["Desktop Safari"] },
    },
  ],
});
