import { isIP } from "node:net";
import type { NativeNamedModelAdapter, NativeProviderKind } from "./native-provider-config";

const HOSTED_MODEL_ENDPOINTS = {
  openai: "https://api.openai.com/v1",
  openrouter: "https://openrouter.ai/api/v1",
  anthropic: "https://api.anthropic.com/v1",
} as const;

export function validateNativeModelBaseUrl(input: string, kind: NativeProviderKind, route?: string,
  namedAdapter?: NativeNamedModelAdapter) {
  if (namedAdapter) return validateModelBaseUrl(input, route === "tailscale" ? "tailscale" : "local", route === undefined);
  if (kind === "openai" || kind === "openrouter" || kind === "anthropic") {
    if (input !== HOSTED_MODEL_ENDPOINTS[kind] || route !== undefined) {
      throw new Error("Hosted model endpoint or network route is invalid.");
    }
    return input;
  }
  return validatePrivateModelBaseUrl(input, route === "tailscale" ? "tailscale" : "local");
}

function isPrivateIPv4(hostname: string) {
  const octets = hostname.split(".").map(Number);
  if (octets.length !== 4 || octets.some((octet) => !Number.isInteger(octet) || octet < 0 || octet > 255)) {
    return false;
  }
  const [first, second] = octets;
  return first === 10
    || first === 127
    || (first === 100 && second >= 64 && second <= 127)
    || (first === 169 && second === 254)
    || (first === 172 && second >= 16 && second <= 31)
    || (first === 192 && second === 168);
}

function isPrivateIPv6(hostname: string) {
  const normalized = hostname.toLowerCase();
  const firstHextet = Number.parseInt(normalized.split(":")[0] || "0", 16);
  return normalized === "::1"
    || (firstHextet & 0xfe00) === 0xfc00
    || (firstHextet & 0xffc0) === 0xfe80;
}

export function validatePrivateModelBaseUrl(input: string, names?: "local" | "tailscale") {
  return validateModelBaseUrl(input, names, false);
}

export function isPrivateNativeModelEndpoint(input: string): boolean {
  try { validatePrivateModelBaseUrl(input, "local"); return true; }
  catch { return false; }
}

function validateModelBaseUrl(input: string, names: "local" | "tailscale" | undefined, allowPublicHTTPS: boolean) {
  if (input.length > 500 || /[\p{Cc}\p{Cf}\\?#]/u.test(input)) {
    throw new Error("Model endpoint contains invalid characters.");
  }
  const trimmed = input.trim();
  // Inspect the original path before URL parsing can silently remove dot segments.
  const rawPath = trimmed.match(/^https?:\/\/[^/?#]+([^?#]*)/i)?.[1];
  if (rawPath === undefined || /%|\/\/|(?:^|\/)\.{1,2}(?:\/|$)/.test(rawPath)
    || !/^[/A-Za-z0-9._~-]*$/.test(rawPath)) {
    throw new Error("Model endpoint path is invalid.");
  }
  let url: URL;
  try {
    url = new URL(trimmed);
  } catch {
    throw new Error("Model endpoint must be a valid URL.");
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    throw new Error("Model endpoint must use HTTP or HTTPS.");
  }
  if (url.username || url.password || url.search || url.hash) {
    throw new Error("Model endpoint cannot contain credentials, a query, or a fragment.");
  }
  const authority = trimmed.match(/^https?:\/\/([^/?#]+)/i)?.[1] ?? "";
  const hostname = authority.match(/^(\[[^\]]+\]|[^:]+)(?::[0-9]+)?$/)?.[1]
    ?.replace(/^\[|\]$/g, "").toLowerCase() ?? "";
  const addressKind = isIP(hostname);
  const loopbackHostname = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*localhost$/.test(hostname)
    && hostname.length <= 253;
  const privateAddress = addressKind === 4
    ? isPrivateIPv4(hostname)
    : addressKind === 6 && isPrivateIPv6(url.hostname.replace(/^\[|\]$/g, ""));
  const allowedName = names !== undefined && hostname.endsWith(names === "local" ? ".local" : ".ts.net")
    && hostname.length <= 253 && hostname.split(".").every(label =>
      /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label));
  const stableDNS = hostname === url.hostname && hostname.length <= 253 && hostname.split(".").length > 1 &&
    hostname.split(".").every(label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label));
  const publicHTTPS = allowPublicHTTPS && url.protocol === "https:" && !hostname.endsWith(".local") &&
    !hostname.endsWith(".ts.net") && (addressKind !== 0 || stableDNS);
  if (!loopbackHostname && !privateAddress && !allowedName && !publicHTTPS) {
    throw new Error(allowPublicHTTPS ? "Model endpoint must use approved HTTPS or a private address."
      : "Model endpoint must be localhost or a numeric private address.");
  }
  const path = url.pathname.replace(/\/+$/, "");
  url.pathname = path.endsWith("/v1") ? path : `${path}/v1`;
  return url.toString();
}
