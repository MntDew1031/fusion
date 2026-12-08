import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { readBoundedBody, RequestSafetyError } from "@/lib/http-safety";
import { getPreview, previewWorkerRequest } from "@/lib/preview-runtime";
import { previewProxyResponseHeaders } from "@/lib/preview-security";

export const runtime = "nodejs";
export const maxDuration = 60;
const blockedRequestHeaders = new Set(["authorization", "cookie", "host", "proxy-authorization", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto"]);

async function proxy(request: Request, context: { params: Promise<{ id: string; path?: string[] }> }) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  if (!(await serverWorkspaceAccessAllowed())) {
    return new Response("Preview access is not authorized.", { status: 403 });
  }

  try {
    const ownerId = await getServerResourceId();
    const params = await context.params;
    const session = getPreview(ownerId, params.id);
    if (session.status !== "running" && session.status !== "starting") {
      return new Response("Preview is not running.", { status: 409 });
    }

    const source = new URL(request.url);
    const suffix = (params.path ?? []).map(encodeURIComponent).join("/");
    const targetPath = `v1/sessions/${session.remoteId}/proxy/${suffix}${source.search}`;
    const headers = new Headers();
    request.headers.forEach((value, key) => {
      if (!blockedRequestHeaders.has(key.toLowerCase())) headers.set(key, value);
    });
    const bodyBytes = request.method === "GET" || request.method === "HEAD" ? undefined : await readBoundedBody(request, 10_000_000);
    const body = bodyBytes ? Uint8Array.from(bodyBytes).buffer : undefined;
    const upstream = await previewWorkerRequest(targetPath, { method: request.method, headers, body, redirect: "manual" });
    const { headers: responseHeaders, isHtml } = previewProxyResponseHeaders(upstream.headers);
    if (isHtml && upstream.body) {
      let html = await upstream.text();
      const base = `<base href="/api/previews/${session.id}/proxy/">`;
      html = /<head[^>]*>/i.test(html)
        ? html.replace(/<head([^>]*)>/i, `<head$1>${base}`)
        : `${base}${html}`;
      responseHeaders.set("content-type", "text/html; charset=utf-8");
      return new Response(html, { status: upstream.status, headers: responseHeaders });
    }
    return new Response(upstream.body, { status: upstream.status, headers: responseHeaders });
  } catch (error) {
    return new Response(error instanceof Error ? error.message : "Preview proxy failed.", {
      status: error instanceof RequestSafetyError ? error.status : 502,
    });
  }
}

export const GET = proxy;
export const HEAD = proxy;
export const POST = proxy;
