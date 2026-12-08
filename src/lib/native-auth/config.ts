import path from "node:path";
import { canonicalIssuer } from "./http";
import { NativeAuthError } from "./errors";
export function nativeConfiguration(environment: Record<string, string | undefined> = process.env) {
  const issuer = canonicalIssuer(environment.FUSION_PUBLIC_URL);
  if (!environment.WORKOS_CLIENT_ID || !environment.WORKOS_API_KEY || (environment.WORKOS_COOKIE_PASSWORD?.length ?? 0) < 32 || environment.NEXT_PUBLIC_WORKOS_REDIRECT_URI !== `${issuer}/callback`) throw new NativeAuthError("backend_unavailable");
  if (environment.WORKOS_API_HTTPS && environment.WORKOS_API_HTTPS !== "true") throw new NativeAuthError("backend_unavailable");
  if (environment.WORKOS_API_PORT && (!/^\d+$/.test(environment.WORKOS_API_PORT) || Number(environment.WORKOS_API_PORT) < 1 || Number(environment.WORKOS_API_PORT) > 65535)) throw new NativeAuthError("backend_unavailable");
  const root = path.resolve(/* turbopackIgnore: true */ environment.FUSION_NATIVE_AUTH_DATA_ROOT ?? (environment.NODE_ENV === "production" ? "/data/native-auth" : path.join(process.cwd(), ".fusion-data/native-auth")));
  return { issuer, root };
}
