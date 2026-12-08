import { NextResponse } from "next/server";
import { z } from "zod";
import {
  ArtifactCitationError,
  cleanupCitationStorage,
  getCitationStorageStatus,
  setCitationRetention,
} from "@/lib/artifact-citations";
import { getServerResourceId } from "@/lib/server-identity";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";

export const runtime = "nodejs";

const retentionSchema = z.object({
  retentionDays: z.union([z.literal(7), z.literal(30), z.literal(90)]),
}).strict();

const cleanupSchema = z.discriminatedUnion("scope", [
  z.object({ scope: z.literal("expired") }).strict(),
  z.object({
    scope: z.literal("all"),
    confirmation: z.literal("DELETE CITATION EVIDENCE"),
  }).strict(),
]);

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

function errorResponse(error: unknown) {
  const safetyResponse = safetyErrorResponse(error);
  if (safetyResponse) return safetyResponse;
  if (error instanceof z.ZodError) return noStoreJson({ error: "Citation storage request is invalid." }, 400);
  if (error instanceof ArtifactCitationError) return noStoreJson({ error: error.message }, error.status);
  return noStoreJson({ error: "Citation storage is temporarily unavailable." }, 503);
}

export async function GET() {
  try {
    const ownerId = await getServerResourceId();
    return noStoreJson({ storage: await getCitationStorageStatus(ownerId) });
  } catch (error) {
    return errorResponse(error);
  }
}

export async function PATCH(request: Request) {
  try {
    const input = retentionSchema.parse(await readBoundedJson(request, 2_000));
    const ownerId = await getServerResourceId();
    return noStoreJson(await setCitationRetention(ownerId, input.retentionDays));
  } catch (error) {
    return errorResponse(error);
  }
}

export async function DELETE(request: Request) {
  try {
    const input = cleanupSchema.parse(await readBoundedJson(request, 2_000));
    const ownerId = await getServerResourceId();
    return noStoreJson(await cleanupCitationStorage(ownerId, input.scope));
  } catch (error) {
    return errorResponse(error);
  }
}
