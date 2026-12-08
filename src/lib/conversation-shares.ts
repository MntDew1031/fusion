import "server-only";

import {
  createHash,
  randomBytes,
  randomUUID,
  timingSafeEqual,
} from "node:crypto";
import { mkdir, readFile, rename, unlink, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring, EncryptionKeyringConfigurationError } from "@/lib/encryption-keyring";
import { PORTABLE_CONVERSATION_LIMIT_BYTES, portableConversationSchema, type PortableConversation } from "@/lib/conversation-portability";
import { sanitizeNativeShareText } from "./native-share-snapshot";
import { shareEnabled } from "./share-feature";

export const CONVERSATION_SHARE_LIMIT = 24;
export const conversationShareExpirationSchema = z.enum(["hour", "day", "week", "month"]);

const shareIdSchema = z.string().uuid();
const shareTokenSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/);
const tokenHashSchema = z.string().regex(/^[a-f0-9]{64}$/);

const conversationShareRecordSchema = z.object({
  version: z.literal(1),
  source: z.literal("native").optional(),
  id: shareIdSchema,
  ownerId: z.string().min(1).max(200),
  token: shareTokenSchema,
  tokenHash: tokenHashSchema,
  threadId: z.string().min(1).max(160),
  title: z.string().min(1).max(160),
  createdAt: z.string().datetime(),
  updatedAt: z.string().datetime(),
  expiresAt: z.string().datetime(),
  conversation: portableConversationSchema,
});

const ownerShareEntrySchema = conversationShareRecordSchema.pick({
  source: true,
  id: true,
  tokenHash: true,
  threadId: true,
  title: true,
  createdAt: true,
  updatedAt: true,
  expiresAt: true,
});

const ownerShareCatalogSchema = z.object({
  version: z.literal(1),
  shares: z.array(ownerShareEntrySchema).max(CONVERSATION_SHARE_LIMIT),
});

export type ConversationShareExpiration = z.infer<typeof conversationShareExpirationSchema>;
export type ConversationShareRecord = z.infer<typeof conversationShareRecordSchema>;
export type ConversationShareSummary = {
  id: string;
  threadId: string;
  title: string;
  createdAt: string;
  updatedAt: string;
  expiresAt: string;
  viewerPath: string;
};

export class ConversationShareError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

// shortcut: process-local serialization; use a shared lock before deploying multiple writers.
const ownerLocks = new Map<string, Promise<void>>();

async function withOwnerLock<T>(ownerId: string, operation: () => Promise<T>): Promise<T> {
  const key = ownerCatalogPath(ownerId);
  const previous = ownerLocks.get(key) ?? Promise.resolve();
  let release!: () => void;
  const current = new Promise<void>((resolve) => { release = resolve; });
  ownerLocks.set(key, current);
  await previous;
  try {
    return await operation();
  } finally {
    release();
    if (ownerLocks.get(key) === current) ownerLocks.delete(key);
  }
}

function rootPath() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_CHAT_SHARE_DATA_ROOT ??
      (process.env.NODE_ENV === "production"
        ? "/data/chat-shares"
        : path.join(process.cwd(), ".fusion-data/chat-shares")),
  );
}

function ownerCatalogPath(ownerId: string, source?: "native") {
  const ownerHash = createHash("sha256").update(ownerId).digest("hex");
  return path.join(rootPath(), source === "native" ? "native-owners" : "owners", `${ownerHash}.json`);
}

function tokenHash(token: string) {
  return createHash("sha256").update(token).digest("hex");
}

function tokenRecordPath(hash: string, source?: "native") {
  return path.join(rootPath(), source === "native" ? "native-tokens" : "tokens", `${tokenHashSchema.parse(hash)}.json`);
}

function encrypt(value: unknown) {
  try { return encryptWithKeyring("conversation-shares", value); }
  catch (error) {
    if (error instanceof EncryptionKeyringConfigurationError) throw new ConversationShareError(error.message, 503);
    throw error;
  }
}
function decrypt(value: unknown) {
  try { return decryptWithKeyring("conversation-shares", value).plaintext; }
  catch (error) {
    if (error instanceof EncryptionKeyringConfigurationError) throw new ConversationShareError(error.message, 503);
    throw error;
  }
}

async function atomicEncryptedWrite(target: string, value: unknown) {
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encrypt(value)), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
}

async function readOwnerCatalog(ownerId: string, source?: "native") {
  try {
    const raw = JSON.parse(await readFile(ownerCatalogPath(ownerId, source), "utf8")) as unknown;
    return ownerShareCatalogSchema.parse(JSON.parse(decrypt(raw)));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return { version: 1 as const, shares: [] };
    throw error;
  }
}

async function writeOwnerCatalog(ownerId: string, shares: z.infer<typeof ownerShareEntrySchema>[], source?: "native") {
  await atomicEncryptedWrite(ownerCatalogPath(ownerId, source), ownerShareCatalogSchema.parse({ version: 1, shares }));
}

