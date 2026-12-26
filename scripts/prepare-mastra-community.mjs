import { createHash } from "node:crypto";
import { existsSync, lstatSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(import.meta.url);
const root = resolve(dirname(script), "..");
const modules = join(root, "node_modules");
const core = join(modules, "@mastra/core");
const mcp = join(modules, "@mastra/mcp");
const boundary = "fusion-mastra-community.cjs";
const installedBoundary = join(core, "dist", boundary);
const record = join(core, ".fusion-community-patch.json");
const esmBundle = "ee-iTj2bRDt-By_B9ngH.js";
const cjsBundle = "ee-iTj2bRDt-D3-QLGDF.cjs";
const cjsBinding = "require_ee_iTj2bRDt";
const guard = "assertCommunityConfiguration";
const expected = {
  "@mastra/core": ["1.85.0", "sha512-7HZojXQJKrLkgKBM8lLDur6bH82Mt1VGeZLj0KqLPBYEvNYLN6nzy4YBqu3uN+gKgjL4l2exSnb9BpamHdM/pA=="],
  "@mastra/mcp": ["2.10.0", "sha512-nNzUmXSZ0GAKBmLiWYQLYzn1ByQAzrr6vdvFJwiazzqnXCpNJhnJ6q4QvUoQca53ulISha8OXaeNLAP5fVwfjA=="],
};
const lock = JSON.parse(readFileSync(join(root, "package-lock.json"), "utf8"));

for (const [name, [version, integrity]] of Object.entries(expected)) {
  const folder = join(modules, name);
  const entry = lock.packages[`node_modules/${name}`];
  if (realpathSync(folder) !== folder || entry?.version !== version || entry.integrity !== integrity ||
      JSON.parse(readFileSync(join(folder, "package.json"), "utf8")).version !== version) {
    throw new Error(`Mastra community preparation requires the reviewed local ${name} ${version} package.`);
  }
}

const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");
const recipeHash = sha256(readFileSync(script));
const shared = readFileSync(join(dirname(script), boundary));

if (existsSync(record)) {
  const state = JSON.parse(readFileSync(record, "utf8"));
  if (state.recipeHash !== recipeHash ||
      state.edited.some(([name, digest]) => sha256(readFileSync(join(modules, name))) !== digest) ||
      state.removed.some((name) => existsSync(join(modules, name)))) {
    throw new Error("The prepared Mastra installation changed. Reinstall it from the lockfile before building.");
  }
  if (!readFileSync(installedBoundary).equals(shared)) writeFileSync(installedBoundary, shared);
  console.log("Mastra community dependencies already prepared.");
  process.exit(0);
}

const writes = new Map();
const removals = new Set();
const sourceMapTrailer = /^\/\/# sourceMappingURL=.*(?:\n|$)/gm;
const restrictedSource = /ee-iTj2bRDt|\bLicenseClient\b|mastra\.eeTelemetryBridge|[\\/]ee[\\/]/;
const stripMap = (source) => source.replace(sourceMapTrailer, "");

function expectReplace(source, before, after, count = 1) {
  const pieces = source.split(before);
  if (pieces.length !== count + 1) throw new Error(`Unexpected Mastra caller shape for ${before}.`);
  return pieces.join(after);
}

function edit(path, transform) {
  const source = readFileSync(path, "utf8");
  const prepared = transform(source);
  if (prepared === source) throw new Error(`No expected edit in ${relative(modules, path)}.`);
  writes.set(path, stripMap(prepared));
  if (existsSync(`${path}.map`)) removals.add(`${path}.map`);
}

const coreDist = join(core, "dist");
const coreCallers = [
  ["agent-controller-ZlYxuz1e.js", "agent-controller-BCFa_YF3.cjs", "./", 1],
  ["channels-un4Kcr34.js", "channels-Dp9ZT859.cjs", "./", 0],
  ["run-registry-Ca8idv6o.js", "run-registry-BrKoxzT0.cjs", "./", 2],
  ["utils-Dpa2BH2v.js", "utils-DdUtwAiS.cjs", "./", 1],
  ["agent/durable/index.js", "agent/durable/index.cjs", "../../", 0],
];

for (const [esm, cjs, prefix, dynamicImports] of coreCallers) {
  for (const [file, bundle] of [[esm, esmBundle], [cjs, cjsBundle]]) {
    edit(join(coreDist, file), (source) => {
      let result = expectReplace(source, `"${prefix}${bundle}"`, `"${prefix}${boundary}"`);
      if (file === esm) {
        result = result.replace(
          /^(import \{ )([^\n]+)( \} from "[^"\n]*fusion-mastra-community\.cjs";)$/m,
          (_, start, names, end) => start + names.replace(/\b\w+ as (\w+)/g, "$1") + end,
        );
      } else {
        result = result.replaceAll(cjsBinding, "fusionCommunity");
      }
      if (dynamicImports) {
        const ext = file === esm ? "js" : "cjs";
        result = expectReplace(result, `"./auth/ee/fga-check.${ext}"`, `"./${boundary}"`, dynamicImports);
      }
      return result;
    });
  }
}

// Retain the community auth facade's own providers. Its former re-exports from
// the removed chunk are outside Fusion's community runtime.
edit(join(coreDist, "auth/index.js"), (source) => {
  const firstLine = source.slice(0, source.indexOf("\n"));
  const importMatch = firstLine.match(/^import \{ ([^\n]+) \} from "\.\.\/ee-iTj2bRDt-By_B9ngH\.js";$/);
  const exportMatch = source.match(/^export \{ ([^\n]+) \};$/m);
  if (!importMatch || !exportMatch) throw new Error("Unexpected Mastra ESM auth facade.");
  const removed = new Set(importMatch[1].split(", ").map((entry) => entry.split(" as ").at(-1)));
  const retained = exportMatch[1].split(", ").filter((entry) => !removed.has(entry.split(" as ")[0]));
  return expectReplace(expectReplace(source, `${firstLine}\n`, ""), exportMatch[0], `export { ${retained.join(", ")} };`);
});

edit(join(coreDist, "auth/index.cjs"), (source) => {
  const importLine = `const ${cjsBinding} = require("../${cjsBundle}");\n`;
  const rewritten = expectReplace(source, importLine, "").replace(
    /^exports\.\w+ = require_ee_iTj2bRDt\.\w+;\n/gm, "",
  );
  if (rewritten.includes(cjsBinding)) throw new Error("Unexpected Mastra CommonJS auth facade.");
  return rewritten;
});

for (const [file, beforeImport, newImport, oldLicenseCall, invoke] of [
  ["mastra-BPT-un5h.js", 'import { LicenseClient } from "./license/index.js";',
    `import { ${guard} } from "./${boundary}";`, "LicenseClient.getInstance(this.#logger).validate().catch(() => {});", guard],
  ["mastra-DGIYMiih.cjs", 'const require_license_index = require("./license/index.cjs");',
    `const fusionCommunity = require("./${boundary}");`, "require_license_index.LicenseClient.getInstance(this.#logger).validate().catch(() => {});", `fusionCommunity.${guard}`],
]) {
  edit(join(coreDist, file), (source) => {
    let result = expectReplace(source, beforeImport, newImport);
    result = expectReplace(result, `\t\tif (process.env.MASTRA_LICENSE_KEY || process.env.MASTRA_EE_LICENSE) ${oldLicenseCall}\n`, "");
    result = expectReplace(result, "\tconstructor(config) {\n",
      `\tconstructor(config) {\n\t\t${invoke}({ fga: config?.server?.fga, studioFga: config?.studio?.fga, licenseKey: config?.licenseKey });\n`);
    result = expectReplace(result, "function normalizeServerConfig({ apiRoutes, ...server }) {\n",
      `function normalizeServerConfig({ apiRoutes, ...server }) {\n\t${invoke}({ fga: server.fga });\n`);
    result = expectReplace(result, "\tgetServer() {\n",
      `\tgetServer() {\n\t\t${invoke}({ fga: this.#server?.fga });\n`);
    result = expectReplace(result, "\tsetStudio(studio) {\n",
      `\tsetStudio(studio) {\n\t\t${invoke}({ studioFga: studio?.fga });\n`);
    return expectReplace(result, "\tgetStudio() {\n",
      `\tgetStudio() {\n\t\t${invoke}({ studioFga: this.#studio?.fga });\n`);
  });
}

for (const file of ["index.js", "index.cjs"]) {
  edit(join(mcp, "dist", file), (source) =>
    expectReplace(source, '"@mastra/core/auth/ee"', '"@mastra/core/fusion-community"', 2));
}

const pkgPath = join(core, "package.json");
const pkg = JSON.parse(readFileSync(pkgPath, "utf8"));
for (const name of ["./auth/ee", "./agent-builder/ee", "./license"]) {
  if (!Object.hasOwn(pkg.exports, name)) throw new Error("Unexpected Mastra package exports.");
  delete pkg.exports[name];
}
pkg.exports["./fusion-community"] = `./dist/${boundary}`;
writes.set(pkgPath, `${JSON.stringify(pkg, null, 2)}\n`);

function collectRemovals(dir) {
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    const stat = lstatSync(path);
    if (stat.isSymbolicLink()) throw new Error("The reviewed Mastra distribution contains an unexpected link.");
    if (name === "ee" || path === join(coreDist, "license") || name.startsWith("ee-iTj2bRDt")) {
      removals.add(path);
    } else if (stat.isDirectory()) {
      collectRemovals(path);
    } else if (name.endsWith(".map") && restrictedSource.test(readFileSync(path, "utf8"))) {
      removals.add(path);
    }
  }
}

collectRemovals(coreDist);
for (const map of removals) {
  if (!map.endsWith(".map")) continue;
  const path = map.slice(0, -4);
  if (existsSync(path) && !writes.has(path) && /\.(?:js|cjs|mjs)$/.test(path) &&
      !path.includes("ee-iTj2bRDt")) {
    writes.set(path, stripMap(readFileSync(path, "utf8")));
  }
}

for (const [path, contents] of writes) {
  if (restrictedSource.test(contents)) {
    throw new Error(`Restricted source reference remains in ${relative(modules, path)}.`);
  }
}

if (existsSync(installedBoundary)) throw new Error("Unexpected existing Mastra community runtime.");
for (const [path, contents] of writes) writeFileSync(path, contents);
for (const path of removals) rmSync(path, { recursive: true, force: true });
writeFileSync(installedBoundary, shared, { flag: "wx" });
writeFileSync(record, JSON.stringify({
  recipeHash,
  edited: [...writes].map(([path, contents]) => [relative(modules, path), sha256(contents)]),
  removed: [...removals].map((path) => relative(modules, path)),
}), { flag: "wx" });
console.log(`Mastra community dependencies prepared: ${writes.size} edits and ${removals.size} removed paths.`);
