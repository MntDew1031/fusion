import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { executeVerificationCommand, executeVerificationWithRetries } from "../src/lib/test-execution.ts";

const workspace = await mkdtemp(path.join(os.tmpdir(), "fusion-verification-"));
try {
  await writeFile(path.join(workspace, "passing.mjs"), "process.stdout.write('verified')\n");
  await writeFile(path.join(workspace, "failing.mjs"), "process.stderr.write('failure-at-line-7'); process.exit(7)\n");

  const passed = await executeVerificationCommand({
    label: "passing check",
    command: "node",
    args: ["passing.mjs"],
    cwd: ".",
    timeoutMs: 5_000,
  }, workspace);
  assert.equal(passed.exitCode, 0);
  assert.equal(passed.stdout, "verified");

  const retried = await executeVerificationWithRetries({
    label: "failing check",
    command: "node",
    args: ["failing.mjs"],
    cwd: ".",
    timeoutMs: 5_000,
  }, 2, workspace);
  assert.equal(retried.length, 3);
  assert.deepEqual(retried.map((attempt) => attempt.attempt), [1, 2, 3]);
  assert.ok(retried.every((attempt) => attempt.exitCode === 7));
  assert.match(retried[2].stderr, /failure-at-line-7/);

  await assert.rejects(
    executeVerificationCommand({
      label: "blocked executable",
      command: "sh",
      args: ["-c", "true"],
      cwd: ".",
      timeoutMs: 5_000,
    }, workspace),
    /not an allowed verification executable/,
  );
  await assert.rejects(
    executeVerificationCommand({
      label: "escaped cwd",
      command: "node",
      args: ["passing.mjs"],
      cwd: "..",
      timeoutMs: 5_000,
    }, workspace),
    /must stay inside the workspace/,
  );

} finally {
  await rm(workspace, { recursive: true, force: true });
}

console.log("verification workflow regression passed: execution, retry lineage, policy, and containment");
