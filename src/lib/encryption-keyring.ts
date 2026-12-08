import "server-only";
import { createCipheriv, createDecipheriv, createHash, randomBytes } from "node:crypto";
import { z } from "zod";

const keyIdSchema = z.string().min(1).max(64).regex(/^[A-Za-z0-9._-]+$/);
export const encryptedEnvelopeSchema = z.object({ version: z.literal(2), keyId: keyIdSchema, iv: z.string(), tag: z.string(), ciphertext: z.string() });
const legacyEnvelopeSchema = z.object({ version: z.literal(1), iv: z.string(), tag: z.string(), ciphertext: z.string() });
export type EncryptedEnvelope = z.infer<typeof encryptedEnvelopeSchema>;
export class EncryptionKeyringConfigurationError extends Error {}

function secretEntries() {
  const currentId = process.env.FUSION_ENCRYPTION_KEY_ID ?? "primary";
  const currentSecret = process.env.FUSION_CONNECTION_SECRET ?? process.env.WORKOS_COOKIE_PASSWORD;
  if (!currentSecret || currentSecret.length < 32) {
    throw new EncryptionKeyringConfigurationError("Encrypted storage requires a current secret of at least 32 characters.");
  }
  const entries = [{ id: currentId, secret: currentSecret }];
  const previous = process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS ?? "";
  if (previous) {
    for (const entry of previous.split(",")) {
      const separator = entry.indexOf(":");
      if (separator < 1) throw new EncryptionKeyringConfigurationError("Encrypted storage has a malformed previous key entry.");
      entries.push({ id: entry.slice(0, separator), secret: entry.slice(separator + 1) });
    }
  }
  const ids = new Set<string>();
  for (const entry of entries) {
    if (!keyIdSchema.safeParse(entry.id).success || ids.has(entry.id) || entry.secret.length < 32) {
      throw new EncryptionKeyringConfigurationError("Encrypted storage requires unique valid key IDs and secrets of at least 32 characters.");
    }
    ids.add(entry.id);
  }
  return entries;
}

function derive(purpose: string, secret: string) {
  return createHash("sha256").update(`fusion/keyring/${purpose}/v1\0`).update(secret).digest();
}

export function encryptionKeyringStatus() {
  const entries = secretEntries();
  return { currentKeyId: entries[0].id, readableKeyIds: entries.map((entry) => entry.id), previousKeyCount: entries.length - 1 };
}

export function currentKeyringSigningKey(purpose: string) {
  return derive(purpose, secretEntries()[0].secret);
}

export function encryptWithKeyring(purpose: string, value: unknown): EncryptedEnvelope {
  const [current] = secretEntries();
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", derive(purpose, current.secret), iv);
  const ciphertext = Buffer.concat([cipher.update(JSON.stringify(value), "utf8"), cipher.final()]);
  return encryptedEnvelopeSchema.parse({ version: 2, keyId: current.id, iv: iv.toString("base64"), tag: cipher.getAuthTag().toString("base64"), ciphertext: ciphertext.toString("base64") });
}

function decryptWith(value: { iv: string; tag: string; ciphertext: string }, key: Buffer) {
  const iv = Buffer.from(value.iv, "base64");
  const tag = Buffer.from(value.tag, "base64");
  if (iv.length !== 12 || tag.length !== 16) throw new Error("Encrypted data has an invalid authentication envelope.");
  const decipher = createDecipheriv("aes-256-gcm", key, iv);
  decipher.setAuthTag(tag);
  return Buffer.concat([decipher.update(Buffer.from(value.ciphertext, "base64")), decipher.final()]).toString("utf8");
}

// Only these stores used the pre-keyring derivation in released data.
const legacyModulePurposes = new Set(["artifact-citations", "conversation-shares", "browser-audit"]);

export function decryptWithKeyring(purpose: string, value: unknown) {
  const modern = encryptedEnvelopeSchema.safeParse(value);
  const entries = secretEntries();
  if (modern.success) {
    const selected = entries.find((entry) => entry.id === modern.data.keyId);
    if (!selected) throw new Error(`Encrypted data requires unavailable key ${modern.data.keyId}.`);
    return { plaintext: decryptWith(modern.data, derive(purpose, selected.secret)), keyId: selected.id, needsRotation: selected.id !== entries[0].id };
  }
  const legacy = legacyEnvelopeSchema.parse(value);
  for (const entry of entries) {
    const keys = [derive(purpose, entry.secret)];
    if (legacyModulePurposes.has(purpose)) keys.push(createHash("sha256").update(`fusion/${purpose}/v1\0`).update(entry.secret).digest());
    for (const key of keys) {
      try {
        return { plaintext: decryptWith(legacy, key), keyId: entry.id, needsRotation: true };
      } catch { /* Legacy envelopes have no key ID; try the next allowed key. */ }
    }
  }
  throw new Error("Encrypted data could not be decrypted with the configured keyring.");
}
