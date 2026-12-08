import "server-only";
import { z } from "zod";
import { ArtifactCitationError, cleanupCitationStorage, getCitationStorageStatus, setCitationRetention } from "@/lib/artifact-citations";
import { ConversationShareError, createNativeConversationShare, listNativeConversationShares, nativeShareInputSchema, revokeNativeConversationShare } from "@/lib/conversation-shares";
import { PORTABLE_CONVERSATION_LIMIT_BYTES } from "@/lib/conversation-portability";
import { NativeAuthError } from "./errors";
import { assertNativeOrigin, emptyResponse, noStoreJson, parseNative, readNativeJson } from "./http";

const createShareSchema = nativeShareInputSchema.extend({
  confirmation: z.literal("CREATE SHARE LINK"),
  expiration: nativeShareInputSchema.shape.expiration.default("week"),
});
const revokeShareSchema = z.object({ id: z.string().uuid() }).strict();
const retentionSchema = z.object({ retentionDays: z.union([z.literal(7), z.literal(30), z.literal(90)]) }).strict();
const cleanupSchema = z.discriminatedUnion("scope", [
  z.object({ scope: z.literal("expired") }).strict(),
  z.object({ scope: z.literal("all"), confirmation: z.literal("DELETE CITATION EVIDENCE") }).strict(),
]);

function storageError(status: number, code: string, message: string) {
  return noStoreJson({ protocolVersion: 1, error: { code, message, retryable: status === 503 } }, status);
}

export async function handleNativeShare(request: Request, authorizeOwner: () => Promise<string>, issuer: string): Promise<Response> {
  assertNativeOrigin(request, issuer);
  const { pathname, search } = new URL(request.url);
  if (search) throw new NativeAuthError("invalid_request");
  try {
    if (pathname === "/api/native/v1/shares") {
      if (request.method === "GET") return noStoreJson({ shares: await listNativeConversationShares(await authorizeOwner()) });
      if (request.method === "POST") {
        await authorizeOwner();
        const { threadId, title, messages, expiration } = parseNative(createShareSchema, await readNativeJson(request, issuer, PORTABLE_CONVERSATION_LIMIT_BYTES));
        return noStoreJson({ share: await createNativeConversationShare(await authorizeOwner(), { threadId, title, messages, expiration }) }, 201);
      }
      if (request.method === "DELETE") {
        const { id } = parseNative(revokeShareSchema, await readNativeJson(request, issuer));
        await revokeNativeConversationShare(await authorizeOwner(), id);
        return emptyResponse();
      }
    }
    if (pathname === "/api/native/v1/citations/storage") {
      if (request.method === "GET") return noStoreJson({ storage: await getCitationStorageStatus(await authorizeOwner()) });
      if (request.method === "PATCH") {
        const { retentionDays } = parseNative(retentionSchema, await readNativeJson(request, issuer, 2_000));
        return noStoreJson(await setCitationRetention(await authorizeOwner(), retentionDays));
      }
      if (request.method === "DELETE") {
        const { scope } = parseNative(cleanupSchema, await readNativeJson(request, issuer, 2_000));
        return noStoreJson(await cleanupCitationStorage(await authorizeOwner(), scope));
      }
    }
    throw new NativeAuthError("invalid_request");
  } catch (error) {
    if (error instanceof ConversationShareError) {
      if (error.status === 404) return storageError(404, "share_not_found", "The share is unavailable.");
      if (error.status === 409) return storageError(409, "share_conflict", "The share cannot be created because a link already exists or the active-link limit was reached.");
      if (error.status === 413) return storageError(413, "share_too_large", "The selected conversation exceeds the sharing limit.");
      return storageError(503, "share_unavailable", "Conversation sharing is temporarily unavailable.");
    }
    if (error instanceof ArtifactCitationError) return storageError(503, "citation_storage_unavailable", "Citation storage is temporarily unavailable.");
    throw error;
  }
}
