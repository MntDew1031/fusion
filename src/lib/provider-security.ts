import type { ProviderConfig } from "@/lib/provider-config";

export class ProviderAccessError extends Error {}

const hostedProviders = new Set(["api.openai.com", "openrouter.ai"]);

function configuredHosts() {
  const hosts = new Set<string>();
  const values = [
    process.env.AI_BASE_URL,
    process.env.OLLAMA_BASE_URL,
    !process.env.AI_BASE_URL && !process.env.OLLAMA_BASE_URL
      ? "http://127.0.0.1:11434"
      : undefined,
    ...(process.env.FUSION_PROVIDER_HOST_ALLOWLIST ?? "")
      .split(",")
      .map((entry) => entry.trim())
      .filter(Boolean),
  ].filter((value): value is string => Boolean(value));

  for (const value of values) {
    try {
      const url = value.includes("://") ? new URL(value) : undefined;
      if (url) {
        hosts.add(url.host.toLowerCase());
      } else {
        hosts.add(value.toLowerCase());
      }
    } catch {
      // Invalid operator entries are ignored instead of widening access.
    }
  }

  return hosts;
}

export function assertProviderAllowed(config: ProviderConfig) {
  const url = new URL(config.baseUrl);
  const hostname = url.hostname.toLowerCase();
  const host = url.host.toLowerCase();

  if (url.username || url.password) {
    throw new ProviderAccessError("Provider URLs cannot contain embedded credentials.");
  }

  if (hostedProviders.has(hostname) && url.protocol !== "https:") {
    throw new ProviderAccessError("Hosted model providers must use HTTPS.");
  }

  const allowed = configuredHosts();
  if (!hostedProviders.has(hostname) && !allowed.has(host) && !allowed.has(hostname)) {
    throw new ProviderAccessError(
      "This provider host is not allowed by the Fusion operator. Add it to FUSION_PROVIDER_HOST_ALLOWLIST.",
    );
  }
}
