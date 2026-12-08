import { NextResponse } from "next/server";
import { z } from "zod";
import {
  ArtifactCitationError,
  readArtifactCitation,
} from "@/lib/artifact-citations";
import { getServerResourceId } from "@/lib/server-identity";

export const runtime = "nodejs";

const citationQuerySchema = z.object({
  reference: z.string().regex(/^cite_[A-Za-z0-9_-]{16,48}\/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}$/),
  kind: z.enum(["file", "symbol", "terminal", "web", "artifact"]),
  target: z.string().trim().min(1).max(280).refine((value) => !/[\0\r\n]/.test(value), "Citation targets must be one line."),
});

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

export async function GET(request: Request) {
  try {
    const url = new URL(request.url);
    const query = citationQuerySchema.parse({
      reference: url.searchParams.get("ref"),
      kind: url.searchParams.get("kind"),
      target: url.searchParams.get("target"),
    });
    const ownerId = await getServerResourceId();
    return noStoreJson({ citation: await readArtifactCitation({ ownerId, ...query }) });
  } catch (error) {
    const status = error instanceof ArtifactCitationError && error.status === 503 ? 503 : 404;
    return noStoreJson({ error: status === 503 ? "Citation evidence is temporarily unavailable." : "Citation evidence is unavailable." }, status);
  }
}
