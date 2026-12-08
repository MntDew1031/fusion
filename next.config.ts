import type { NextConfig } from "next";
import { NATIVE_CONSENT_CSP } from "./src/lib/native-auth/consent";
import { testNodeOrigin } from "./src/lib/web-node-origin";

const nodeFixture = testNodeOrigin(process.env.FUSION_TEST_NODE_ORIGIN);

const nextConfig: NextConfig = {
  output: "standalone",
  env: { NEXT_PUBLIC_FUSION_NODE_FIXTURE: nodeFixture ?? "" },
  images: { unoptimized: true },
  serverExternalPackages: ["ssh2"],
  experimental: {
    proxyClientMaxBodySize: "6mb",
  },
  async headers() {
    return [
      {
        source: "/:path*",
        headers: [
          { key: "X-Content-Type-Options", value: "nosniff" },
          { key: "X-Frame-Options", value: "DENY" },
          { key: "Referrer-Policy", value: "no-referrer" },
          { key: "Cross-Origin-Opener-Policy", value: "same-origin" },
          { key: "Cross-Origin-Resource-Policy", value: "same-origin" },
          {
            key: "Permissions-Policy",
            value: "camera=(), microphone=(), geolocation=(), payment=(), usb=(), browsing-topics=()",
          },
          {
            key: "Content-Security-Policy",
            value: `default-src 'self'; base-uri 'self'; object-src 'none'; frame-ancestors 'none'; form-action 'self'; script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval' https://cdn.jsdelivr.net; style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; img-src 'self' data: blob: https:; font-src 'self' data: https://cdn.jsdelivr.net; connect-src 'self' wss://fusion.example.invalid ws://192.0.2.154:30302 ws://fusion.example.internal:3001 https://cdn.jsdelivr.net https://*.ts.net${nodeFixture ? ` ${nodeFixture}` : ""}; worker-src 'self' blob:; manifest-src 'self'`,
          },
        ],
      },
      {
        source: "/native/auth/authorize",
        headers: [
          { key: "Referrer-Policy", value: "same-origin" },
          { key: "Content-Security-Policy", value: NATIVE_CONSENT_CSP },
        ],
      },
    ];
  },
};

export default nextConfig;
