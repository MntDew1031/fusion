import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const scanner = fileURLToPath(new URL("./check-public-mastra-output.mjs", import.meta.url));

function scan(...paths) {
  const result = spawnSync(process.execPath, [scanner, ...paths], { encoding: "utf8" });
  assert.ifError(result.error);
  return result;
}

async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), "fusion-native-runtime-scan-"));
  t.after(() => rm(root, { recursive: true }));
  const output = join(root, "fusion-native-runtime.cjs");
  const map = `${output}.map`;
  const metadata = join(root, "fusion-native-runtime.meta.json");
  const app = join(root, "Fusion.app");
  const resources = join(app, "Contents", "Resources");
  await mkdir(resources, { recursive: true });
  await writeFile(output, '"use strict"; module.exports = {}\n');
  await writeFile(map, JSON.stringify({ version: 3, sources: ["fixture.ts"], names: [], mappings: "" }));
  await writeFile(metadata, JSON.stringify({ inputs: { "fixture.ts": {} } }));
  await writeFile(join(resources, "fusion-native-runtime.cjs"), '"use strict"; module.exports = {}\n');
  return { output, map, metadata, app, resources };
}

test("accepts a synthetic community runtime, map, metadata and app", async t => {
  const { output, map, metadata, app } = await fixture(t);
  assert.equal(scan(output, map, metadata, app).status, 0);
});

test("rejects a restricted reference present only in a source map", async t => {
  const { output, map, metadata } = await fixture(t);
  await writeFile(map, JSON.stringify({ version: 3, sources: ["fixture/ee/synthetic.ts"], names: [], mappings: "" }));
  const result = scan(output, map, metadata);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /restricted ee path/);
});

test("rejects a restricted marker in minified code inside the app", async t => {
  const { app, resources } = await fixture(t);
  await writeFile(join(resources, "synthetic.js"), 'x={"channel":"mastra.eeTelemetryBridge"};');
  const result = scan(app);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /enterprise telemetry bridge/);
});

test("requires the named runtime source map to exist", async t => {
  const { output, map, metadata } = await fixture(t);
  await rm(map);
  assert.notEqual(scan(output, map, metadata).status, 0);
});

test("Mac exception never accepts a replacement Node or other malformed inline maps", async t => {
  const { app, resources } = await fixture(t);
  const updater = join(resources, "Updater");
  await mkdir(updater);
  const candidate = join(updater, "fusion-node");
  const malformed = "//# sourceMappingURL=data:application/json;base64,bm90LWpzb24=\n";
  await writeFile(candidate, malformed);
  const replacement = scan("--unsigned-mac-app", app);
  assert.equal(replacement.status, 1);
  assert.match(replacement.stderr, /fusion-node.*unreadable inline source map/);
  assert.doesNotMatch(replacement.stdout, /Verified exact official/);

  await rm(candidate);
  await writeFile(join(resources, "fixture.js"), malformed);
  const unrelated = scan("--unsigned-mac-app", app);
  assert.equal(unrelated.status, 1);
  assert.match(unrelated.stderr, /fixture\.js.*unreadable inline source map/);
});
