import assert from "node:assert/strict";
import { createCipheriv, createHash, randomBytes } from "node:crypto";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

/**
 * Backward compatibility for persisted data formats (1.0 gate).
 *
 * Each case writes an era-accurate record by hand — the shape an older Fusion
 * release actually produced, not a round-trip of today's writer — and asserts
 * current code still reads it. Round-tripping through the current writer would
 * prove nothing about upgrades, because it can only ever produce today's shape.
 */

const SECRET = "fusion-format-compat-secret-at-least-32-characters";
const budgetRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-compat-budget-"));
const membershipRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-compat-members-"));
const governanceRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-compat-extgov-"));
process.env.FUSION_CONNECTION_SECRET = SECRET;
process.env.FUSION_MODEL_BUDGET_DATA_ROOT = budgetRoot;
process.env.FUSION_MEMBERSHIP_DATA_ROOT = membershipRoot;
process.env.FUSION_EXTENSION_GOVERNANCE_DATA_ROOT = governanceRoot;

/** Reproduces the pre-keyring version 1 envelope exactly as it was written. */
function legacyEnvelope(purpose: string, value: unknown) {
  const key = createHash("sha256").update(`fusion/keyring/${purpose}/v1\0`).update(SECRET).digest();
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  const ciphertext = Buffer.concat([cipher.update(JSON.stringify(value), "utf8"), cipher.final()]);
  return {
    version: 1,
    iv: iv.toString("base64"),
    tag: cipher.getAuthTag().toString("base64"),
    ciphertext: ciphertext.toString("base64"),
  };
}

const ownerFile = (root: string, ownerId: string) =>
  path.join(root, `${createHash("sha256").update(ownerId).digest("hex")}.json`);

const { decryptWithKeyring, encryptWithKeyring } = await import("../src/lib/encryption-keyring");
const { readModelBudget } = await import("../src/lib/model-budget");
const { findMembership, listMemberships } = await import("../src/lib/membership-store");
const { extensionProvenanceSchema, listExtensionRevocations } = await import("../src/lib/extension-governance");

const cleanupKeys = [
  "FUSION_CONNECTION_SECRET",
  "FUSION_MODEL_BUDGET_DATA_ROOT",
  "FUSION_MEMBERSHIP_DATA_ROOT",
  "FUSION_EXTENSION_GOVERNANCE_DATA_ROOT",
];

