import { z } from "zod";
import { extensionKindSchema } from "@/lib/extension-governance";

/**
 * The stable extension API surface (1.0 quality gate).
 *
 * Fusion's extension points — skills, workflows, MCP servers, and signed
 * marketplace packages — are consumed by things Fusion does not control:
 * exported catalogs, portable archives, and third-party publishers. This module
 * is the written-down contract for what those consumers may rely on.
 *
 * The point is not documentation. `scripts/test-extension-api.mts` derives the
 * real field names from the live Zod schemas and fails if a field declared
 * stable here is removed or renamed, so the contract cannot silently drift away
 * from the code.
 */

/**
 * Bumped only for a breaking change to the surface below. Additive fields are
 * a minor bump; removing or retyping a `required` field is a major bump and
 * needs a migration path first.
 */
export const FUSION_EXTENSION_API_VERSION = "1.0.0";

export interface StableSurface {
  /** Consumers may depend on these existing. Removing one is a breaking change. */
  readonly required: readonly string[];
  /** May be absent. Consumers must tolerate `undefined`. */
  readonly optional: readonly string[];
}

/**
 * Field names a consumer may rely on, per extension kind. Anything not listed
 * is explicitly internal and may change without a version bump.
 */
export const STABLE_EXTENSION_SURFACE: Record<string, StableSurface> = {
  skill: {
    required: ["id", "name", "description", "instructions", "enabledWorkspaceKeys", "createdAt", "updatedAt"],
    optional: ["provenance"],
  },
  workflow: {
    required: ["id", "name", "description", "steps", "enabledWorkspaceKeys", "createdAt", "updatedAt"],
    optional: ["provenance"],
  },
  workflowStep: {
    required: ["id", "title", "instructions"],
    optional: [],
  },
  provenance: {
    required: ["source", "publisher", "version", "digest", "installedAt"],
    optional: [],
  },
  marketplacePackage: {
    required: ["publisher", "name", "version", "kind", "manifest", "signature"],
    optional: [],
  },
};

/**
 * Guarantees Fusion makes to extension consumers. Stated positively so a
 * change that violates one is obvious in review.
 */
export const EXTENSION_COMPATIBILITY_RULES = [
  "A required field is never removed or retyped within a major version.",
  "New fields are additive and optional, so an older consumer keeps working.",
  "Unknown fields in stored records are preserved rather than rejected, so a downgrade does not destroy newer data.",
  "Persisted catalogs carry an explicit schema version and are read defensively.",
  "Provenance defaults to user-authored; an unknown source is never treated as marketplace-trusted.",
  "Marketplace signatures cover publisher, name, version, kind, and a digest recomputed from the manifest.",
] as const;

export const extensionApiContractSchema = z.object({
  version: z.string(),
  kinds: z.array(extensionKindSchema),
  surface: z.record(z.string(), z.object({ required: z.array(z.string()), optional: z.array(z.string()) })),
  rules: z.array(z.string()),
});

export function extensionApiContract() {
  return extensionApiContractSchema.parse({
    version: FUSION_EXTENSION_API_VERSION,
    kinds: extensionKindSchema.options,
    surface: STABLE_EXTENSION_SURFACE,
    rules: EXTENSION_COMPATIBILITY_RULES,
  });
}

/**
 * Returns the declared-stable fields that no longer exist on a live schema.
 * A non-empty result is a breaking change that escaped review.
 */
export function missingStableFields(surfaceKey: string, actualFields: readonly string[]): string[] {
  const surface = STABLE_EXTENSION_SURFACE[surfaceKey];
  if (!surface) throw new Error(`No declared surface for "${surfaceKey}".`);
  const present = new Set(actualFields);
  return surface.required.filter((field) => !present.has(field));
}

/**
 * Returns fields present on a live schema but absent from the declared surface.
 * These are not errors — internal fields are allowed — but a new consumer-facing
 * field should be declared rather than left undocumented.
 */
export function undeclaredFields(surfaceKey: string, actualFields: readonly string[]): string[] {
  const surface = STABLE_EXTENSION_SURFACE[surfaceKey];
  if (!surface) throw new Error(`No declared surface for "${surfaceKey}".`);
  const declared = new Set([...surface.required, ...surface.optional]);
  return actualFields.filter((field) => !declared.has(field));
}
