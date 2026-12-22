import { build } from "esbuild";
import { resolve, sep } from "node:path";
import { realpathSync } from "node:fs";
import { writeFile } from "node:fs/promises";

const args = process.argv.slice(2);
if (args.length && (args.length !== 2 || args[0] !== "--qa-offline-output")) {
  throw new Error("Expected --qa-offline-output <new helper path> or no arguments");
}
const qaOutput = args[1];
const result = await build({
  entryPoints: ["apps/macos/Runtime/cli.ts"],
  outfile: "apps/macos/Runtime/dist/fusion-native-runtime.cjs",
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "node22",
  sourcemap: false,
  // Keep esbuild's module labels relative to the checkout when node_modules
  // is a symlink to a shared dependency directory.
  preserveSymlinks: true,
  metafile: true,
  alias: { "server-only": resolve("terminal-broker/server-only-empty.ts") },
  ...(qaOutput ? {
    write: false,
    metafile: true,
    plugins: [{
      name: "offline-qa-generator",
      setup(builder) {
        builder.onResolve({ filter: /^\.\/mastra-engine$/ }, ({ importer }) => {
          if (importer !== resolve("apps/macos/Runtime/cli.ts")) throw new Error("Unexpected QA engine importer");
          return { path: resolve("apps/macos/Runtime/qa-offline-engine.ts") };
        });
      },
    }],
  } : {}),
});
if (!qaOutput) {
  await writeFile(
    "apps/macos/Runtime/dist/fusion-native-runtime.meta.json",
    `${JSON.stringify(result.metafile, null, 2)}\n`,
  );
}
if (qaOutput) {
  const inputs = Object.keys(result.metafile.inputs);
  const zodRoot = realpathSync(resolve("node_modules/zod")) + sep;
  if (!inputs.includes("apps/macos/Runtime/qa-offline-engine.ts") ||
      inputs.some(path => path.includes("mastra-engine") ||
        (path.includes("node_modules/") && !realpathSync(resolve(path)).startsWith(zodRoot)))) {
    throw new Error("Offline QA helper must contain only the reviewed protocol and fixture source");
  }
  if (result.outputFiles.length !== 1) throw new Error("Unexpected offline QA output inventory");
  await writeFile(qaOutput, result.outputFiles[0].contents, { flag: "wx", mode: 0o600 });
}