try {
  // A version 1 envelope still decrypts and reports that it needs rewriting.
  const legacy = decryptWithKeyring("model-budget", legacyEnvelope("model-budget", { hello: "world" }));
  assert.deepEqual(JSON.parse(legacy.plaintext), { hello: "world" });
  assert.equal(legacy.needsRotation, true, "a legacy envelope must be flagged for rewrite");

  // A current envelope is version 2, carries its key ID, and does not need rotation.
  const modern = encryptWithKeyring("model-budget", { hello: "world" });
  assert.equal(modern.version, 2);
  assert.equal(modern.keyId, "primary");
  assert.equal(decryptWithKeyring("model-budget", modern).needsRotation, false);

  // Purpose isolation holds across the version boundary: a legacy envelope
  // written for one store cannot be read by another.
  assert.throws(() => decryptWithKeyring("memberships", legacyEnvelope("model-budget", { hello: "world" })), /could not be decrypted/);

  // A model budget written under the legacy envelope still reads.
  await mkdir(budgetRoot, { recursive: true });
  await writeFile(
    ownerFile(budgetRoot, "legacy-owner"),
    JSON.stringify(
      legacyEnvelope("model-budget", {
        version: 1,
        ownerId: "legacy-owner",
        policy: { allowedProviderModes: ["server"], monthlyRequestLimit: 500, monthlyEstimatedInputTokens: 250_000 },
        usage: { month: new Date().toISOString().slice(0, 7), requests: 7, estimatedInputTokens: 900, updatedAt: new Date().toISOString() },
      }),
    ),
    "utf8",
  );
  const budget = await readModelBudget("legacy-owner");
  assert.equal(budget.usage.requests, 7, "legacy budget usage must survive the upgrade");
  assert.equal(budget.policy.monthlyRequestLimit, 500);

  // A membership record predating invitations has no status/expiry fields for
  // invitations and no expiresAt/acceptedAt at all. It must still load, and the
  // absent fields must default rather than throw.
  await mkdir(membershipRoot, { recursive: true });
  await writeFile(
    path.join(membershipRoot, "members.json"),
    JSON.stringify(
      encryptWithKeyring("memberships", {
        version: 1,
        members: [
          {
            id: "33333333-3333-4333-8333-333333333333",
            email: "legacy@example.test",
            userId: "legacy-user",
            role: "member",
            status: "active",
            createdAt: "2026-01-01T00:00:00.000Z",
            updatedAt: "2026-01-01T00:00:00.000Z",
          },
        ],
      }),
    ),
    "utf8",
  );
  const members = await listMemberships();
  assert.equal(members.length, 1, "a pre-invitation membership record must still load");
  assert.equal(members[0].expiresAt, null, "absent expiry defaults rather than failing");
  assert.equal(members[0].acceptedAt, null);
  assert.equal((await findMembership({ id: "legacy-user", email: "legacy@example.test" }))?.role, "member");

  // An extension governance record from before provenance existed still reads.
  await mkdir(governanceRoot, { recursive: true });
  await writeFile(
    ownerFile(governanceRoot, "legacy-owner"),
    JSON.stringify({
      version: 1,
      ownerId: "legacy-owner",
      revoked: [{ kind: "skill", extensionId: "44444444-4444-4444-8444-444444444444", reason: "legacy revocation", revokedAt: "2026-01-01T00:00:00.000Z" }],
    }),
    "utf8",
  );
  const revocations = await listExtensionRevocations("legacy-owner");
  assert.equal(revocations.length, 1, "a legacy revocation must keep blocking the extension");
  assert.equal(revocations[0].reason, "legacy revocation");

  // Provenance predating the marketplace has no source/publisher/version and
  // must default to a user-authored extension rather than a trusted one.
  const bareProvenance = extensionProvenanceSchema.parse({
    digest: "a".repeat(64),
    installedAt: "2026-01-01T00:00:00.000Z",
  });
  assert.equal(bareProvenance.source, "user", "unknown provenance must never default to marketplace trust");
  assert.equal(bareProvenance.publisher, "current-user");
  assert.equal(bareProvenance.version, "1.0.0");

  // Incident controls predating the subscription-runtime control must load with
  // that capability available rather than failing the deployment closed.
  const { readIncidentControls } = await import("../src/lib/admin-observability");
  const policyRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-compat-policy-"));
  process.env.FUSION_POLICY_DATA_ROOT = policyRoot;
  cleanupKeys.push("FUSION_POLICY_DATA_ROOT");
  await writeFile(
    path.join(policyRoot, "incident-controls.json"),
    JSON.stringify(
      encryptWithKeyring("incident-controls", {
        version: 1,
        agentExecution: { suspended: false, reason: null, updatedAt: null },
        browserSessions: { suspended: true, reason: "legacy suspension", updatedAt: "2026-01-01T00:00:00.000Z" },
      }),
    ),
    "utf8",
  );
  const controls = await readIncidentControls();
  assert.equal(controls.browserSessions.suspended, true, "an existing suspension must survive the upgrade");
  assert.equal(controls.subscriptionRuntimes.suspended, false, "a newly added control defaults to available");
  await rm(policyRoot, { recursive: true, force: true });
} finally {
  for (const directory of [budgetRoot, membershipRoot, governanceRoot]) {
    await rm(directory, { recursive: true, force: true });
  }
  for (const key of cleanupKeys) delete process.env[key];
}

console.log("Fusion persisted-format backward-compatibility regression passed.");
