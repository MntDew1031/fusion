import { WEB_CODE_WORKSPACE_NOTICE } from "./web-companion-copy";

const workspaceApiPaths = [
  "/terminal-socket",
  "/api/workspace",
  "/api/connections",
  "/api/terminal",
  "/api/source-control",
  "/api/git-remotes",
  "/api/previews",
  "/api/code-apply-receipts",
  "/api/workflows/retry",
  "/api/subscriptions",
];

export function webCodeWorkspaceEnabled(): boolean {
  return process.env.FUSION_WEB_CODE_WORKSPACE === "true";
}

export function isWebCodeWorkspaceApi(pathname: string): boolean {
  return workspaceApiPaths.some((path) => pathname === path || pathname.startsWith(`${path}/`));
}

export function webCodeWorkspaceUnavailable(): Response | undefined {
  if (webCodeWorkspaceEnabled()) return;
  return Response.json(
    { error: WEB_CODE_WORKSPACE_NOTICE },
    { status: 404, headers: { "Cache-Control": "no-store" } },
  );
}
