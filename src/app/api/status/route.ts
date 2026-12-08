import { NextResponse } from "next/server";
import { enforceSameOrigin, readBoundedBody, safetyErrorResponse } from "@/lib/http-safety";
import { getProviderModelCatalog } from "@/lib/provider-model-catalog";
import { providerConfigSchema, providerDisplayName, type ProviderConfig } from "@/lib/provider-config";
import { ProviderAccessError } from "@/lib/provider-security";
import { getServerResourceId } from "@/lib/server-identity";
import { environmentProviderConfig } from "@/mastra/model";

export const runtime = "nodejs";

function json(body: unknown, status = 200) {
  return NextResponse.json(body, { status, headers: { "Cache-Control": "private, no-store" } });
}

async function inspectProvider(config: ProviderConfig, force: boolean, deployment = false) {
  const ownerId = await getServerResourceId();
  try {
    const result = await getProviderModelCatalog(ownerId, config, { force });
    const models = result.catalog.map(({ id }) => id);
    const modelAvailable = result.online && (models.length === 0 || models.includes(config.modelId));
    const apiKey = config.apiKey?.trim();
    const visible = (value: string) => apiKey && value.includes(apiKey) ? "" : value;
    return json({
      ...result,
      models,
      model: visible(providerDisplayName(config)),
      selectedModelId: visible(config.modelId),
      modelAvailable,
      provider: config.kind,
      ...(deployment ? { deploymentModelId: visible(environmentProviderConfig.modelId) } : {}),
      reason: result.reason ?? (result.online && !modelAvailable ? "model" : undefined),
      message: result.message ?? (result.online && !modelAvailable
        ? "Endpoint connected, but the configured model was not listed."
        : undefined),
    });
  } catch (error) {
    if (error instanceof ProviderAccessError) return json({ error: error.message }, 403);
    return json({ error: "The provider catalog could not be loaded." }, 500);
  }
}

export async function GET(request: Request) {
  const params = new URL(request.url).searchParams;
  const modelId = params.get("modelId")?.trim();
  if (modelId && modelId.length > 200) return json({ error: "Model ID is too long." }, 400);
  const force = params.get("refresh") === "1";
  try {
    if (force) enforceSameOrigin(request);
  } catch (error) {
    return safetyErrorResponse(error) ?? json({ error: "Invalid request." }, 400);
  }
  return inspectProvider(modelId ? { ...environmentProviderConfig, modelId } : environmentProviderConfig, force, true);
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    enforceSameOrigin(request);
    const mediaType = request.headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase();
    if (mediaType !== "application/json") return json({ error: "Content-Type must be application/json." }, 415);
    body = JSON.parse(new TextDecoder().decode(await readBoundedBody(request, 20_000))) as unknown;
  } catch (error) {
    return safetyErrorResponse(error) ?? json({ error: "Invalid request." }, 400);
  }
  const parsed = providerConfigSchema.safeParse(body);
  if (!parsed.success) return json({ error: "Invalid provider configuration." }, 400);
  return inspectProvider(parsed.data, new URL(request.url).searchParams.get("refresh") === "1");
}
