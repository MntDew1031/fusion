import { z } from "zod";
import { readBoundedBody, safetyErrorResponse } from "@/lib/http-safety";
import { providerKindSchema, normalizeCompatibleBaseUrl } from "@/lib/provider-config";
import {
  contextOverrideKeySchema,
  contextOverrideValueSchema,
  readProviderContextOverrides,
  writeProviderContextOverride,
} from "@/lib/provider-context-overrides";
import { providerModelOverrideKey } from "@/lib/provider-model";
import { assertProviderAllowed, ProviderAccessError } from "@/lib/provider-security";
import { getServerResourceId } from "@/lib/server-identity";

const changeSchema = z.object({
  mode: z.enum(["server", ...providerKindSchema.options]),
  baseUrl: z.string().max(500),
  modelId: z.string().trim().min(1).max(200),
  contextWindowTokens: contextOverrideValueSchema.nullable(),
}).strict();

function json(body: unknown, status = 200) {
  return Response.json(body, { status, headers: { "Cache-Control": "private, no-store" } });
}

export async function GET() {
  const ownerId = await getServerResourceId();
  try {
    return json({ overrides: await readProviderContextOverrides(ownerId) });
  } catch {
    return json({ error: "Context size overrides could not be read." }, 500);
  }
}

export async function PATCH(request: Request) {
  const ownerId = await getServerResourceId();
  let change: z.infer<typeof changeSchema>;
  let key: string;
  try {
    if (!/^application\/json(?:\s*;|$)/i.test(request.headers.get("content-type") ?? "")) {
      return json({ error: "Content-Type must be application/json." }, 415);
    }
    const bytes = await readBoundedBody(request, 4_096);
    change = changeSchema.parse(JSON.parse(new TextDecoder().decode(bytes)));
    if (change.mode !== "server") {
      const url = new URL(normalizeCompatibleBaseUrl(change.baseUrl));
      if (!["http:", "https:"].includes(url.protocol) || url.href.includes("?") || url.href.includes("#")) {
        return json({ error: "Use an HTTP or HTTPS provider URL without a query or fragment." }, 400);
      }
      assertProviderAllowed({ kind: change.mode, providerId: change.mode, modelId: change.modelId, baseUrl: url.href });
    }
    key = contextOverrideKeySchema.parse(providerModelOverrideKey(change));
  } catch (error) {
    return safetyErrorResponse(error)
      ?? json({ error: "Invalid provider context override." }, error instanceof ProviderAccessError ? 403 : 400);
  }
  try {
    const overrides = await writeProviderContextOverride(ownerId, key, change.contextWindowTokens);
    return json({ overrides });
  } catch (error) {
    return json({ error: "Context size override could not be saved." }, error instanceof RangeError ? 409 : 500);
  }
}
