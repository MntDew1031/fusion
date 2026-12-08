import type { StatusPayload } from "@/hooks/use-deployment-status-controller";
import type { ProviderPreference } from "@/lib/provider-config";
import { formatContextSize, providerModelOverrideKey, resolveModelContext, type ProviderModel } from "@/lib/provider-model";

export function modelContextLabel(model: ProviderModel | undefined, override: number | undefined) {
  const context = resolveModelContext(model, override);
  if (context.source === "unknown") return "Unknown size";
  const size = formatContextSize(context.contextWindowTokens);
  return context.source === "override" ? `${size} · Set by you` : size;
}

export function providerModelOptions(status: Pick<StatusPayload, "catalog" | "models"> | null, preference: ProviderPreference) {
  if (preference.mode === "codex-subscription" || preference.mode === "claude-subscription") return status?.models ?? [];
  const overrideFor = (modelId: string) => preference.contextWindowOverrides?.[providerModelOverrideKey(preference, modelId)];
  return status?.catalog?.map((model) => ({ id: model.id, label: model.name, detail: modelContextLabel(model, overrideFor(model.id)) }))
    ?? status?.models?.map((id) => ({ id, detail: modelContextLabel(undefined, overrideFor(id)) }))
    ?? [];
}

export function sameProviderConnection(left: ProviderPreference, right: ProviderPreference) {
  return left.mode === right.mode && (left.mode === "server" || (
    left.baseUrl === right.baseUrl && left.providerId === right.providerId && left.apiKey === right.apiKey
  ));
}

export function modelStatusReason(status: StatusPayload | null): string {
  switch (status?.reason) {
    case "busy":
      return "Model discovery is busy. Try again in a moment.";
    case "authentication":
      return "The model provider rejected the web server’s credentials.";
    case "network":
      return "The web server could not reach the model provider.";
    case "model":
      return "The web provider did not list this model.";
    case "provider": {
      const code = status.statusCode;
      if (typeof code === "number" && Number.isInteger(code) && code >= 100 && code <= 599) {
        return `The model provider returned HTTP ${code}.`;
      }
      return "The model provider returned an error.";
    }
    default:
      return "The web server has no confirmed availability for this model.";
  }
}
