import { cp, mkdir } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { fixtureModel, installLocalTestNetworkGuard, startModelStatusFixture } from "./local-test-network.mjs";

const projectRoot = path.resolve(fileURLToPath(new URL("..", import.meta.url)));
const standaloneRoot = path.join(projectRoot, ".next", "standalone");
const standaloneNextRoot = path.join(standaloneRoot, ".next");

await mkdir(standaloneNextRoot, { recursive: true });
await cp(path.join(projectRoot, ".next", "static"), path.join(standaloneNextRoot, "static"), { recursive: true });
await cp(path.join(projectRoot, "public"), path.join(standaloneRoot, "public"), { recursive: true });

const streamChat = process.env.FUSION_TEST_STREAM_CHAT === "1";
const catalog = process.env.FUSION_TEST_MODEL_CATALOG === "1";
const modelFixture = await startModelStatusFixture(undefined, streamChat || catalog, catalog);
process.env.HOSTNAME = "127.0.0.1";
process.env.AI_BASE_URL = `http://127.0.0.1:${modelFixture.port}/v1`;
process.env.AI_PROVIDER_KIND = streamChat || catalog ? "litellm" : "openai";
process.env.AI_PROVIDER_ID = process.env.AI_PROVIDER_KIND;
process.env.AI_MODEL = fixtureModel;
process.env.AI_API_KEY = "fixture-only";
process.env.NEXT_TELEMETRY_DISABLED = "1";
const fixturePorts = [modelFixture.port, process.env.PORT ?? 3000];
if (process.env.FUSION_TEST_WORKOS_PORT) fixturePorts.push(process.env.FUSION_TEST_WORKOS_PORT);
installLocalTestNetworkGuard(fixturePorts);

await import(pathToFileURL(path.join(standaloneRoot, "server.js")).href);
