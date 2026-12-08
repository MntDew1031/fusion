import { build } from "esbuild";
import { resolve } from "node:path";

await build({
  entryPoints: ["terminal-broker/server.ts"],
  outfile: "dist/terminal-broker.cjs",
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "node22",
  sourcemap: false,
  alias: { "server-only": resolve("terminal-broker/server-only-empty.ts") },
  external: ["node-pty", "ssh2"],
});
