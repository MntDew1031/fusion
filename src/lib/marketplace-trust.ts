import "server-only";

import { createPublicKey, verify as verifySignature } from "node:crypto";
import { z } from "zod";
import { extensionDigest, extensionKindSchema, extensionProvenanceSchema } from "@/lib/extension-governance";

/**
 * Marketplace distribution and signature trust for the 0.17 extensibility
 * deliverable, layered on the existing provenance and revocation substrate.
 *
 * Trust is operator-configured and fail-closed: with no configured publishers,
 * no marketplace package installs. A signature is only meaningful if it covers
 * the content, so the signed payload includes the manifest digest and the
 * digest is recomputed from the manifest before the signature is checked.
 */

export class MarketplaceTrustError extends Error {
  readonly status: number;
  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

/** Newlines are the field separator, so no field may contain one. */
const singleLine = (max: number) =>
  z
    .string()
    .trim()
    .min(1)
    .max(max)
    .refine((value) => !/[\r\n]/.test(value), { message: "Value must be a single line." });

export const marketplacePackageSchema = z.object({
  publisher: singleLine(120),
  name: singleLine(120),
  version: singleLine(64).regex(/^[0-9A-Za-z.+-]+$/, "Version must be pinnable."),
  kind: extensionKindSchema,
  manifest: z.unknown(),
  signature: z.string().trim().min(1).max(512),
});
export type MarketplacePackage = z.infer<typeof marketplacePackageSchema>;

export interface TrustedPublisher {
  readonly publisher: string;
  readonly publicKey: string;
}

/**
 * `FUSION_MARKETPLACE_PUBLISHERS` is a comma-separated list of
 * `publisher:base64Spki` entries. A malformed entry is dropped rather than
 * partially trusted.
 */
export function trustedPublishers(environment: NodeJS.ProcessEnv = process.env): TrustedPublisher[] {
  return (environment.FUSION_MARKETPLACE_PUBLISHERS ?? "")
    .split(",")
    .flatMap((entry) => {
      const separator = entry.indexOf(":");
      if (separator < 1) return [];
      const publisher = entry.slice(0, separator).trim();
      const publicKey = entry.slice(separator + 1).trim();
      return publisher && publicKey ? [{ publisher, publicKey }] : [];
    });
}

/**
 * `FUSION_MARKETPLACE_REVOKED` lists `publisher@version` pairs or bare content
 * digests that must never install, even with a valid signature. This is the
 * operator-side counterpart to per-owner revocation.
 */
function revokedEntries(environment: NodeJS.ProcessEnv = process.env) {
  return new Set(
    (environment.FUSION_MARKETPLACE_REVOKED ?? "")
      .split(",")
      .map((entry) => entry.trim().toLowerCase())
      .filter(Boolean),
  );
}

export function marketplaceTrustStatus(environment: NodeJS.ProcessEnv = process.env) {
  const publishers = trustedPublishers(environment);
  return {
    enabled: publishers.length > 0,
    publishers: publishers.map((entry) => entry.publisher),
    revokedEntries: [...revokedEntries(environment)],
  };
}

/**
 * The exact bytes a publisher signs. Including the digest is what binds the
 * signature to the manifest content; including the kind stops a signed skill
 * being installed as an MCP server.
 */
export function marketplaceSigningPayload(input: {
  publisher: string;
  name: string;
  version: string;
  kind: string;
  digest: string;
}) {
  return `fusion.marketplace/v1\n${input.publisher}\n${input.name}\n${input.version}\n${input.kind}\n${input.digest}`;
}

function publicKeyFor(publisher: string, environment: NodeJS.ProcessEnv) {
  const trusted = trustedPublishers(environment).find((entry) => entry.publisher === publisher);
  if (!trusted) {
    throw new MarketplaceTrustError(`Publisher ${publisher} is not trusted by this deployment.`, 403);
  }
  try {
    return createPublicKey({ key: Buffer.from(trusted.publicKey, "base64"), format: "der", type: "spki" });
  } catch {
    throw new MarketplaceTrustError(`The configured key for ${publisher} is not a usable public key.`, 500);
  }
}

/**
 * Verifies a marketplace package and returns the provenance to persist.
 * Throws on any failure; there is no partial trust.
 */
export function verifyMarketplacePackage(
  input: unknown,
  options: { environment?: NodeJS.ProcessEnv; installedAt?: string } = {},
) {
  const environment = options.environment ?? process.env;
  const publishers = trustedPublishers(environment);
  if (publishers.length === 0) {
    throw new MarketplaceTrustError("Marketplace installation is disabled until an operator configures trusted publishers.", 403);
  }

  const parsed = marketplacePackageSchema.parse(input);
  if (parsed.manifest === undefined || parsed.manifest === null) {
    throw new MarketplaceTrustError("A marketplace package must carry a manifest to sign over.");
  }

  // Recomputing the digest from the manifest is what makes the signature cover
  // the content rather than merely the metadata around it.
  const digest = extensionDigest(parsed.manifest);
  const revoked = revokedEntries(environment);
  if (revoked.has(digest.toLowerCase()) || revoked.has(`${parsed.publisher}@${parsed.version}`.toLowerCase())) {
    throw new MarketplaceTrustError(`${parsed.publisher}@${parsed.version} is revoked by this deployment.`, 403);
  }

  const payload = marketplaceSigningPayload({
    publisher: parsed.publisher,
    name: parsed.name,
    version: parsed.version,
    kind: parsed.kind,
    digest,
  });

  let signature: Buffer;
  try {
    signature = Buffer.from(parsed.signature, "base64");
  } catch {
    throw new MarketplaceTrustError("The package signature is not valid base64.");
  }
  if (signature.length === 0) throw new MarketplaceTrustError("The package signature is empty.");

  const key = publicKeyFor(parsed.publisher, environment);
  const valid = verifySignature(null, Buffer.from(payload, "utf8"), key, signature);
  if (!valid) {
    throw new MarketplaceTrustError("The package signature does not match its publisher and contents.", 403);
  }

  return {
    manifest: parsed.manifest,
    provenance: extensionProvenanceSchema.parse({
      source: "marketplace",
      publisher: parsed.publisher,
      version: parsed.version,
      digest,
      installedAt: options.installedAt ?? new Date().toISOString(),
    }),
  };
}

/**
 * Re-checks an already-installed marketplace extension at execution time. A
 * changed digest means the stored content no longer matches what was signed,
 * and a newly revoked publisher/version must stop running immediately.
 */
export function marketplaceInstallTrusted(
  provenance: unknown,
  currentValue: unknown,
  environment: NodeJS.ProcessEnv = process.env,
) {
  const parsed = extensionProvenanceSchema.safeParse(provenance);
  if (!parsed.success) return { trusted: false, reason: "Provenance is unreadable." };
  if (parsed.data.source !== "marketplace") return { trusted: true, reason: null };

  if (!trustedPublishers(environment).some((entry) => entry.publisher === parsed.data.publisher)) {
    return { trusted: false, reason: `Publisher ${parsed.data.publisher} is no longer trusted.` };
  }
  const revoked = revokedEntries(environment);
  if (revoked.has(parsed.data.digest.toLowerCase()) || revoked.has(`${parsed.data.publisher}@${parsed.data.version}`.toLowerCase())) {
    return { trusted: false, reason: `${parsed.data.publisher}@${parsed.data.version} is revoked.` };
  }
  if (extensionDigest(currentValue) !== parsed.data.digest) {
    return { trusted: false, reason: "Installed content no longer matches its signed digest." };
  }
  return { trusted: true, reason: null };
}
