import assert from "node:assert/strict";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-preview-runtime-"));
process.env.FUSION_WORKSPACE_ROOT = root;
process.env.FUSION_ALLOW_LOCAL_OWNER_MUTATIONS = "true";
const { discoverPreviewScripts, inspectDevContainer, managedPreviewRuntimeStatus, packagePreviewCommand } = await import("../src/lib/preview-runtime");
const { PREVIEW_CONTENT_SECURITY_POLICY, previewProxyResponseHeaders } = await import("../src/lib/preview-security");

try {
  await writeFile(path.join(root, "preview.mjs"), "import http from 'node:http'; const port=Number(process.env.PORT); http.createServer((req,res)=>{res.setHeader('content-type','text/html');res.end('<html><head></head><body>PREVIEW_OK</body></html>')}).listen(port,'127.0.0.1');\n");
  await writeFile(path.join(root, "package.json"), JSON.stringify({ scripts: { preview: "node preview.mjs", test: "node --test" } }));
  await mkdir(path.join(root, ".git", "fusion-worktrees", "task"), { recursive: true });
  await writeFile(path.join(root, ".git", "fusion-worktrees", "task", "package.json"), JSON.stringify({ scripts: { dev: "node preview.mjs" } }));
  await writeFile(path.join(root, ".git", "fusion-worktrees", "task", "preview.mjs"), "setInterval(()=>{},1000)\n");
  await mkdir(path.join(root, ".devcontainer"), { recursive: true });
  await writeFile(path.join(root, ".devcontainer", "devcontainer.json"), JSON.stringify({ name: "Fusion Dev", image: "node:22-alpine", workspaceFolder: "/workspace", forwardPorts: [3000, "localhost:4111"], postCreateCommand: "npm ci", privileged: true, mounts: ["source=/tmp,target=/host,type=bind"] }));

  const discovery = await discoverPreviewScripts(".");
  assert.deepEqual(discovery, { packageManager: "npm", scripts: ["preview"] });
  assert.deepEqual(await discoverPreviewScripts(".git/fusion-worktrees/task"), { packageManager: "npm", scripts: ["dev"] });
  await assert.rejects(discoverPreviewScripts("../outside"), /managed Git worktree/);

  assert.deepEqual(packagePreviewCommand("npm", "preview"), { executable: "npm", args: ["run", "preview"], packageManager: "npm", script: "preview" });
  assert.deepEqual(packagePreviewCommand("yarn", "dev"), { executable: "yarn", args: ["run", "dev"], packageManager: "yarn", script: "dev" });
  assert.throws(() => packagePreviewCommand("npm", "../../escape"), /previewScriptSchema|Invalid/);
  const devContainer = await inspectDevContainer(".");
  assert.equal(devContainer.configured, true);
  assert.equal(devContainer.image, "node:22-alpine");
  assert.deepEqual(devContainer.forwardPorts, [3000, 4111]);
  assert.deepEqual(devContainer.blockedFeatures.sort(), ["mounts", "privileged"]);
  assert.equal(devContainer.execution, "operator-runtime-required");
  assert.match(PREVIEW_CONTENT_SECURITY_POLICY, /(?:^|; )sandbox allow-scripts allow-forms allow-modals allow-popups(?:;|$)/);
  assert.doesNotMatch(PREVIEW_CONTENT_SECURITY_POLICY, /allow-same-origin|allow-top-navigation|allow-downloads/);

  process.env.FUSION_PREVIEW_RUNTIME_URL = "http://127.0.0.1:4310";
  process.env.FUSION_PREVIEW_RUNTIME_TOKEN = "fixture-only-token";
  try {
    const status = managedPreviewRuntimeStatus();
    assert.equal(status.enabled, false);
    assert.match(status.reason, /per-session isolation/);
  } finally {
    delete process.env.FUSION_PREVIEW_RUNTIME_URL;
    delete process.env.FUSION_PREVIEW_RUNTIME_TOKEN;
  }

  for (const contentType of ["Text/HTML; charset=utf-8", "application/xhtml+xml", "image/svg+xml", "text/css", ""]) {
    const upstream = new Headers({ "cache-control": "public, max-age=86400", "set-cookie": "untrusted=1" });
    if (contentType) upstream.set("content-type", contentType);
    const { headers, isHtml } = previewProxyResponseHeaders(upstream);
    assert.equal(isHtml, contentType.startsWith("Text/HTML"));
    assert.equal(headers.get("content-security-policy"), PREVIEW_CONTENT_SECURITY_POLICY);
    assert.equal(headers.get("x-content-type-options"), "nosniff");
    assert.equal(headers.get("cache-control"), "private, no-store");
    assert.equal(headers.get("set-cookie"), null);
    assert.equal(headers.get("content-type"), contentType || null);
  }

  const repositoryRoot = fileURLToPath(new URL("../", import.meta.url));
  const webRuntimeSource = await readFile(path.join(repositoryRoot, "src/lib/preview-runtime.ts"), "utf8");
  const workerSource = await readFile(path.join(repositoryRoot, "scripts/preview-worker.mjs"), "utf8");
  const workerManifest = await readFile(path.join(repositoryRoot, "deploy/flux/ai-stack/fusion/preview-runtime.yaml"), "utf8");
  const appManifest = await readFile(path.join(repositoryRoot, "deploy/flux/ai-stack/fusion/app.yaml"), "utf8");
  assert.doesNotMatch(webRuntimeSource, /node:child_process|\bspawn\s*\(/, "the web runtime must never execute preview processes");
  assert.doesNotMatch(workerSource, /node:child_process|\bspawn\s*\(/, "the worker must not execute previews without per-session isolation");
  assert.match(workerManifest, /name: fusion-preview-runtime/);
  assert.match(workerManifest, /readOnlyRootFilesystem: true/);
  assert.match(workerManifest, /automountServiceAccountToken: false/);
  assert.match(appManifest, /FUSION_PREVIEW_RUNTIME_URL/);
} finally {
  await rm(root, { recursive: true, force: true });
  delete process.env.FUSION_WORKSPACE_ROOT;
  delete process.env.FUSION_ALLOW_LOCAL_OWNER_MUTATIONS;
}

console.log("Fusion managed preview lifecycle regression passed.");
