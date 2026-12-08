const STORAGE_NAMESPACE = "fusion-account";
const ACTIVE_RESOURCE_KEY = "fusion-active-resource";

const LEGACY_LOCAL_ACCOUNT_KEYS = [
  "fusion-thread-id",
  "fusion-thread-history",
  "fusion-branch",
  "fusion-files",
  "fusion-folders",
  "fusion-workspace-checkpoints",
  "fusion-provider",
  "fusion-workspace-preference",
  "fusion-profile",
  "fusion-activity",
] as const;

const LEGACY_SESSION_ACCOUNT_KEYS = [
  "fusion-agent-access-mode",
  "fusion-provider-api-key",
] as const;

export function accountStorageKey(resourceId: string, key: string): string {
  const owner = resourceId.trim();
  const name = key.trim();
  if (!owner || !name) throw new Error("Account storage requires an owner and key.");
  return `${STORAGE_NAMESPACE}:${owner}:${name}`;
}

type BrowserStorage = Pick<Storage, "getItem" | "setItem" | "removeItem" | "key" | "length">;

export function purgeLegacyAccountState(local: BrowserStorage, session: BrowserStorage): void {
  LEGACY_LOCAL_ACCOUNT_KEYS.forEach((key) => local.removeItem(key));
  LEGACY_SESSION_ACCOUNT_KEYS.forEach((key) => session.removeItem(key));
}

function purgeResource(storage: BrowserStorage, resourceId: string): void {
  const prefix = `${STORAGE_NAMESPACE}:${resourceId}:`;
  const keys = Array.from({ length: storage.length }, (_, index) => storage.key(index))
    .filter((key): key is string => Boolean(key?.startsWith(prefix)));
  keys.forEach((key) => storage.removeItem(key));
}

export function reconcileAccountStorage(resourceId: string, local: BrowserStorage, session: BrowserStorage): void {
  const owner = resourceId.trim();
  if (!owner) throw new Error("Account storage requires an owner.");
  purgeLegacyAccountState(local, session);
  const previousOwner = local.getItem(ACTIVE_RESOURCE_KEY);
  if (previousOwner && previousOwner !== owner) {
    purgeResource(local, previousOwner);
    purgeResource(session, previousOwner);
  }
  local.setItem(ACTIVE_RESOURCE_KEY, owner);
}
