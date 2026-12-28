#!/usr/bin/env node
// Inventory the exact native payload; never infer bundled dependencies from package.json.
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, lstatSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { basename, join, resolve, relative } from "node:path";

const scriptRepo = resolve(import.meta.dirname, "..");
const args = process.argv.slice(2);
let repo = scriptRepo, bundle, lockRevision, lockFile, output = join(scriptRepo, "THIRD-PARTY-NOTICES.md"), evidenceOutput, check = false, verify = false;
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--bundle") bundle = resolve(args[++i]);
  else if (args[i] === "--source-root") repo = resolve(args[++i]);
  else if (args[i] === "--lock-revision") lockRevision = args[++i];
  else if (args[i] === "--lock-file") lockFile = resolve(args[++i]);
  else if (args[i] === "--output") output = resolve(args[++i]);
  else if (args[i] === "--evidence-output") evidenceOutput = resolve(args[++i]);
  else if (args[i] === "--check") check = true;
  else if (args[i] === "--verify") verify = true;
  else throw new Error(`Unknown argument: ${args[i]}`);
}
if (!bundle || Boolean(lockRevision) === Boolean(lockFile) || (check && verify)) throw new Error("Usage: node scripts/generate-third-party-notices.mjs --bundle <Fusion.app> (--lock-revision <commit> | --lock-file <package-lock.json>) [--output <file>] [--evidence-output <file>] [--check | --verify]");
evidenceOutput ??= output.replace(/\.md$/i, "") + "-RELEASE-EVIDENCE.md";
if (evidenceOutput === output) throw new Error("Notice and evidence output paths must differ");

