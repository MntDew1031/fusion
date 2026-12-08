import { isIP } from "node:net";

const blockedHostnameSuffixes = [".internal", ".lan", ".local", ".localhost", ".home"];

function normalizeHostname(hostname: string) {
  return hostname.trim().toLowerCase().replace(/^\[|\]$/g, "").replace(/\.$/, "");
}

function configuredPrivateHostAllowlist() {
  return new Set(
    (process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST ?? "")
      .split(",")
      .map((entry) => entry.trim().toLowerCase().replace(/\.$/, ""))
      .filter(Boolean),
  );
}

function allowlisted(url: URL, allowlist = configuredPrivateHostAllowlist()) {
  const hostname = normalizeHostname(url.hostname);
  return allowlist.has(hostname) || allowlist.has(url.host.toLowerCase());
}

function parseIpv4(hostname: string) {
  if (isIP(hostname) !== 4) return null;
  const octets = hostname.split(".").map((part) => Number.parseInt(part, 10));
  return octets.length === 4 ? octets : null;
}

function blockedIpv4(hostname: string) {
  const octets = parseIpv4(hostname);
  if (!octets) return false;
  const [a, b] = octets;
  return (
    a === 0 ||
    a === 10 ||
    a === 127 ||
    (a === 100 && b >= 64 && b <= 127) ||
    (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 0) ||
    (a === 192 && b === 168) ||
    (a === 198 && (b === 18 || b === 19)) ||
    (a === 198 && b === 51) ||
    (a === 203 && b === 0) ||
    a >= 224
  );
}

function blockedIpv6(hostname: string) {
  if (isIP(hostname) !== 6) return false;
  const normalized = hostname.toLowerCase();
  if (normalized === "::" || normalized === "::1") return true;
  if (normalized.startsWith("fc") || normalized.startsWith("fd")) return true;
  if (/^fe[89ab]/.test(normalized) || normalized.startsWith("ff")) return true;
  if (normalized.startsWith("2001:db8:")) return true;
  if (normalized.startsWith("::ffff:")) return blockedIpv4(normalized.slice("::ffff:".length));
  return false;
}

export function browserDestinationBlockReason(url: URL) {
  if (!/^https?:$/.test(url.protocol)) return "only HTTP(S) destinations are allowed";
  if (url.username || url.password) return "embedded credentials are not allowed";
  if (allowlisted(url)) return null;

  const hostname = normalizeHostname(url.hostname);
  if (!hostname) return "the destination host is missing";
  if (hostname === "localhost" || blockedHostnameSuffixes.some((suffix) => hostname.endsWith(suffix))) {
    return "local and private hostnames are blocked";
  }
  if (blockedIpv4(hostname) || blockedIpv6(hostname)) return "private and reserved network addresses are blocked";
  if (hostname === "169.254.169.254" || hostname === "metadata.google.internal") {
    return "cloud metadata endpoints are blocked";
  }
  return null;
}

export function assertBrowserDestinationAllowed(destination: string | URL) {
  const url = destination instanceof URL ? destination : new URL(destination);
  const reason = browserDestinationBlockReason(url);
  if (reason) throw new Error(`Fusion blocked that browser destination because ${reason}.`);
  return url;
}

export function assertBrowserToolNetworkInput(toolName: string, input: Record<string, unknown>) {
  if (toolName !== "browser_navigate" && toolName !== "browser_tabs") return;
  if (typeof input.url !== "string" || !input.url.trim()) return;
  assertBrowserDestinationAllowed(input.url);
}