async function readTokenRecordByHash(hash: string, source?: "native") {
  try {
    const raw = JSON.parse(await readFile(tokenRecordPath(hash, source), "utf8")) as unknown;
    return conversationShareRecordSchema.parse(JSON.parse(decrypt(raw)));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      throw new ConversationShareError("Shared conversation not found.", 404);
    }
    throw error;
  }
}

function expirationDate(expiration: ConversationShareExpiration, now = Date.now()) {
  const duration = {
    hour: 60 * 60 * 1_000,
    day: 24 * 60 * 60 * 1_000,
    week: 7 * 24 * 60 * 60 * 1_000,
    month: 30 * 24 * 60 * 60 * 1_000,
  }[expiration];
  return new Date(now + duration).toISOString();
}

function expired(expiresAt: string, now = Date.now()) {
  return Date.parse(expiresAt) <= now;
}

function summary(record: ConversationShareRecord): ConversationShareSummary {
  return {
    id: record.id,
    threadId: record.threadId,
    title: record.title,
    createdAt: record.createdAt,
    updatedAt: record.updatedAt,
    expiresAt: record.expiresAt,
    viewerPath: `/share/${record.token}`,
  };
}

async function removeTokenFile(hash: string, source?: "native") {
  await unlink(tokenRecordPath(hash, source)).catch((error: NodeJS.ErrnoException) => {
    if (error.code !== "ENOENT") throw error;
  });
}

async function activeOwnerCatalog(ownerId: string, source?: "native") {
  const catalog = await readOwnerCatalog(ownerId, source);
  const active: z.infer<typeof ownerShareEntrySchema>[] = [];
  for (const share of catalog.shares) {
    if (expired(share.expiresAt)) {
      await removeTokenFile(share.tokenHash, source);
      continue;
    }
    try {
      const record = await readTokenRecordByHash(share.tokenHash, source);
      if (record.ownerId !== ownerId || record.source !== source) throw new ConversationShareError("Conversation share not found.", 404);
      active.push(share);
    } catch (error) {
      // Revocation deletes the token first, so a failed catalog write is repairable.
      if (!(error instanceof ConversationShareError && error.status === 404)) throw error;
    }
  }
  if (active.length !== catalog.shares.length) await writeOwnerCatalog(ownerId, active, source);
  return active;
}

export async function listConversationShares(ownerId: string, threadId?: string) {
  return withOwnerLock(ownerId, () => listOwnerShares(ownerId, undefined, threadId));
}

export async function listNativeConversationShares(ownerId: string) {
  return withOwnerLock(ownerId, () => listOwnerShares(ownerId, "native"));
}

async function listOwnerShares(ownerId: string, source?: "native", threadId?: string) {
  const shares = await activeOwnerCatalog(ownerId, source);
  const selected = shares.filter((share) => share.source === source && (!threadId || share.threadId === threadId));
  const records = await Promise.all(selected.map((share) => readTokenRecordByHash(share.tokenHash, source)));
  return records.map(summary).sort((left, right) => right.updatedAt.localeCompare(left.updatedAt));
}

export async function createConversationShare(
  ownerId: string,
  conversation: PortableConversation,
  expiration: ConversationShareExpiration,
) {
  return withOwnerLock(ownerId, () => createOwnerShare(ownerId, conversation, expiration));
}

export const nativeShareInputSchema = z.object({
  threadId: z.string().uuid(),
  title: z.string().trim().min(1).max(160),
  messages: z.array(z.object({
    role: z.enum(["user", "assistant"]),
    text: z.string().min(1).max(PORTABLE_CONVERSATION_LIMIT_BYTES),
  }).strict()).min(1).max(2_000),
  expiration: conversationShareExpirationSchema,
}).strict();

export async function createNativeConversationShare(
  ownerId: string,
  input: {
    threadId: string;
    title: string;
    messages: { role: "user" | "assistant"; text: string }[];
    expiration: ConversationShareExpiration;
  },
) {
  const selected = nativeShareInputSchema.parse(input);
  if (Buffer.byteLength(JSON.stringify(selected), "utf8") > PORTABLE_CONVERSATION_LIMIT_BYTES) {
    throw new ConversationShareError("The selected messages exceed the 512 KB share limit.", 413);
  }
  const now = new Date().toISOString();
  const conversation = portableConversationSchema.parse({
    schema: "fusion.conversation",
    version: 1,
    threadId: randomUUID(),
    title: sanitizeNativeShareText(selected.title).slice(0, 160),
    sourceUpdatedAt: now,
    exportedAt: now,
    messages: selected.messages.map((message) => ({
      id: randomUUID(),
      role: message.role,
      text: sanitizeNativeShareText(message.text),
      attachments: [],
      omittedToolActivity: 0,
    })),
  });
  if (Buffer.byteLength(JSON.stringify(conversation), "utf8") > PORTABLE_CONVERSATION_LIMIT_BYTES) {
    throw new ConversationShareError("The selected messages exceed the 512 KB share limit.", 413);
  }
  return withOwnerLock(ownerId, () => createOwnerShare(ownerId, conversation, selected.expiration, "native", selected.threadId));
}