const blockers = [];
const text = path => readFileSync(path, "utf8");
const json = path => JSON.parse(text(path));
const digest = bytes => createHash("sha256").update(bytes).digest("hex");
const fileHash = path => digest(readFileSync(path));
const code = value => `\`${String(value).replaceAll("`", "'")}\``;
const line = value => String(value).replaceAll("|", "\\|").replaceAll("\n", " ");
const excerptCopyright = value => [...new Set(value.split(/\r?\n/).map(s => s.trim().replace(/^\*\s*/, "")).filter(s => /^(?:#\s*)?(?:copyright\s*(?:\(c\)|©)?|©)/i.test(s) && !/copyright (?:notice|holder|license|owner|statement|\[|and permission|in it|is)/i.test(s)))].slice(0, 12);
function addBlocker(message) { blockers.push(message); }
function requireFile(path) { if (!existsSync(path)) { addBlocker(`Missing payload/source: ${path}`); return false; } return true; }
function licenseLabel(value, name) {
  if (!value || typeof value !== "string") { addBlocker(`${name}: missing installed license metadata`); return "UNKNOWN"; }
  if (/\b(?:AGPL|GPL)(?:-|\b)/i.test(value)) addBlocker(`${name}: GPL/AGPL license ${value}`);
  if (/UNKNOWN|UNLICENSED|SEE LICENSE IN/i.test(value)) addBlocker(`${name}: unresolved license ${value}`);
  return value;
}
function section(title, body) { return `\n### ${title}\n\n${body.trimEnd()}\n`; }
function verbatim(value) {
  value = value.replaceAll("\r\n", "\n");
  let length = 3;
  for (const match of value.matchAll(/^\s*(~{3,})/gm)) length = Math.max(length, match[1].length + 1);
  const fence = "~".repeat(length);
  return `\n${fence}text\n${value}${value.endsWith("\n") ? "" : "\n"}${fence}\n`;
}
function filesUnder(root) {
  const results = [];
  const visit = dir => { for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isSymbolicLink()) { addBlocker(`Symlink in shipped payload: ${relative(bundle, full)}`); continue; }
    if (entry.isDirectory()) visit(full);
    else if (entry.isFile()) results.push(relative(bundle, full));
  } };
  visit(root);
  return results.sort();
}

const contents = join(bundle, "Contents");
const resources = join(contents, "Resources");
const runtime = join(resources, "fusion-native-runtime.cjs");
const node = join(resources, "Updater/fusion-node");
const nodeLicense = join(resources, "Updater/node-LICENSE");
const swiftLicense = join(resources, "Licenses/SwiftTerm-LICENSE.txt");
const goLicense = join(resources, "RemoteHelper/go-LICENSE");
const xsysLicense = join(resources, "RemoteHelper/x-sys-LICENSE");
const metaPath = join(repo, "apps/macos/Runtime/dist/fusion-native-runtime.meta.json");
const builtRuntime = join(repo, "apps/macos/Runtime/dist/fusion-native-runtime.cjs");
for (const path of [runtime, node, nodeLicense, swiftLicense, goLicense, xsysLicense, metaPath, builtRuntime]) requireFile(path);
if (blockers.length) throw new Error(blockers.join("\n"));
if (fileHash(runtime) !== fileHash(builtRuntime)) addBlocker("Shipped runtime differs from metafile build output");
const meta = json(metaPath);
const out = meta.outputs?.["apps/macos/Runtime/dist/fusion-native-runtime.cjs"];
if (!out || out.bytes !== readFileSync(runtime).length) addBlocker("esbuild metafile does not match shipped runtime length");
if (!out?.inputs) throw new Error("esbuild metafile lacks the runtime output input inventory");
const lockBytes = lockRevision
  ? execFileSync("git", ["show", `${lockRevision}:package-lock.json`], { cwd: repo })
  : readFileSync(lockFile);
const lockSha = digest(lockBytes);
const lock = JSON.parse(lockBytes).packages;
const swiftPin = json(join(repo, "apps/macos/TerminalSpike/renderer/Policy/UPSTREAM.json"));
const swiftSource = join(repo, "apps/macos/TerminalSpike/renderer/Policy/LICENSE");
if (fileHash(swiftLicense) !== fileHash(swiftSource) || fileHash(swiftSource) !== swiftPin.licenseSHA256) addBlocker("SwiftTerm license differs from the pinned policy source");
// The SwiftTerm-derived notices below were reviewed against this renderer pin.
if (swiftPin.revision !== "5d14406844143538cd8f8851d2d8a67c1fe443e5") {
  addBlocker("SwiftTerm changed: recheck libsixel, Ghostty and Unicode source notices");
}
const buildOnlySwiftPackages = new Set(["swift-argument-parser", "swift-docc-plugin", "swift-docc-symbolkit"]);
const swiftResolutions = ["apps/macos/Package.resolved", "apps/macos/TerminalSpike/renderer/Package.resolved"].map(path => {
  const bytes = readFileSync(join(repo, path));
  const pins = JSON.parse(bytes).pins;
  for (const { identity } of pins) {
    if (!buildOnlySwiftPackages.has(identity)) addBlocker(`Unclassified SwiftPM pin in ${path}: ${identity}`);
  }
  const versions = pins.map(({ identity, state }) => code(`${identity} ${state.version ?? state.revision}`));
  return `- ${code(path)} (SHA-256 ${code(digest(bytes))}) pins ${versions.join(", ")}.`;
});
const packaging = text(join(repo, "apps/macos/Support/Packaging.conf"));
const version = packaging.match(/^FUSION_EXPECTED_VERSION="([^"]+)"$/m)?.[1];
const build = packaging.match(/^FUSION_EXPECTED_BUILD="([0-9]+)"$/m)?.[1];
const licensor = text(join(repo, "LICENSE")).match(/^Licensor: (.+)$/m)?.[1];
if (!version || !build || !licensor) throw new Error("Missing Fusion release or license metadata");
const fusionAttribution = `Fusion ${version} (${build}), Apache-2.0 with Commons Clause v1.0. Copyright © ${licensor}.`;
const nodeVersion = execFileSync(node, ["--version"], { encoding: "utf8" }).trim();
if (!/^v\d+\.\d+\.\d+$/.test(nodeVersion)) addBlocker(`Unrecognized shipped Node version: ${nodeVersion}`);

// esbuild uses a physical path (often a shared node_modules symlink). Preserve
// nested node_modules segments so lockfile lookup identifies the actual package.
const npmPaths = new Map();
for (const [input, contribution] of Object.entries(out.inputs)) {
  if (!Number.isInteger(contribution.bytesInOutput) || contribution.bytesInOutput < 0) throw new Error(`Invalid esbuild byte count: ${input}`);
  if (contribution.bytesInOutput === 0) continue;
  const first = input.indexOf("node_modules/");
  if (first < 0) continue;
  const suffix = input.slice(first);
  const segments = suffix.split("/");
  const firstName = segments[1].startsWith("@") ? 2 : 1;
  let count = firstName + 1;
  while (segments[count] === "node_modules") count += segments[count + 1]?.startsWith("@") ? 3 : 2;
  const key = segments.slice(0, count).join("/");
  const physical = resolve(repo, input.slice(0, first) + key);
  npmPaths.set(key, physical);
}
const npmRecords = [];
const licenseTexts = new Map();
const noticeTexts = new Map();
const reviewedDirectory = join(repo, "apps/macos/Support/ThirdPartyNotices");
const reviewedSources = json(join(reviewedDirectory, "npm-sources.json"));
const licenseName = /^(?:LICENSE|LICENCE|COPYING)(?:[._-][a-z0-9]+)*$/i;
const noticeName = /^NOTICE(?:[._-][a-z0-9]+)*$/i;
const codeExtension = /\.(?:[cm]?[jt]s|map)$/i;
const rootLicensePointer = /see the license file in the root of this repository/i;

function readPackageDocuments(directory, pattern, identity) {
  const documents = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    if (!pattern.test(entry.name) || codeExtension.test(entry.name)) continue;
    if (!entry.isFile()) {
      addBlocker(`${identity}: ${entry.name} is not a regular file`);
      continue;
    }
    documents.push({ name: entry.name, body: text(join(directory, entry.name)) });
  }
  return documents.sort((a, b) => a.name.localeCompare(b.name));
}

