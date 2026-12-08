import "server-only";

import { createHash } from "node:crypto";
import { readFile, realpath } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { MANAGED_PREVIEW_UNAVAILABLE } from "@/lib/preview-security";
import { safeWorkspaceRoot } from "@/lib/workspace-root";
import { fusionWorkspaceRoot, hasHostedWorkspaceStore, serverWorkspaceEnabled } from "@/mastra/workspace";

const previewScriptSchema = z.string().trim().min(1).max(80).regex(/^[A-Za-z0-9:_-]+$/);
const packageManagerSchema = z.enum(["npm", "pnpm", "yarn", "bun"]);
export type PreviewSummary = {
  id: string;
  workspaceKey: string;
  script: string;
  packageManager: z.infer<typeof packageManagerSchema>;
  port: number;
  status: "starting" | "running" | "stopped" | "failed";
  createdAt: string;
  updatedAt: string;
  exitCode: number | null;
  logs: string;
  proxyPath: string;
};

export type DevContainerTarget = {
  configured: boolean;
  configurationPath: string | null;
  name: string | null;
  image: string | null;
  build: { dockerfile: string; context: string } | null;
  workspaceFolder: string | null;
  forwardPorts: number[];
  postCreateCommand: string | null;
  blockedFeatures: string[];
  execution: "operator-runtime-required";
};

export function packagePreviewCommand(managerInput: string, scriptInput: string) {
  const manager = packageManagerSchema.parse(managerInput);
  const script = previewScriptSchema.parse(scriptInput);
  const command = packageCommand(manager, script);
  return { ...command, packageManager: manager, script };
}

export type PreviewSession = PreviewSummary & { ownerKey: string; remoteId: string };
const sessions = new Map<string, PreviewSession>();

function ownerKey(ownerId: string) {
  return createHash("sha256").update(ownerId).digest("hex");
}

async function workspacePath(workspaceRoot: string) {
  if (!serverWorkspaceEnabled() || hasHostedWorkspaceStore()) throw new Error("Preview discovery is unavailable for this workspace.");
  const base = await realpath(fusionWorkspaceRoot);
  const selected = await realpath(path.resolve(base, safeWorkspaceRoot(workspaceRoot)));
  if (selected !== base && !selected.startsWith(`${base}${path.sep}`)) throw new Error("The preview workspace escaped the configured root.");
  return selected;
}

function packageCommand(manager: z.infer<typeof packageManagerSchema>, script: string) {
  if (manager === "yarn") return { executable: "yarn", args: ["run", script] };
  if (manager === "bun") return { executable: "bun", args: ["run", script] };
  return { executable: manager, args: ["run", script] };
}

function publicSummary(session: PreviewSession): PreviewSummary {
  const { ownerKey: _ownerKey, remoteId: _remoteId, ...summary } = session;
  void _ownerKey; void _remoteId;
  return summary;
}

function previewRuntimeConfig() {
  const rawUrl = process.env.FUSION_PREVIEW_RUNTIME_URL?.trim();
  const token = process.env.FUSION_PREVIEW_RUNTIME_TOKEN?.trim();
  if (!token) throw new Error("FUSION_PREVIEW_RUNTIME_TOKEN is required.");
  if (!rawUrl) throw new Error("Managed previews require the isolated preview runtime.");
  const url = new URL(rawUrl);
  if (!/^https?:$/.test(url.protocol) || url.username || url.password || url.search || url.hash) {
    throw new Error("FUSION_PREVIEW_RUNTIME_URL must be a plain HTTP(S) service URL.");
  }
  return { url, token };
}

export function managedPreviewRuntimeStatus() {
  return { enabled: false, implementation: "isolated-preview-worker", endpoint: null, reason: MANAGED_PREVIEW_UNAVAILABLE } as const;
}

