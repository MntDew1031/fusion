import { spawnSync } from "node:child_process";

const suites = [
  "test:review",
  "test:code-apply",
  "test:hosted-checkpoints",
  "test:ui-content",
  "test:citations",
  "test:format",
  "test:access",
  "test:http-safety",
  "test:error-copy",
  "test:approval",
  "test:git",
  "test:terminal",
  "test:preview",
  "test:task-worker",
  "test:governance",
  "test:budget",
  "test:extension-governance",
  "test:marketplace",
  "test:extension-api",
  "test:keyring",
  "test:organization",
  "test:directory-sync",
  "test:projects",
  "test:memberships",
  "test:admin",
  "test:compat",
  "test:evals",
  "test:context",
  "test:context-inspector",
  "test:composer-shortcuts",
  "test:prompt-reactor",
  "test:adversarial",
  "test:telemetry",
  "test:theme-audit",
  "test:transcript-window",
  "test:line-window",
  "test:workflow",
  "test:capability",
  "test:public",
  "test:memory-vault",
  "test:extensions",
  "test:browser-continuity",
  "test:browser-frame",
  "test:browser-ticket",
  "test:browser-broker",
  "test:browser-destinations",
  "test:ssh-destinations",
  "test:layout",
];

const npm = process.env.npm_execpath;
for (const suite of suites) {
  const args = npm ? [npm, "run", suite] : ["run", suite];
  const result = spawnSync(npm ? process.execPath : "npm", args, {
    cwd: process.cwd(),
    env: process.env,
    stdio: "inherit",
  });
  if (result.error) throw result.error;
  if (result.status !== 0) {
    process.exit(result.status ?? 1);
  }
}

console.log(`Fusion deterministic release battery passed (${suites.length}/${suites.length} suites).`);