async function createOwnerShare(
  ownerId: string,
  conversation: PortableConversation,
  expiration: ConversationShareExpiration,
  source?: "native",
  threadId = conversation.threadId,
) {
  const safeExpiration = conversationShareExpirationSchema.parse(expiration);
  const shares = await activeOwnerCatalog(ownerId, source);
  const otherShares = await activeOwnerCatalog(ownerId, source === "native" ? undefined : "native");
  if (shares.length + otherShares.length >= CONVERSATION_SHARE_LIMIT) {
    throw new ConversationShareError(`Each Fusion identity can keep up to ${CONVERSATION_SHARE_LIMIT} active conversation links.`, 409);
  }
  if (shares.some((share) => share.threadId === threadId && share.source === source)) {
    throw new ConversationShareError("This conversation already has an active share link.", 409);
  }
  const token = randomBytes(32).toString("base64url");
  const hash = tokenHash(token);
  const now = new Date().toISOString();
  const record = conversationShareRecordSchema.parse({
    version: 1,
    source,
    id: randomUUID(),
    ownerId,
    token,
    tokenHash: hash,
    threadId,
    title: conversation.title,
    createdAt: now,
    updatedAt: now,
    expiresAt: expirationDate(safeExpiration),
    conversation,
  });
  await atomicEncryptedWrite(tokenRecordPath(hash, source), record);
  try {
    await writeOwnerCatalog(ownerId, [...shares, ownerShareEntrySchema.parse(record)], source);
  } catch (error) {
    await removeTokenFile(hash, source);
    throw error;
  }
  return summary(record);
}

export async function refreshConversationShare(
  ownerId: string,
  id: string,
  conversation: PortableConversation,
  expiration: ConversationShareExpiration,
) {
  return withOwnerLock(ownerId, async () => {
    const safeId = shareIdSchema.parse(id);
    const safeExpiration = conversationShareExpirationSchema.parse(expiration);
    const shares = await activeOwnerCatalog(ownerId);
    const index = shares.findIndex((share) => !share.source && share.id === safeId && share.threadId === conversation.threadId);
    if (index < 0) throw new ConversationShareError("Conversation share not found.", 404);
    const current = await readTokenRecordByHash(shares[index].tokenHash);
    if (current.ownerId !== ownerId || current.source) throw new ConversationShareError("Conversation share not found.", 404);
    const record = conversationShareRecordSchema.parse({
      ...current,
      title: conversation.title,
      updatedAt: new Date().toISOString(),
      expiresAt: expirationDate(safeExpiration),
      conversation,
    });
    await atomicEncryptedWrite(tokenRecordPath(record.tokenHash), record);
    const next = [...shares];
    next[index] = ownerShareEntrySchema.parse(record);
    await writeOwnerCatalog(ownerId, next);
    return summary(record);
  });
}

export async function revokeConversationShare(ownerId: string, id: string) {
  return withOwnerLock(ownerId, () => revokeOwnerShare(ownerId, id));
}

export async function revokeNativeConversationShare(ownerId: string, id: string) {
  return withOwnerLock(ownerId, () => revokeOwnerShare(ownerId, id, "native"));
}

async function revokeOwnerShare(ownerId: string, id: string, source?: "native") {
  const safeId = shareIdSchema.parse(id);
  const shares = await activeOwnerCatalog(ownerId, source);
  const target = shares.find((share) => share.id === safeId && share.source === source);
  if (!target) throw new ConversationShareError("Conversation share not found.", 404);
  const record = await readTokenRecordByHash(target.tokenHash, source);
  if (record.ownerId !== ownerId || record.source !== source) throw new ConversationShareError("Conversation share not found.", 404);
  // Remove the capability record first. A catalog write failure may leave a
  // stale owner entry, but it must never leave a revoked link readable.
  await removeTokenFile(target.tokenHash, source);
  await writeOwnerCatalog(ownerId, shares.filter((share) => share.id !== safeId), source);
}

export async function readSharedConversation(tokenInput: string) {
  const token = shareTokenSchema.parse(tokenInput);
  const hash = tokenHash(token);
  let record: ConversationShareRecord;
  try {
    record = await readTokenRecordByHash(hash);
  } catch (error) {
    if (!(error instanceof ConversationShareError && error.status === 404 && shareEnabled())) throw error;
    record = await readTokenRecordByHash(hash, "native");
  }
  if (record.source === "native" && !shareEnabled()) {
    throw new ConversationShareError("Shared conversation not found.", 404);
  }
  const supplied = Buffer.from(token);
  const stored = Buffer.from(record.token);
  if (supplied.length !== stored.length || !timingSafeEqual(supplied, stored) || record.tokenHash !== hash || expired(record.expiresAt)) {
    throw new ConversationShareError("Shared conversation not found.", 404);
  }
  return record;
}
