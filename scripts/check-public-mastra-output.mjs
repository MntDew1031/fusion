#!/usr/bin/env node

// Scan only emitted artifacts passed by the caller. Do not read source or
// node_modules implicitly: the build must provide every output root to check.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { lstat, readFile, readdir, realpath } from "node:fs/promises";
import { basename, dirname, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const args = process.argv.slice(2);
const unsignedMacApp = args[0] === "--unsigned-mac-app";
const signedMacApp = args[0] === "--signed-mac-app";
const forMacApp = unsignedMacApp || signedMacApp;
const roots = forMacApp ? args.slice(1) : args;
if (roots.length === 0 || (forMacApp && (roots.length !== 1 || basename(resolve(roots[0])) !== "Fusion.app"))) {
  process.stderr.write("Usage: node scripts/check-public-mastra-output.mjs <root-or-file> ... | (--unsigned-mac-app|--signed-mac-app) <Fusion.app>\n");
  process.exitCode = 2;
} else {
  const categories = [
    ["restricted ee path", /(?:^|\/)ee\//],
    ["restricted ee bundle", /ee-iTj2bRDt-[A-Za-z0-9_-]+\.(?:cjs|mjs|js)(?:\.map)?/],
    ["license client", /\bLicenseClient\b/],
    ["enterprise telemetry bridge", /mastra\.eeTelemetryBridge/],
  ];
  // Match exactly the arm64 executable verified by stage_node_runtime against
  // the pinned official archive. Normalized, modified and signed copies do
  // not qualify. Keep the path and raw restricted-marker scan for all files.
  const officialMacNodeSHA256 = "ba7073582822078d8c90bca3facacc46690bc5366fab4b815aeef9148cd6e854";
  const pinnedMacNode = forMacApp
    ? join(resolve(roots[0]), "Contents/Resources/Updater/fusion-node")
    : undefined;
  const nodeVerifier = fileURLToPath(new URL("../apps/macos/script/verify_signed_node.py", import.meta.url));
  let verifiedSignedNode = false;
  const findings = [];
  const scanned = new Set();
  let files = 0;
  let errors = 0;

  const displayPath = path => {
    const name = relative(process.cwd(), path) || basename(path);
    // JSON encoding prevents control characters in artifact names from
    // altering terminal output. No file contents or matched snippets print.
    return JSON.stringify(name);
  };

  const record = (path, category) => {
    findings.push({ path, category });
  };

  const normalizePaths = text => text
    .replace(/\\u00(?:2[fF]|5[cC])/g, "/")
    .replace(/%2[fF]|%5[cC]/g, "/")
    .replace(/\\+[\\/]/g, "/")
    .replace(/\\/g, "/");

  const inspectText = (path, text, isNotice = false) => {
    const normalized = normalizePaths(text);
    for (const [category, pattern] of categories) {
      const content = isNotice && category === "restricted ee path"
        ? normalized.replaceAll("https://github.com/mastra-ai/mastra/blob/main/ee/LICENSE", "")
        : normalized;
      if (pattern.test(content)) record(path, category);
    }
  };

  const inspectEmbeddedMaps = (path, text) => {
    // Inline source maps otherwise hide their paths and sourcesContent in
    // base64 or percent-encoded data URLs. External .map files are scanned
    // during ordinary directory traversal.
    const mapUrls = /sourceMappingURL=data:application\/json(?:;[^,\s]*)?,([^\s"'`]+)/g;
    for (const match of text.matchAll(mapUrls)) {
      try {
        const metadata = match[0].slice(0, match[0].indexOf(","));
        const encoded = match[1];
        const decoded = /;base64(?:;|$)/i.test(metadata)
          ? Buffer.from(encoded, "base64").toString("utf8")
          : decodeURIComponent(encoded);
        JSON.parse(decoded);
        inspectText(path, decoded);
      } catch {
        errors++;
        record(path, "unreadable inline source map");
      }
    }
  };

  const scan = async (root, path) => {
    let stat;
    try {
      stat = await lstat(path);
    } catch (error) {
      errors++;
      record(displayPath(path), `read error (${error.code || "unknown"})`);
      return;
    }

    const shown = displayPath(path);
    const artifactPath = relative(dirname(root), path).split(sep).join("/");
    if (stat.isSymbolicLink()) {
      inspectText(shown, artifactPath);
      try {
        const target = await realpath(path);
        const within = relative(root, target);
        if (within === ".." || within.startsWith(`..${sep}`) || resolve(root, within) !== target) {
          errors++;
          record(shown, "symbolic link leaves the artifact root");
        } else {
          await scan(root, target);
        }
      } catch (error) {
        errors++;
        record(shown, `unexamined symbolic link (${error.code || "unknown"})`);
      }
      return;
    }
    if (scanned.has(path)) return;
    scanned.add(path);
    if (stat.isDirectory()) {
      if (basename(path) === "ee") record(shown, "restricted ee directory");
      let entries;
      try {
        entries = await readdir(path);
      } catch (error) {
        errors++;
        record(shown, `read error (${error.code || "unknown"})`);
        return;
      }
      for (const entry of entries) await scan(root, join(path, entry));
      return;
    }
    if (!stat.isFile()) {
      errors++;
      record(shown, "unexamined artifact type");
      return;
    }

    files++;
    inspectText(shown, artifactPath);
    try {
      const bytes = await readFile(path);
      const text = bytes.toString("utf8");
      // The notice's upstream license link points to a policy document,
      // not to a runtime file or source-map entry.
      inspectText(shown, text, basename(path) === "THIRD-PARTY-NOTICES.md");
      let verifiedNode = false;
      if (path === pinnedMacNode) {
        const digest = createHash("sha256").update(bytes).digest("hex");
        if (signedMacApp) {
          const proof = spawnSync("/usr/bin/python3", ["-B", nodeVerifier, path, digest], { timeout: 65_000 });
          verifiedSignedNode = proof.status === 0;
          verifiedNode = verifiedSignedNode;
        } else {
          verifiedNode = digest === officialMacNodeSHA256;
        }
      }
      if (verifiedNode) {
        process.stdout.write(signedMacApp
          ? "Verified signed Node executable matches the official payload.\n"
          : "Verified exact official Mac Node executable before signing.\n");
      } else {
        inspectEmbeddedMaps(shown, text);
      }
    } catch (error) {
      errors++;
      record(shown, `read error (${error.code || "unknown"})`);
    }
  };

  for (const input of roots) {
    const root = resolve(input);
    await scan(root, root);
  }

  if (signedMacApp && !verifiedSignedNode) {
    errors++;
    record(displayPath(pinnedMacNode), "signed Node payload verification failed");
  }

  // One row per file and category keeps a large bundle from flooding logs.
  const unique = new Map(findings.map(finding => [`${finding.path}\0${finding.category}`, finding]));
  for (const { path, category } of unique.values()) {
    process.stderr.write(`${path}: ${category}\n`);
  }
  process.stdout.write(`Public Mastra output scan: ${files} file(s), ${unique.size} finding(s), ${errors} scan error(s).\n`);
  if (unique.size > 0 || errors > 0) process.exitCode = 1;
}
