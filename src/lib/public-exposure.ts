import { z } from "zod";
import { readFusionAccessAllowlist } from "@/lib/access-allowlist";

export const publicExposureModeSchema = z.enum(["off", "staged", "enabled"]);
export type PublicExposureMode = z.infer<typeof publicExposureModeSchema>;

function configuredMode(): PublicExposureMode {
  const parsed = publicExposureModeSchema.safeParse(process.env.FUSION_PUBLIC_MODE);
  return parsed.success ? parsed.data : "off";
}

function configuredUrl() {
  const value = process.env.FUSION_PUBLIC_URL?.trim();
  if (!value) return null;
  try {
    const url = new URL(value);
    return url.pathname === "/" && !url.search && !url.hash ? url : null;
  } catch {
    return null;
  }
}

export type PublicExposureStatus = {
  mode: PublicExposureMode;
  ready: boolean;
  publicUrl: string | null;
  checks: {
    https: boolean;
    workos: boolean;
    callbackMatches: boolean;
    localOwnerDisabled: boolean;
    subscriptionLocalOwnerDisabled: boolean;
    accessAllowlist: boolean;
  };
  blockers: string[];
};

export function publicExposureStatus(): PublicExposureStatus {
  const mode = configuredMode();
  const publicUrl = configuredUrl();
  const redirect = process.env.NEXT_PUBLIC_WORKOS_REDIRECT_URI?.trim();
  const accessAllowlist = readFusionAccessAllowlist();
  const checks = {
    https: publicUrl?.protocol === "https:",
    workos: Boolean(
      process.env.WORKOS_CLIENT_ID &&
      process.env.WORKOS_API_KEY &&
      process.env.WORKOS_COOKIE_PASSWORD &&
      redirect,
    ),
    callbackMatches: Boolean(publicUrl && redirect === new URL("/callback", publicUrl).toString()),
    localOwnerDisabled: !/^(1|true|yes|on)$/i.test(process.env.FUSION_ALLOW_LOCAL_OWNER_MUTATIONS ?? ""),
    subscriptionLocalOwnerDisabled: !/^(1|true|yes|on)$/i.test(process.env.FUSION_SUBSCRIPTION_ALLOW_LOCAL_OWNER ?? ""),
    accessAllowlist: accessAllowlist.configured,
  };
  const blockers = [
    !checks.https && "FUSION_PUBLIC_URL must be a canonical HTTPS origin.",
    !checks.workos && "WorkOS must be fully configured.",
    !checks.callbackMatches && "NEXT_PUBLIC_WORKOS_REDIRECT_URI must equal the public origin plus /callback.",
    !checks.localOwnerDisabled && "Local-owner workspace mutations must be disabled.",
    !checks.subscriptionLocalOwnerDisabled && "Local-owner subscription access must be disabled.",
    !checks.accessAllowlist && "At least one Fusion access allowlist identity must be configured.",
  ].filter((value): value is string => Boolean(value));

  return {
    mode,
    ready: mode === "enabled" && blockers.length === 0,
    publicUrl: publicUrl?.origin ?? null,
    checks,
    blockers,
  };
}

export function assertPublicRequest(request: Request) {
  const status = publicExposureStatus();
  if (status.mode !== "enabled") return;
  if (!status.ready || !status.publicUrl) {
    throw new Error(`Public exposure is enabled but not ready: ${status.blockers.join(" ")}`);
  }

  const expected = new URL(status.publicUrl);
  const forwardedHost = request.headers.get("x-forwarded-host")?.split(",")[0]?.trim();
  const requestHost = forwardedHost || request.headers.get("host")?.trim();
  const forwardedProtocol = request.headers.get("x-forwarded-proto")?.split(",")[0]?.trim();
  const cloudflareRay = request.headers.get("cf-ray")?.trim();
  const cloudflareVisitor = request.headers.get("cf-visitor")?.trim();
  let cloudflareHttps = false;
  if (cloudflareRay && cloudflareVisitor) {
    try {
      const visitor = JSON.parse(cloudflareVisitor) as { scheme?: unknown };
      cloudflareHttps = visitor.scheme === "https";
    } catch {
      cloudflareHttps = false;
    }
  }
  if (requestHost !== expected.host || (forwardedProtocol !== "https" && !cloudflareHttps)) {
    throw new Error("Public requests must arrive through the configured HTTPS origin.");
  }
}