function workerUrl(pathname: string) {
  const { url } = previewRuntimeConfig();
  return new URL(pathname.replace(/^\//, ""), `${url.href.replace(/\/?$/, "/")}`);
}

export function previewWorkerRequest(pathname: string, init: RequestInit = {}) {
  const { token } = previewRuntimeConfig();
  const headers = new Headers(init.headers);
  headers.set("Authorization", `Bearer ${token}`);
  return fetch(workerUrl(pathname), { ...init, headers, cache: "no-store" });
}

export async function discoverPreviewScripts(workspaceRoot = ".") {
  const root = await workspacePath(workspaceRoot);
  let parsed: unknown;
  try { parsed = JSON.parse(await readFile(path.join(root, "package.json"), "utf8")); }
  catch { return { packageManager: "npm" as const, scripts: [] as string[] }; }
  const candidate = z.object({ packageManager: z.string().optional(), scripts: z.record(z.string(), z.string()).default({}) }).parse(parsed);
  const packageManager = candidate.packageManager?.startsWith("pnpm") ? "pnpm" : candidate.packageManager?.startsWith("yarn") ? "yarn" : candidate.packageManager?.startsWith("bun") ? "bun" : "npm";
  const scripts = Object.keys(candidate.scripts).filter((script) => /^(dev|start|preview|serve)(?:[:_-].+)?$/i.test(script)).map((script) => previewScriptSchema.parse(script)).slice(0, 12);
  return { packageManager: packageManagerSchema.parse(packageManager), scripts };
}

function safeContainerRelativePath(value: string, label: string) {
  const normalized = value.trim().replaceAll("\\", "/").replace(/^\.\//, "").replace(/\/+$/, "");
  if (!normalized || normalized.startsWith("/") || normalized.includes("\0") || normalized.split("/").some((part) => !part || part === "." || part === "..")) {
    throw new Error(`${label} must stay inside the workspace.`);
  }
  return normalized;
}

export async function inspectDevContainer(workspaceRoot = "."): Promise<DevContainerTarget> {
  const root = await workspacePath(workspaceRoot);
  const candidates = [".devcontainer/devcontainer.json", ".devcontainer.json"];
  let configurationPath: string | null = null;
  let raw: unknown = null;
  for (const candidate of candidates) {
    const configPath = path.join(/* turbopackIgnore: true */ root, candidate);
    try { raw = JSON.parse(await readFile(/* turbopackIgnore: true */ configPath, "utf8")); configurationPath = candidate; break; }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw new Error(`Fusion could not parse ${candidate} as strict JSON.`); }
  }
  if (!configurationPath) return { configured: false, configurationPath: null, name: null, image: null, build: null, workspaceFolder: null, forwardPorts: [], postCreateCommand: null, blockedFeatures: [], execution: "operator-runtime-required" };
  const parsed = z.object({
    name: z.string().trim().max(120).optional(),
    image: z.string().trim().max(500).optional(),
    build: z.object({ dockerfile: z.string().trim().max(240), context: z.string().trim().max(240).default(".") }).optional(),
    workspaceFolder: z.string().trim().max(240).optional(),
    forwardPorts: z.array(z.union([z.number().int().min(1).max(65535), z.string()])).max(16).default([]),
    postCreateCommand: z.union([z.string(), z.array(z.string()), z.record(z.string(), z.union([z.string(), z.array(z.string())]))]).optional(),
    features: z.record(z.string(), z.unknown()).optional(),
    mounts: z.array(z.union([z.string(), z.object({ source: z.string().optional(), target: z.string().optional(), type: z.string().optional() })])).optional(),
    runArgs: z.array(z.string()).optional(),
    privileged: z.boolean().optional(),
    capAdd: z.array(z.string()).optional(),
    securityOpt: z.array(z.string()).optional(),
    hostRequirements: z.unknown().optional(),
  }).parse(raw);
  if (Boolean(parsed.image) === Boolean(parsed.build)) throw new Error("Dev Container configuration must choose exactly one image or build target.");
  const build = parsed.build ? { dockerfile: safeContainerRelativePath(parsed.build.dockerfile, "Dev Container Dockerfile"), context: parsed.build.context === "." ? "." : safeContainerRelativePath(parsed.build.context, "Dev Container build context") } : null;
  const ports = parsed.forwardPorts.flatMap((entry) => {
    if (typeof entry === "number") return [entry];
    const port = Number(entry.match(/(?::|^)(\d{1,5})$/)?.[1] ?? "");
    return Number.isInteger(port) && port >= 1 && port <= 65535 ? [port] : [];
  });
  const blockedFeatures = [
    parsed.features && "features",
    parsed.mounts && "mounts",
    parsed.runArgs && "runArgs",
    parsed.privileged && "privileged",
    parsed.capAdd && "capAdd",
    parsed.securityOpt && "securityOpt",
    parsed.hostRequirements && "hostRequirements",
  ].filter((value): value is string => Boolean(value));
  const postCreateCommand = typeof parsed.postCreateCommand === "string" ? parsed.postCreateCommand.slice(0, 500) : parsed.postCreateCommand ? JSON.stringify(parsed.postCreateCommand).slice(0, 500) : null;
  return { configured: true, configurationPath, name: parsed.name ?? null, image: parsed.image ?? null, build, workspaceFolder: parsed.workspaceFolder ?? null, forwardPorts: [...new Set(ports)], postCreateCommand, blockedFeatures, execution: "operator-runtime-required" };
}

export async function listPreviews(ownerId: string, workspaceKey: string) {
  const owned = [...sessions.values()].filter((session) => session.ownerKey === ownerKey(ownerId) && session.workspaceKey === workspaceKey);
  await Promise.all(owned.map(async (session) => {
    try {
      const response = await previewWorkerRequest(`v1/sessions/${session.remoteId}`);
      if (!response.ok) return;
      const payload = await response.json() as PreviewSummary;
      Object.assign(session, payload, { proxyPath: `/api/previews/${session.id}/proxy/` });
    } catch { /* Preserve the last known state while the worker recovers. */ }
  }));
  return owned.map(publicSummary).sort((a, b) => b.createdAt.localeCompare(a.createdAt));
}

export function getPreview(ownerId: string, id: string) {
  const session = sessions.get(z.string().uuid().parse(id));
  if (!session || session.ownerKey !== ownerKey(ownerId)) throw new Error("Preview not found.");
  return session;
}

export async function stopPreview(ownerId: string, id: string) {
  const session = getPreview(ownerId, id);
  const response = await previewWorkerRequest(`v1/sessions/${session.remoteId}`, { method: "DELETE" });
  const payload = await response.json() as PreviewSummary & { error?: string };
  if (!response.ok) throw new Error(payload.error ?? "The isolated preview could not be stopped.");
  Object.assign(session, payload, { proxyPath: `/api/previews/${session.id}/proxy/` });
  return publicSummary(session);
}
