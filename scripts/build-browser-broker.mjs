import { build } from "esbuild";
import { resolve } from "node:path";

await build({
  entryPoints: ["browser-broker/server.ts"],
  outfile: "dist/browser-broker.cjs",
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "node22",
  sourcemap: false,
  alias: { "server-only": resolve("browser-broker/server-only-empty.ts") },
});
