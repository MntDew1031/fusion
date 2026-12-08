import { NextResponse } from "next/server";
import { workosConfigured } from "@/lib/workos";
import { configuredMaximumAgentAccess } from "@/lib/agent-access";
import { publicExposureStatus } from "@/lib/public-exposure";
import { browserRuntimeStatus } from "@/lib/browser-mcp-runtime";

export const runtime = "nodejs";

export function GET() {
  return NextResponse.json(
    {
      gateway: {
        enabled: Boolean(process.env.FUSION_GATEWAY_URL),
        url: process.env.FUSION_GATEWAY_URL ?? null,
        implementation: "Envoy Gateway / Kubernetes Gateway API",
      },
      identity: {
        enabled: workosConfigured(),
        provider: "WorkOS AuthKit",
      },
      release: {
        version: process.env.FUSION_RELEASE_VERSION ?? "development",
        sourceCommit: process.env.FUSION_SOURCE_COMMIT ?? "unknown",
      },
      publicExposure: publicExposureStatus(),
      agentPolicy: {
        maximumAccess: configuredMaximumAgentAccess(),
      },
      browserRuntime: browserRuntimeStatus(),
    },
    { headers: { "Cache-Control": "no-store" } },
  );
}