function samePublishedFiles(documents, expected) {
  return documents.length === Object.keys(expected).length &&
    documents.every(({ name, body }) => expected[name] === digest(body));
}

function publishedAuthor(author) {
  return typeof author === "string" ? author.split(/[<(]/, 1)[0].trim() : author?.name ?? null;
}

function reviewedSource(installed, locked, licenses, notices, identity) {
  const source = reviewedSources.packages[identity];
  if (!source) return undefined;
  if (source.integrity !== locked?.integrity || source.url !== locked?.resolved ||
      source.spdx !== installed.license || source.author !== publishedAuthor(installed.author) ||
      !samePublishedFiles(licenses, source.rootLicenses) || !samePublishedFiles(notices, source.rootNotices)) {
    addBlocker(`${identity}: installed metadata or legal files differ from the reviewed npm archive`);
    return undefined;
  }
  return source;
}

function reviewedText(entry) {
  if (basename(entry.file) !== entry.file) throw new Error("Invalid reviewed notice filename");
  const path = join(reviewedDirectory, entry.file);
  if (!lstatSync(path).isFile()) throw new Error(`Reviewed notice is not a regular file: ${entry.file}`);
  const bytes = readFileSync(path);
  if (digest(bytes) !== entry.sha256) throw new Error(`Reviewed notice bytes changed: ${entry.file}`);
  return bytes.toString("utf8");
}

function recordText(collection, body, origin) {
  const hash = digest(body);
  if (!collection.has(hash)) collection.set(hash, { body, origins: new Set() });
  collection.get(hash).origins.add(origin);
  return code(hash.slice(0, 12));
}

function textSections(collection, kind) {
  return [...collection].sort(([a], [b]) => a.localeCompare(b)).map(([hash, { body, origins }]) =>
    section(`npm ${kind} SHA-256 ${hash}`,
      [...origins].sort().map(origin => `- ${origin}`).join("\n") + "\n" + verbatim(body)));
}

for (const [key, physical] of [...npmPaths].sort(([a], [b]) => a.localeCompare(b))) {
  const manifestPath = join(physical, "package.json");
  if (!requireFile(manifestPath)) continue;
  const installed = json(manifestPath);
  const locked = lock[key];
  if (!locked) addBlocker(`${installed.name}@${installed.version}: absent from package-lock.json (${key})`);
  else if (locked.version !== installed.version) addBlocker(`${installed.name}: lock ${locked.version}, bundled source ${installed.version} (${key})`);
  const identity = `${installed.name}@${installed.version}`;
  const license = licenseLabel(installed.license, installed.name);
  const licenses = readPackageDocuments(physical, licenseName, identity);
  const notices = readPackageDocuments(physical, noticeName, identity);
  const reviewed = reviewedSource(installed, locked, licenses, notices, identity);
  const fullLicenses = licenses.filter(({ body }) => body.trim() && !rootLicensePointer.test(body));
  const licenseRefs = fullLicenses.map(({ name, body }) =>
    recordText(licenseTexts, body, `${code(identity)} published ${code(name)}`));
  const noticeRefs = notices.map(({ name, body }) =>
    recordText(noticeTexts, body, `${code(identity)} published ${code(name)}`));
  if (!licenseRefs.length) {
    const standard = reviewed?.useDeclaredSPDX && reviewedSources.standardLicenses[reviewed.spdx];
    if (standard) {
      licenseRefs.push(recordText(licenseTexts, reviewedText(standard),
        `${code(identity)} declared ${code(reviewed.spdx)} in its published ${code("package.json")}. The standard text comes from ${code(standard.url)}.`));
      for (const { name, body } of licenses) {
        noticeRefs.push(recordText(noticeTexts, body, `${code(identity)} published repository license pointer ${code(name)}`));
      }
    } else {
      addBlocker(`${identity}: no full license text from the package or a verified SPDX source`);
    }
  }
  if (reviewed?.upstreamLicense) {
    const upstream = reviewed.upstreamLicense;
    licenseRefs.push(recordText(licenseTexts, reviewedText(upstream),
      `${code(identity)} exact release-source license at ${code(upstream.url)}`));
  }
  for (const component of reviewed?.componentNotices ?? []) {
    noticeRefs.push(recordText(noticeTexts, reviewedText(component),
      `${code(identity)} component notice from published ${code(component.member)}`));
  }
  const copyrights = [...new Set([...fullLicenses, ...notices].flatMap(({ body }) => excerptCopyright(body)))];
  if (!copyrights.length && !reviewed) addBlocker(`${identity}: package copyright attribution needs source review`);
  const attribution = copyrights.join(" · ") || (reviewed?.author
    ? `${reviewed.author} (author in published package.json)`
    : reviewed ? "Published manifest and legal files omit package-level copyright and author" : "UNKNOWN");
  npmRecords.push({ name: installed.name, version: installed.version, license, key, attribution, licenseRefs, noticeRefs });
}
const external = [...new Set(out?.imports?.filter(entry => entry.external && !entry.path.startsWith("node:") && !["assert", "async_hooks", "buffer", "child_process", "crypto", "dns", "events", "fs", "fs/promises", "http", "https", "module", "net", "os", "path", "process", "stream", "stream/web", "tls", "url", "util", "zlib"].includes(entry.path)).map(entry => entry.path) ?? [])].sort();

const goMod = text(join(repo, "remote-helper/go.mod"));
const goVersion = goMod.match(/^go (\S+)/m)?.[1];
const xsysVersion = goMod.match(/golang\.org\/x\/sys (\S+)/)?.[1];
// The release-pinned Go toolchain vendors this package in its DNS resolver.
const vendoredGoDNS = "v0.55.1-0.20260731170536-c1d18010be90";
const goPatents = join(resources, "RemoteHelper/go-PATENTS");
const goSourceNotices = [];
for (const [title, file, expected] of [
  ["Inferno memory move in Go 1.27.4", "inferno-memmove-MIT.txt", "b29230c2fd1b481ef5306da20b8c49a3c8211255d44db7007156321fb270463d"],
  ["SunPro logarithm in Go 1.27.4", "sunpro-log-notice.txt", "1fad26590385d93b00c0d91989ee71cd1c91c74a126485f1b4f0bb44f7a32354"],
]) {
  const path = join(repo, "remote-helper/licenses", file);
  if (!requireFile(path)) continue;
  if (fileHash(path) !== expected) addBlocker(`${title}: reviewed source notice changed`);
  else goSourceNotices.push(section(title, verbatim(text(path))));
}
const nativeNoticeComponents = [
  "- **libsixel 1.8.6 color routines**, adapted by SwiftTerm from `src/fromsixel.c` (revision `554335482137b4b4c1da7d461d884aea1d9d689f`, same file as 1.8.6). MIT, Hayaki Saito, with the original sixel notice from kmiya@culti.",
  "- **Ghostty URL and path matching**, adapted by SwiftTerm from `src/config/url.zig` (revision `f66064b0b09e99d8877f9201f8c90f9b2edbbf25`). MIT, Mitchell Hashimoto and Ghostty contributors.",
  "- **Unicode Character Database 17.0.0**, used in SwiftTerm’s width, emoji variation, Arabic shaping and mirroring tables and Go’s Unicode tables. Data copyright © 2025 Unicode, Inc. Unicode License V3.",
  "- **Swift 6.4.2 Compatibility56**, linked by Apple's Xcode, exact Apple source revision not published. Copyright © 2014–2020 Apple Inc. and the Swift project authors. Apache-2.0 with the Swift Runtime Library Exception.",
  "- **Clang compiler-rt**, linked by Apple's Xcode, exact Apple source revision not published. Apache-2.0 with LLVM Exceptions.",
];
const nativeSourceNotices = [];
for (const [title, file, expected] of [
  ["libsixel 1.8.6", "libsixel-1.8.6-LICENSE", "f719f01f57fec5dea2103ce3b2443b0d457bac44dcb8989f08885116bae12d18"],
  ["Original sixel license, 2014-03-02 source", "libsixel-1.8.6-LICENSE.sixel", "0ca026a0d26e71c6c3c2fae5593eff1d259f3111e88a208644955dec33127432"],
  ["Ghostty URL and path matching", "ghostty-f66064b-LICENSE", "386211873e5b7a02f663ae4d7adf96285999f91608f8f9f31fecfd0f4095e6f1"],
  ["Unicode Character Database 17.0.0", "unicode-17.0.0-LICENSE", "fe5c62b543e287981db198f2acfa0ca732d12591a1024536dc8fd85dacd77104"],
  ["Swift 6.4.2 Compatibility56", "swift-6.4.2-LICENSE.txt", "770af8291f708538d8ff885a0bbc4e045cd700531741c4f99528d435c14d7f55"],
  ["Clang compiler-rt", "compiler-rt-LICENSE.txt", "1a8f1058753f1ba890de984e48f0242a3a5c29a6a8f2ed9fd813f36985387e8d"],
]) {
  const path = join(repo, "apps/macos/Support/ThirdPartyNotices", file);
  if (!requireFile(path)) continue;
  if (fileHash(path) !== expected) addBlocker(`${title}: reviewed source notice changed`);
  else nativeSourceNotices.push(section(title, verbatim(text(path))));
}
if (goVersion !== "1.27.4" ||
    fileHash(goLicense) !== "911f8f5782931320f5b8d1160a76365b83aea6447ee6c04fa6d5591467db9dad" ||
    !requireFile(goPatents) ||
    fileHash(goPatents) !== "96f408bfae65bf137fc2525d3ecb030271c50c1e90799f87abf8846d8dd505cc") {
  addBlocker("Go standard-library vendored DNS license needs source review");
}
for (const arch of ["amd64", "arm64"]) {
  const helper = join(resources, `RemoteHelper/fusion-remote-helper-${arch}`);
  if (!requireFile(helper)) continue;
  try {
    const build = execFileSync(process.env.GO || "go", ["version", "-m", helper], { encoding: "utf8" });
    if (!build.includes(`go${goVersion}`) || !build.includes(`golang.org/x/sys\t${xsysVersion}`) || !build.includes(`GOARCH=${arch}`)) addBlocker(`Remote helper ${arch}: embedded Go modules differ from go.mod`);
  } catch { addBlocker(`Remote helper ${arch}: could not verify embedded Go build info`); }
}
for (const [name, source] of [["go-LICENSE", "go-LICENSE"], ["go-PATENTS", "go-PATENTS"], ["x-sys-LICENSE", "x-sys-LICENSE"], ["x-sys-PATENTS", "x-sys-PATENTS"]]) {
  const shipped = join(resources, "RemoteHelper", name);
  const local = join(repo, "remote-helper/licenses", source);
  if (!requireFile(shipped) || fileHash(shipped) !== fileHash(local)) addBlocker(`Remote helper ${name} does not match pinned source notice`);
}
const payload = filesUnder(contents);
const legalCopies = new Set([
  "Contents/Resources/THIRD-PARTY-NOTICES.md",
  "Contents/Resources/Licenses/THIRD-PARTY-NOTICES.md",
  "Contents/Resources/Licenses/Fusion-LICENSE.txt",
]);
const auditedPayload = payload.filter(path => !legalCopies.has(path));
const fusionLicenseCopy = join(resources, "Licenses/Fusion-LICENSE.txt");
if (existsSync(fusionLicenseCopy) && fileHash(fusionLicenseCopy) !== fileHash(join(repo, "LICENSE"))) addBlocker("Bundled Fusion-LICENSE.txt differs from repository LICENSE");
const known = /^(?:Contents\/(?:CodeResources|_CodeSignature\/CodeResources|Info\.plist|MacOS\/FusionMac|Helpers\/(?:FusionTerminalBootstrap|FusionLanguageServiceHelper)|Resources\/(?:Assets\.car|Fusion(?:Drops|Galaxy)(?:Dark|Light)\.png|Fusion\.icns|fusion-native-runtime\.cjs|THIRD-PARTY-NOTICES\.md|SwiftTerm_SwiftTerm\.bundle\/(?:Shaders\.metal|default\.metallib)|Licenses\/(?:SwiftTerm-LICENSE\.txt|Fusion-LICENSE\.txt|THIRD-PARTY-NOTICES\.md)|Updater\/(?:fusion-node|atomic-publication|update-helper|node-LICENSE|script\/(?:packaging_common|update_candidate|install_candidate)\.sh|Support\/Packaging\.conf)|RemoteHelper\/(?:fusion-remote-helper-(?:amd64|arm64)|(?:go|x-sys)-(?:LICENSE|PATENTS)|(?:container-)?pins\.json))))$/;
const zipDirectory = "Contents/Resources/morning-brief-places.json";
const shipsZipDirectory = payload.includes(zipDirectory);
const zipDirectoryHash = "67d215dfd1afc7b65a6c38b5e54d05bbc20b1c582e6d86983d6332f7bb545b74";
const zipDirectoryCredit = "- **U.S. Census Bureau 2025 Gazetteer ZIP Code Tabulation Areas**, used for the approximate locations in Weather setup. Fusion rounds the Census interior points to two decimal places.";
if (shipsZipDirectory && fileHash(join(bundle, zipDirectory)) !== zipDirectoryHash) {
  addBlocker("The shipped Weather ZIP directory differs from the reviewed Census data");
}
for (const path of payload) {
  if (path !== zipDirectory && !known.test(path)) addBlocker(`Unclassified shipped payload: ${path}`);
}
const fontPayload = payload.filter(path => /\.(?:ttf|otf|woff2?)$/i.test(path));
if (fontPayload.length) addBlocker(`Font payload requires attribution: ${fontPayload.join(", ")}`);

const rows = npmRecords.map(p => `| ${line(p.name)} | ${line(p.version)} | ${line(p.license)} | ${line(p.attribution)} | ${code(p.key)} | ${p.licenseRefs.join(", ") || "UNKNOWN"} | ${p.noticeRefs.join(", ") || "—"} |`).join("\n");
const evidenceText = [
  "# Fusion macOS third-party release evidence",
  "",
  "Generated from the app payload and its matching esbuild metafile. The unresolved entries below block distribution.",
  "",
  `The ${code(basename(bundle))} inventory covers ${auditedPayload.length} regular payload files. Runtime SHA-256 ${code(fileHash(runtime))}. Lockfile SHA-256 ${code(lockSha)}${lockRevision ? ` (Git ${code(lockRevision + ":package-lock.json")})` : ""}.`,
  "",
  "## Release blockers",
  "",
  ...(blockers.length ? blockers.map(value => `- ${value}`) : ["None detected by this inventory."]),
  "",
  "## Shipped components",
  "",
  ...(shipsZipDirectory ? [`${zipDirectoryCredit} SHA-256 ${code(zipDirectoryHash)}.`] : []),
  `- **SwiftTerm ${swiftPin.tag}** (${swiftPin.revision}), MIT. Copyright: ${excerptCopyright(text(swiftLicense)).join("; ")}. The bundled license follows below.`,
  `- **Node.js ${nodeVersion}**, MIT with bundled third-party terms. ${excerptCopyright(text(nodeLicense)).slice(0, 2).join(" ")} The upstream LICENSE includes the embedded dependency notices. The npm CLI and esbuild run at build time.`,
  `- **Go ${goVersion} runtime/standard library** and **golang.org/x/sys ${xsysVersion}**, BSD-3-Clause. Copyright: ${excerptCopyright(text(goLicense)).join("; ")}. The two cross-platform remote helper binaries embed these versions. Full license and patent notices follow below.`,
  `- **golang.org/x/net/dns/dnsmessage** (${vendoredGoDNS}), vendored by Go ${goVersion}. Its BSD-3-Clause license and patent notice match the packaged Go files byte for byte.`,
  "- **Inferno memory move and SunPro logarithm**, from the Go 1.27.4 runtime and standard library sources. Both source notices are reproduced in the bundled notices.",
  ...nativeNoticeComponents,
  `- **Fusion updater helper and atomic publication tool**, ${fusionAttribution}`,
  `- **Fusion application, terminal bootstrap, language service helper, remote helper, shell scripts and artwork**, ${fusionAttribution} SwiftTerm's shader is covered by its MIT license above.`,
  "",
  "The app and its helpers link the first-party targets and the pinned SwiftTerm renderer. The resolver also records the build and documentation packages below.",
  "",
  ...swiftResolutions,
  "",
  "## App payload inventory",
  "",
  "The bundle also carries copies of this notice and the Fusion project license.",
  "",
  ...auditedPayload.map(path => `- ${code(path)}`),
  "",
  "## Bundled JavaScript packages",
  "",
  "Package rows come from positive-byte esbuild inputs in the matched runtime. The generator checks installed versions against the lockfile and lists the available published attribution. It groups full license and notice texts by SHA-256.",
  "",
  "| Package | Installed version | License metadata | Published attribution | esbuild package path | License SHA-256 prefix | Notice SHA-256 prefix |",
  "| --- | --- | --- | --- | --- | --- | --- |",
  rows,
  "",
  `esbuild records ${external.length ? external.map(code).join(", ") + " as external imports" : "zero external imports"}.`,
  "",
].join("\n") + "\n";

const userSections = (collection, kind) => [...collection].sort(([a], [b]) => a.localeCompare(b))
  .map(([, { body, origins }], index) => section(`npm ${kind} ${index + 1}`,
    [...origins].sort().map(origin => `- ${origin}`).join("\n") + "\n" + verbatim(body)));
const userText = [
  "# Third-party notices for Fusion",
  "",
  "Fusion includes third-party components. Their licenses and notices are reproduced below.",
  "",
  "## Included components",
  "",
  ...(shipsZipDirectory ? [zipDirectoryCredit] : []),
  `- **SwiftTerm ${swiftPin.tag}**, MIT.`,
  `- **Node.js ${nodeVersion}**, MIT with bundled third-party terms.`,
  `- **Go ${goVersion}** and **golang.org/x/sys ${xsysVersion}**, BSD-3-Clause. The included Go license and patents also cover the Go-standard-library vendored **golang.org/x/net/dns/dnsmessage** (\`${vendoredGoDNS}\`).`,
  "- **Inferno memory move and SunPro logarithm**, from the Go 1.27.4 runtime and standard library. Their source notices are reproduced below.",
  ...nativeNoticeComponents,
  "- **Fusion application, helpers, icons and artwork** are covered by Fusion’s source-available license, Apache-2.0 with Commons Clause v1.0. The full text is included in the bundled Fusion license.",
  ...npmRecords.map(p => {
    const scope = p.name === "@mastra/core" ? " (community components only)" : "";
    return `- **${p.name} ${p.version}${scope}**, ${p.license}. ${p.attribution}.`;
  }),
  "",
  "## Full license and notice texts",
  section("SwiftTerm", verbatim(text(swiftLicense))),
  section("Node.js and its bundled components", verbatim(text(nodeLicense))),
  section("Go runtime", verbatim(text(goLicense))),
  section("Go patents", verbatim(text(join(resources, "RemoteHelper/go-PATENTS")))),
  section("golang.org/x/sys", verbatim(text(xsysLicense))),
  section("golang.org/x/sys patents", verbatim(text(join(resources, "RemoteHelper/x-sys-PATENTS")))),
  ...goSourceNotices,
  ...nativeSourceNotices,
  ...userSections(licenseTexts, "license"),
  ...userSections(noticeTexts, "notice"),
].join("\n") + "\n";

if (check || verify) {
  if (verify) writeFileSync(evidenceOutput, evidenceText);
  if (!existsSync(output) || text(output) !== userText) throw new Error(`Notice file is stale: ${output}`);
  if (check && (!existsSync(evidenceOutput) || text(evidenceOutput) !== evidenceText)) throw new Error(`Release evidence is stale: ${evidenceOutput}`);
  const shippedNotice = join(resources, "THIRD-PARTY-NOTICES.md");
  if (!existsSync(shippedNotice) || text(shippedNotice) !== userText) {
    throw new Error("Bundled third-party notice differs from the generated text");
  }
} else { writeFileSync(output, userText); writeFileSync(evidenceOutput, evidenceText); }
console.log(`${npmRecords.length} bundled npm package paths; ${auditedPayload.length} audited payload files; ${blockers.length} blockers; ${output}; ${evidenceOutput}`);
if (blockers.length) process.exitCode = 2;
