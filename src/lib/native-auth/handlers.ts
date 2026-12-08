import { z } from "zod";
import { hostedEventResponse, hostedHandshake, hostedProtocolRefusal } from "../hosted-protocol";
import { VAULT_SYNC_CAPABILITY, vaultSyncEnabled } from "../vault-sync-feature";
import { SHARE_CAPABILITY, SHARE_DISABLED, shareEnabled } from "../share-feature";
import { CHAT_SYNC_CAPABILITY, chatSyncEnabled } from "../chat-sync-feature";
import { NATIVE_BROWSER_APPEARANCE_HEAD, NATIVE_CONSENT_CSP, NATIVE_CONSENT_SCRIPT } from "./consent";
import { capabilityDescriptor, consentRequestSchema, type NativeIdentity, type NativeIdentityValidator } from "./contracts";
import { nativeBrowserErrorResponse, nativeErrorResponse, NativeAuthError } from "./errors";
import { assertNativeOrigin, bearerToken, emptyResponse, escapeHtml, noStoreJson, parseNative, readConsentForm, readNativeJson } from "./http";
import type { NativeAuthStore } from "./store";

export interface NativeHandlerDependencies {
  issuer: string;
  store: NativeAuthStore;
  browserIdentity: () => Promise<NativeIdentity>;
  browserEmail?: () => Promise<string | null>;
  validateIdentity: NativeIdentityValidator;
  authorizeScoped?: (identity: NativeIdentity) => Promise<void>;
}
export function createNativeHandlers(dependencies: NativeHandlerDependencies) {
  const { issuer, store, browserIdentity, validateIdentity, authorizeScoped } = dependencies;
  return {
    async api(request: Request): Promise<Response> {
      try {
        assertNativeOrigin(request, issuer);
        const pathname = new URL(request.url).pathname;
        if (pathname === "/api/native/v1/chat-sync" && (request.method === "GET" || request.method === "POST")) {
          if (!chatSyncEnabled()) return noStoreJson({ error: { code: "chat_sync_disabled", message: "Hosted chat sync is disabled." } }, 404);
          if (!authorizeScoped) throw new NativeAuthError("backend_unavailable");
          const ownerId = await store.scopedOwner(bearerToken(request), validateIdentity, CHAT_SYNC_CAPABILITY, authorizeScoped);
          const refusal = hostedProtocolRefusal(request);
          if (refusal) return refusal;
          const { handleChatSync } = await import("./chat-sync");
          return await handleChatSync(request, ownerId, issuer);
        }
        if (pathname === "/api/native/v1/vault-sync" && (request.method === "GET" || request.method === "POST")) {
          if (!vaultSyncEnabled()) return noStoreJson({ error: { code: "vault_sync_disabled", message: "Hosted Memory Vault sync is disabled." } }, 404);
          if (!authorizeScoped) throw new NativeAuthError("backend_unavailable");
          const ownerId = await store.scopedOwner(bearerToken(request), validateIdentity, VAULT_SYNC_CAPABILITY, authorizeScoped);
          const refusal = hostedProtocolRefusal(request);
          if (refusal) return refusal;
          const { handleVaultSync } = await import("./vault-sync");
          return await handleVaultSync(request, ownerId, issuer);
        }
        if (pathname === "/api/native/v1/shares" || pathname === "/api/native/v1/citations/storage") {
          if (!shareEnabled()) return noStoreJson(SHARE_DISABLED, 404);
          if (!authorizeScoped) throw new NativeAuthError("backend_unavailable");
          const token = bearerToken(request);
          const refusal = hostedProtocolRefusal(request);
          if (refusal) return refusal;
          const { handleNativeShare } = await import("./share");
          return await handleNativeShare(request, () => store.scopedOwner(token, validateIdentity, SHARE_CAPABILITY, authorizeScoped), issuer);
        }
        if (pathname === "/api/native/v1/capabilities" && request.method === "GET") return noStoreJson(capabilityDescriptor(issuer, request.headers.get("x-fusion-native-refresh") === "1"));
        if (request.method === "GET" && (pathname === "/api/native/v1/handshake" || pathname === "/api/native/v1/events")) {
          await store.session(bearerToken(request), validateIdentity);
          const refusal = hostedProtocolRefusal(request);
          if (refusal) return refusal;
          if (pathname === "/api/native/v1/handshake") return noStoreJson(hostedHandshake());
          return hostedEventResponse(new ReadableStream({
            start(controller) {
              controller.enqueue({ type: "ready" });
              controller.enqueue({ type: "finish" });
              controller.close();
            },
          }));
        }
        if (pathname === "/api/native/v1/auth/start" && request.method === "POST") return noStoreJson(await store.start(await readNativeJson(request, issuer)));
        if (pathname === "/api/native/v1/auth/exchange" && request.method === "POST") return noStoreJson(await store.exchange(await readNativeJson(request, issuer), validateIdentity, request.headers.get("x-fusion-native-refresh") === "1", request.headers.get("x-fusion-native-refresh-window") === "workos"));
        if (pathname === "/api/native/v1/auth/refresh" && request.method === "POST") return noStoreJson(await store.refresh(await readNativeJson(request, issuer), validateIdentity, request.headers.get("x-fusion-native-refresh-window") === "workos"));
        if (pathname === "/api/native/v1/auth/cancel" && request.method === "POST") { await store.cancel(await readNativeJson(request, issuer)); return emptyResponse(); }
        if (pathname === "/api/native/v1/session" && request.method === "GET") return noStoreJson(await store.session(bearerToken(request), validateIdentity));
        if (pathname === "/api/native/v1/session" && request.method === "DELETE") { await store.revoke(bearerToken(request)); return emptyResponse(); }
        throw new NativeAuthError("invalid_request");
      } catch (error) { return nativeErrorResponse(error); }
    },
    async browser(request: Request): Promise<Response> {
      try {
        if (request.method === "GET") {
          const query = new URL(request.url).searchParams;
          if (Array.from(query.keys()).length !== 1 || query.getAll("transactionId").length !== 1) throw new NativeAuthError("invalid_request");
          const id = parseNative(z.string().uuid(), query.get("transactionId"));
          const identity = await browserIdentity();
          const consent = await store.prepareConsent(id, identity);
          if (consent.scope) {
            if (!authorizeScoped) throw new NativeAuthError("backend_unavailable");
            await authorizeScoped(identity);
          }
          const app = consent.client === "ios" ? "Fusion for iPhone" : "Fusion Mac";
          const label = escapeHtml(consent.account.email);
          const permission = consent.scopes.length > 1
            ? `Allow ${app} the following permissions:<ul>${consent.scopes.map((scope) => `<li>${scope === VAULT_SYNC_CAPABILITY
              ? "Memory Vault: read, create, change, rename and delete notes, read sync history, import notes, folders, workspace Memory settings and saved note versions, and undo a vault import."
              : scope === SHARE_CAPABILITY
                ? "Sharing: publish selected messages as shared links, list and revoke those links, and manage or delete hosted citation evidence. Anyone with an active link can read selected messages."
                : "Chat sync: read your hosted chat history and upload local chats and messages to your account for sync between devices."}</li>`).join("")}</ul>The grant also includes identity and session information. It cannot access workspace files, tools or provider credentials.`
            : consent.scope === SHARE_CAPABILITY
            ? `Allow ${app} to publish selected messages as shared links, list and revoke those links, and manage or delete your hosted citation evidence. Anyone with an active link can read the selected messages. The grant also includes identity and session information. It cannot read your private chats, workspace files, tools or provider credentials.`
            : consent.scope === VAULT_SYNC_CAPABILITY
              ? `Allow ${app} to read, create, change, rename and delete notes in your hosted Memory Vault and read their sync history. It can import notes, folders, workspace Memory settings and saved note versions, and undo a vault import. The grant also includes identity and session information. It cannot access chats, workspace files, tools or provider credentials.`
              : consent.scope === CHAT_SYNC_CAPABILITY
                ? `Allow ${app} to read your hosted chat history and upload local chats and messages to your account for sync between devices. The grant also includes identity and session information. It cannot access your Memory Vault, workspace files, tools or provider credentials.`
                : "Connect this developer app for identity and session information only. It cannot access chats, files, tools or provider credentials.";
          const html = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Connect ${app}</title>${NATIVE_BROWSER_APPEARANCE_HEAD}</head><body><main><h1>Connect ${app}?</h1><p>You are signed in as <strong>${label}</strong>.</p><div>${permission}<p>Continue only if you just started sign-in in ${app}.</p></div><p>To use a different account, cancel and start a new sign-in with that account.</p><form method="post" action="/native/auth/authorize"><input type="hidden" name="transactionId" value="${escapeHtml(consent.transactionId)}"><input type="hidden" name="nonce" value="${escapeHtml(consent.nonce)}"><button type="submit" name="decision" value="allow">Connect ${app}</button> <button type="submit" name="decision" value="deny">Cancel</button></form><p id="return-status" role="status" aria-live="polite"></p></main><script>${NATIVE_CONSENT_SCRIPT}</script></body></html>`;
          return new Response(html, { headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "Referrer-Policy": "same-origin", "Content-Security-Policy": NATIVE_CONSENT_CSP, "X-Frame-Options": "DENY" } });
        }
        if (request.method === "POST") {
          const input = parseNative(consentRequestSchema, await readConsentForm(request, issuer));
          const callback = await store.authorize(input.transactionId, input.nonce, await browserIdentity(), input.decision === "allow");
          return new Response(null, { status: 303, headers: { Location: callback, "Content-Security-Policy": NATIVE_CONSENT_CSP, "Cache-Control": "no-store", "Referrer-Policy": "same-origin" } });
        }
        throw new NativeAuthError("invalid_request");
      } catch (error) {
        const originDenied = request.method === "POST" && request.headers.get("origin") !== issuer;
        const email = await dependencies.browserEmail?.().catch(() => null);
        return nativeBrowserErrorResponse(error, email ?? null, originDenied);
      }
    },
  };
}
