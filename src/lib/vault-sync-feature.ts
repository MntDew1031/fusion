export const VAULT_SYNC_CAPABILITY = "vault-sync-v1";

export function vaultSyncEnabled() {
  return process.env.FUSION_VAULT_SYNC_ENABLED === "true";
}
