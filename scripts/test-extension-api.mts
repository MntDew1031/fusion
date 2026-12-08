import assert from "node:assert/strict";

/**
 * Enforces the stable extension API surface (1.0 quality gate).
 *
 * Field names are derived from the live Zod schemas rather than restated, so
 * this fails when someone removes or renames a field third parties depend on.
 * A contract that is only documentation drifts; this one cannot.
 */

process.env.FUSION_CONNECTION_SECRET = "fusion-extension-api-secret-at-least-32-characters";

const {
  EXTENSION_COMPATIBILITY_RULES,
  FUSION_EXTENSION_API_VERSION,
  extensionApiContract,
  missingStableFields,
  undeclaredFields,
} = await import("../src/lib/extension-api");
const { userSkillSchema } = await import("../src/lib/user-skills");
const { userWorkflowSchema, userWorkflowStepSchema } = await import("../src/lib/user-workflows");
const { extensionProvenanceSchema } = await import("../src/lib/extension-governance");
const { marketplacePackageSchema } = await import("../src/lib/marketplace-trust");

const fieldsOf = (schema: { shape: Record<string, unknown> }) => Object.keys(schema.shape);

const surfaces: Array<{ key: string; fields: string[] }> = [
  { key: "skill", fields: fieldsOf(userSkillSchema) },
  { key: "workflow", fields: fieldsOf(userWorkflowSchema) },
  { key: "workflowStep", fields: fieldsOf(userWorkflowStepSchema) },
  { key: "provenance", fields: fieldsOf(extensionProvenanceSchema) },
  { key: "marketplacePackage", fields: fieldsOf(marketplacePackageSchema) },
];

for (const { key, fields } of surfaces) {
  assert.ok(fields.length > 0, `${key} schema produced no fields — the extractor is wrong, not the schema`);
  const missing = missingStableFields(key, fields);
  assert.deepEqual(
    missing,
    [],
    `${key} is missing declared-stable field(s): ${missing.join(", ")}. Removing one is a breaking change — bump FUSION_EXTENSION_API_VERSION and provide a migration, or restore the field.`,
  );

  // Undeclared fields are allowed (internals), but surface them so a new
  // consumer-facing field is a deliberate decision rather than an oversight.
  const undeclared = undeclaredFields(key, fields);
  if (undeclared.length > 0) console.log(`  note: ${key} has undeclared field(s): ${undeclared.join(", ")}`);
}

// The contract is introspectable and self-consistent.
const contract = extensionApiContract();
assert.equal(contract.version, FUSION_EXTENSION_API_VERSION);
assert.match(contract.version, /^\d+\.\d+\.\d+$/, "the API version must be a comparable semver triple");
assert.deepEqual(contract.kinds, ["skill", "workflow", "mcp"]);
assert.equal(contract.rules.length, EXTENSION_COMPATIBILITY_RULES.length);
assert.ok(contract.surface.skill.required.includes("instructions"));

// Detection actually works — a surface that lost a field must be reported.
assert.deepEqual(missingStableFields("skill", ["id", "name"]).sort(), ["createdAt", "description", "enabledWorkspaceKeys", "instructions", "updatedAt"]);
assert.deepEqual(undeclaredFields("skill", [...fieldsOf(userSkillSchema), "somethingNew"]), ["somethingNew"]);
assert.throws(() => missingStableFields("not-a-surface", []), /No declared surface/);

// Optional fields must genuinely be optional, or consumers cannot tolerate
// their absence as the contract promises.
const withoutProvenance = userSkillSchema.safeParse({
  id: "11111111-1111-4111-8111-111111111111",
  name: "release-notes",
  description: "Summarize a diff.",
  instructions: "Write a release note.",
  enabledWorkspaceKeys: [],
  createdAt: "2026-08-16T00:00:00.000Z",
  updatedAt: "2026-08-16T00:00:00.000Z",
});
assert.equal(withoutProvenance.success, true, "provenance is declared optional and must parse when absent");

delete process.env.FUSION_CONNECTION_SECRET;
console.log("Fusion stable extension API surface regression passed.");
