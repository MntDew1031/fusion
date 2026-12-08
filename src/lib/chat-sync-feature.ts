export const CHAT_SYNC_CAPABILITY = "chat-sync-v1";

export function chatSyncEnabled() {
  return process.env.FUSION_CHAT_SYNC_ENABLED === "true";
}
