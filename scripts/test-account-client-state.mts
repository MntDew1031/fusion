import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types runner requires explicit TypeScript extensions.
import { accountStorageKey, reconcileAccountStorage } from "../src/lib/account-client-state.ts";
// @ts-expect-error Node's strip-types runner requires explicit TypeScript extensions.
import { defaultProfileForIdentity } from "../src/lib/profile.ts";

const ownerKey = accountStorageKey("fusion-owner-hash", "fusion-profile");
const demoKey = accountStorageKey("fusion-demo-hash", "fusion-profile");

assert.equal(ownerKey, "fusion-account:fusion-owner-hash:fusion-profile");
assert.equal(demoKey, "fusion-account:fusion-demo-hash:fusion-profile");
assert.notEqual(ownerKey, demoKey, "two WorkOS resources must never share browser state");
assert.throws(() => accountStorageKey("", "fusion-profile"));
assert.throws(() => accountStorageKey("fusion-owner-hash", ""));

function fakeStorage(initial: Record<string, string>) {
  const values = new Map(Object.entries(initial));
  return {
    get length() { return values.size; },
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, value: string) => { values.set(key, value); },
    removeItem: (key: string) => { values.delete(key); },
    key: (index: number) => [...values.keys()][index] ?? null,
    entries: () => Object.fromEntries(values),
  };
}

const local = fakeStorage({
  "fusion-active-resource": "fusion-owner-hash",
  "fusion-profile": "legacy-profile",
  [ownerKey]: "owner-profile",
  [accountStorageKey("fusion-demo-hash", "fusion-profile")]: "demo-profile",
});
const session = fakeStorage({
  "fusion-provider-api-key": "legacy-secret",
  [accountStorageKey("fusion-owner-hash", "fusion-provider-api-key")]: "owner-secret",
});
reconcileAccountStorage("fusion-demo-hash", local, session);
assert.equal(local.getItem("fusion-profile"), null);
assert.equal(session.getItem("fusion-provider-api-key"), null);
assert.equal(local.getItem(ownerKey), null);
assert.equal(session.getItem(accountStorageKey("fusion-owner-hash", "fusion-provider-api-key")), null);
assert.equal(local.getItem(demoKey), "demo-profile");
assert.equal(local.getItem("fusion-active-resource"), "fusion-demo-hash");

assert.deepEqual(
  defaultProfileForIdentity({ firstName: "Demo", lastName: "User", email: "fusion-demo@example.invalid" }),
  {
    displayName: "Demo User",
    handle: "fusion-demo",
    bio: "Building with local and hosted models.",
    accent: "#a970ff",
    avatarUrl: "",
  },
);
assert.equal(
  defaultProfileForIdentity({ email: "fusion-demo@example.invalid" }).displayName,
  "Fusion Demo",
);

console.log("Fusion account client-state regression passed: storage and identity defaults are isolated");
