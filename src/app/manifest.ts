import type { MetadataRoute } from "next";

export default function manifest(): MetadataRoute.Manifest {
  return {
    id: "/",
    name: "Fusion",
    short_name: "Fusion",
    description: "Chat, browse, and work with your Memory Vault.",
    start_url: "/",
    scope: "/",
    display: "standalone",
    background_color: "#181818",
    theme_color: "#181818",
    orientation: "any",
    categories: ["developer", "productivity", "utilities"],
    icons: [
      { src: "/icons/fusion-192.png", sizes: "192x192", type: "image/png", purpose: "any" },
      { src: "/icons/fusion-512.png", sizes: "512x512", type: "image/png", purpose: "any" },
      { src: "/icons/fusion-maskable-512.png", sizes: "512x512", type: "image/png", purpose: "maskable" },
    ],
  };
}
