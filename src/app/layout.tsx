import type { Metadata, Viewport } from "next";
import type { ReactNode } from "react";
import { ProductionTelemetryBridge } from "@/components/production-telemetry-bridge";
import { APPEARANCE_BOOTSTRAP } from "@/lib/theme";
import "../../public/spectrum.css";
import "./globals.css";
import "./companion.css";

export const metadata: Metadata = {
  title: "Fusion",
  description: "Chat, browse, and work with your Memory Vault.",
  applicationName: "Fusion",
  manifest: "/manifest.webmanifest",
  icons: {
    icon: [
      { url: "/icon.svg", type: "image/svg+xml" },
      { url: "/icons/fusion-192.png", sizes: "192x192", type: "image/png" },
    ],
    shortcut: "/icon.svg",
    apple: [{ url: "/apple-icon.png", sizes: "180x180", type: "image/png" }],
  },
  appleWebApp: {
    capable: true,
    title: "Fusion",
    statusBarStyle: "black-translucent",
  },
  formatDetection: { telephone: false },
};

export const viewport: Viewport = {
  width: "device-width",
  initialScale: 1,
  viewportFit: "cover",
  interactiveWidget: "resizes-content",
  colorScheme: "light dark",
};

export default function RootLayout({ children }: Readonly<{ children: ReactNode }>) {
  return (
    <html lang="en" suppressHydrationWarning>
      <head>
        <script id="fusion-appearance-bootstrap" dangerouslySetInnerHTML={{ __html: APPEARANCE_BOOTSTRAP }} />
      </head>
      <body>
        {children}
        <ProductionTelemetryBridge />
      </body>
    </html>
  );
}
