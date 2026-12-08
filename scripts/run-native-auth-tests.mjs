import { spawnSync } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(tmpdir(), "fusion-native-auth-suite-"));
const suites = process.argv[2] === "--share" ? ["test-native-share"]
  : ["test-native-auth", "test-native-auth-endpoints", "test-native-auth-proxy", "test-native-auth-refresh", "test-vault-sync-native", "test-chat-sync-auth", "test-native-auth-clients"];
try {
  for (const suite of suites) {
    const result = spawnSync(process.execPath, [
      ...(suite === "test-native-auth-refresh" ? ["--expose-gc"] : []),
      "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
      "--experimental-strip-types",
      "--import=./scripts/register-ts-test-loader.mjs",
      `scripts/${suite}.mts`,
    ], { env: { ...process.env, FUSION_NATIVE_AUTH_TEST_ROOT: root }, stdio: "inherit" });
    if (result.error) throw result.error;
    if (result.status !== 0) {
      process.exitCode = result.status ?? 1;
      break;
    }
  }
} finally {
  // Windows may keep libSQL's WAL handles open until each fixture process exits.
  await rm(root, { recursive: true, force: true, maxRetries: 3 });
}
