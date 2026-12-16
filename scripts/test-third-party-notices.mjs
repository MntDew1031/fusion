#!/usr/bin/env node
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { join } from "node:path";
import test from "node:test";

const [bundle, lockRevision, output] = process.argv.slice(2);
if (!bundle || !/^[a-f0-9]{40}$/.test(lockRevision ?? "") || !output) {
  throw new Error("Usage: node scripts/test-third-party-notices.mjs <Fusion.app> <lock commit> <output.md>");
}

const generator = fileURLToPath(new URL("./generate-third-party-notices.mjs", import.meta.url));
const sourcesDirectory = new URL("../apps/macos/Support/ThirdPartyNotices/", import.meta.url);
const packages = new Map([
  ["@ai-sdk/provider-utils", "4.0.40"],
  ["@workflow/serde", "4.1.0-beta.2"],
  ["@isaacs/ttlcache", "2.1.5"],
  ["lru-cache", "11.5.3"],
]);

test("the bundled dependency inventory includes complete notices for five shipped packages", () => {
  const run = spawnSync(process.execPath,
    [generator, "--bundle", bundle, "--lock-revision", lockRevision, "--output", output],
    { encoding: "utf8" });
  assert.ifError(run.error);
  assert.ok(run.status === 0 || run.status === 2, run.stderr);
  const notices = readFileSync(output, "utf8");
  const evidence = readFileSync(output.replace(/\.md$/i, "") + "-RELEASE-EVIDENCE.md", "utf8");
  const blockers = evidence.match(/## Release blockers\n\n([\s\S]+?)\n\n## Shipped components/)?.[1];
  assert.equal(run.status, 0, blockers ?? run.stdout);
  assert.equal(blockers, "None detected by this inventory.");
  assert.doesNotMatch(notices, /Release blockers|App payload inventory|SHA-256|esbuild package path|Contents\/Resources/);
  assert.equal(readFileSync(join(bundle, "Contents/Resources/THIRD-PARTY-NOTICES.md"), "utf8"), notices);

  const coreDirectory = new URL("../node_modules/@mastra/core/", import.meta.url);
  const coreVersion = JSON.parse(readFileSync(new URL("package.json", coreDirectory), "utf8")).version;
  const coreLicense = readFileSync(new URL("LICENSE.md", coreDirectory), "utf8").replaceAll("\r\n", "\n");
  const coreLicenseHash = createHash("sha256").update(coreLicense).digest("hex").slice(0, 12);
  const coreRow = evidence.split("\n").find(row => row.startsWith(`| @mastra/core | ${coreVersion} | Apache-2.0 | `));
  assert.ok(coreRow?.includes(coreLicenseHash), "Missing the shipped core license in release evidence");
  assert.ok(notices.includes(coreLicense.trim()), "Missing the full shipped core license in the user notices");

  const sources = JSON.parse(readFileSync(new URL("npm-sources.json", sourcesDirectory), "utf8"));
  for (const [name, version] of packages) {
    const rows = evidence.split("\n").filter(row => row.startsWith(`| ${name} | ${version} | `));
    assert.ok(rows.length > 0, `Missing ${name}@${version}`);
    const source = sources.packages[`${name}@${version}`];
    const standard = source.useDeclaredSPDX ? sources.standardLicenses[source.spdx] : undefined;
    const expectedLicense = standard?.sha256 ?? Object.values(source.rootLicenses)[0];
    const expectedNotices = (source.componentNotices ?? []).map(component => component.sha256);
    if (name === "@workflow/serde") expectedNotices.push(source.rootLicenses["LICENSE.md"]);
    for (const row of rows) {
      const columns = row.split("|").map(column => column.trim());
      assert.equal(columns[3], source.spdx);
      assert.equal(columns[4], source.author ? `${source.author} (author in published package.json)`
        : "Published manifest and legal files omit package-level copyright and author");
      assert.ok(columns[6].includes(expectedLicense.slice(0, 12)), row);
      for (const notice of expectedNotices) assert.ok(columns[7].includes(notice.slice(0, 12)), row);
    }
    assert.ok(evidence.includes(expectedLicense.slice(0, 12)));
    for (const notice of expectedNotices) assert.ok(evidence.includes(notice.slice(0, 12)));
    for (const document of [standard, ...(source.componentNotices ?? [])].filter(Boolean)) {
      assert.ok(notices.includes(readFileSync(new URL(document.file, sourcesDirectory), "utf8").replaceAll("\r\n", "\n")), document.file);
    }
  }
});
