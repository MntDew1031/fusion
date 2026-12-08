import { build } from "esbuild";
import { resolve } from "node:path";
await build({ entryPoints: ["src/lib/encryption-keyring.ts"], outfile: "dist/rewrap-keyring.cjs", bundle: true, platform: "node", format: "cjs", target: "node22", alias: { "server-only": resolve("terminal-broker/server-only-empty.ts") } });
