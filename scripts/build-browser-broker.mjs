import { build } from "esbuild";
import { resolve } from "node:path";

for (const [entry, outfile] of [
  ["browser-broker/server.ts", "dist/browser-broker.cjs"],
  ["browser-broker/destination-proxy-main.ts", "dist/browser-proxy.cjs"],
]) await build({
  entryPoints: [entry],
  outfile,
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "node22",
  sourcemap: false,
  alias: { "server-only": resolve("browser-broker/server-only-empty.ts") },
});
