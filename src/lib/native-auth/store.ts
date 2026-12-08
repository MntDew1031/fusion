import "server-only";
import { createClient, type Client, type InStatement } from "@libsql/client";
import { randomUUID } from "node:crypto";
import { z } from "zod";
import { encryptWithKeyring, decryptWithKeyring } from "@/lib/encryption-keyring";
import { NATIVE_CALLBACKS, NATIVE_CAPABILITIES, nativeClientSchema, nativeIdentitySchema, startRequestSchema, exchangeRequestSchema, refreshRequestSchema, cancelRequestSchema, type NativeIdentity, type NativeIdentityValidator } from "./contracts";
import { NativeAuthError } from "./errors";
import { challengeFor, equalSecret, nativeOwnerId, randomOpaque, sha256 } from "./crypto";
import { canonicalIssuer, parseNative } from "./http";
import { nativeDisplayName } from "./text";
import { nativeScopeEnabled, serializeNativeScopes, storedNativeScopeSchema, storedNativeScopes, type NativeScope } from "./scopes";

const TRANSACTION_MS = 300_000;
const CODE_MS = 60_000;
const SESSION_MS = 900_000;
const scopeSchema = storedNativeScopeSchema;
const txRowSchema = z.object({
  id: z.string().uuid(), issuer: z.string(), state: z.string(), challenge: z.string(),
  expires_at: z.number(), retain_until: z.number(), status: z.enum(["pending", "authorized", "consumed", "cancelled"]),
  consent_hash: z.string().nullable(), identity: z.string().nullable(), code_hash: z.string().nullable(),
  code_expires_at: z.number().nullable(), session_id: z.string().uuid().nullable(),
  scope: scopeSchema, consented_scope: scopeSchema, client: nativeClientSchema,
});
const sessionRowSchema = z.object({ id: z.string().uuid(), issuer: z.string(), token_hash: z.string(), owner_id: z.string(), identity: z.string(), expires_at: z.number(), revoked_at: z.number().nullable(), scope: scopeSchema });
const refreshRowSchema = sessionRowSchema.extend({ refresh_expires_at: z.number(), consumed_at: z.number().nullable() });
type TxRow = z.infer<typeof txRowSchema>;
type SessionRow = z.infer<typeof sessionRowSchema>;
type Executor = Pick<Client, "execute">;
export interface NativeStoreOptions { url: string; issuer: string; now?: () => number; }

function encryptedIdentity(identity: NativeIdentity) { return JSON.stringify(encryptWithKeyring("native-auth-identity-v1", nativeIdentitySchema.parse(identity))); }
function identityFrom(value: string | null): NativeIdentity {
  if (!value) throw new NativeAuthError("invalid_grant");
  return nativeIdentitySchema.parse(JSON.parse(decryptWithKeyring("native-auth-identity-v1", JSON.parse(value)).plaintext));
}
function sameAuthority(first: NativeIdentity, second: NativeIdentity) {
  return first.user.id === second.user.id && first.workosSessionId === second.workosSessionId && first.organizationId === second.organizationId && JSON.stringify(first.grant) === JSON.stringify(second.grant);
}
function consentHash(nonce: string, scope: z.infer<typeof scopeSchema>) {
  return sha256(scope ? `${scope}\0${nonce}` : nonce);
}
function sessionResponse(issuer: string, id: string, expiresAt: number, identity: NativeIdentity, scope: z.infer<typeof scopeSchema> = null) {
  const displayName = nativeDisplayName([identity.user.firstName, identity.user.lastName], identity.user.email);
  return { protocolVersion: 1 as const, issuer, sessionId: id, account: { ownerId: nativeOwnerId(identity.user.id), displayName, email: identity.user.email, organizationId: identity.organizationId }, expiresAt: new Date(expiresAt).toISOString(), capabilities: [...NATIVE_CAPABILITIES, ...storedNativeScopes(scope)] };
}

/** One authoritative SQLite database; file: mode is only supported on a local filesystem with working locks. */
export class NativeAuthStore {
  private url: string;
  private closed = false;
  private reader: Client;
  private issuer: string;
  private now: () => number;
  private constructor(options: NativeStoreOptions) {
    this.issuer = canonicalIssuer(options.issuer);
    this.now = options.now ?? Date.now;
    this.url = options.url;
    this.reader = this.connection();
  }
  static async open(options: NativeStoreOptions) {
    const store = new NativeAuthStore(options);
    try { await store.initialize(); return store; } catch (error) { await store.close(); throw error; }
  }
  async close() {
    if (this.closed) return;
    this.closed = true;
    this.reader.close();
  }
  private connection() {
    if (this.closed) throw new NativeAuthError("backend_unavailable");
    return createClient({ url: this.url, timeout: 0 });
  }
  private async query(statement: InStatement) {
    if (this.closed) throw new NativeAuthError("backend_unavailable");
    return this.reader.execute(statement);
  }
  private async write<T>(operation: (transaction: Executor) => Promise<T>): Promise<T> {
    // The installed file driver retains a stale read snapshot after failed BEGIN.
    // Own the physical connection for exactly one transaction and discard it on
    // every path. Never reuse a SQLITE_BUSY connection for a revocation read.
    // Explicit transaction statements also keep connection.close() responsible
    // for the handle (the driver's interactive transaction detaches that handle).
    const deadline = Date.now() + 2000;
    while (true) {
      const connection = this.connection();
      try {
        try { await connection.execute("BEGIN IMMEDIATE"); } catch (error) {
          if ((error as { code?: string }).code === "SQLITE_BUSY" && Date.now() < deadline) {
            connection.close();
            await new Promise((resolve) => setTimeout(resolve, 10));
            continue;
          }
          throw error;
        }
        const result = await operation(connection);
        await connection.execute("COMMIT");
        return result;
      } catch (error) {
        await connection.execute("ROLLBACK").catch(() => undefined);
        throw error;
      } finally { connection.close(); }
    }
  }
  private async initialize() {
    // Leave an existing WAL database in its current mode while other stores use it.
    if ((await this.query("PRAGMA journal_mode")).rows[0]?.journal_mode !== "wal") {
      if ((await this.query("PRAGMA journal_mode = WAL")).rows[0]?.journal_mode !== "wal") throw new NativeAuthError("backend_unavailable");
    }
    await this.write(async (tx) => {
      const version = (await tx.execute("PRAGMA user_version")).rows[0]?.user_version;
      if (version !== 0 && version !== 1) throw new NativeAuthError("backend_unavailable");
      if (version === 0) {
        await tx.execute("CREATE TABLE native_transactions (id TEXT PRIMARY KEY, issuer TEXT NOT NULL, state TEXT NOT NULL, challenge TEXT NOT NULL, expires_at INTEGER NOT NULL, retain_until INTEGER NOT NULL, status TEXT NOT NULL, consent_hash TEXT, identity TEXT, code_hash TEXT UNIQUE, code_expires_at INTEGER, session_id TEXT)");
        await tx.execute("CREATE TABLE native_sessions (id TEXT PRIMARY KEY, issuer TEXT NOT NULL, token_hash TEXT NOT NULL UNIQUE, owner_id TEXT NOT NULL, identity TEXT NOT NULL, expires_at INTEGER NOT NULL, revoked_at INTEGER)");
        await tx.execute("CREATE INDEX native_session_owner ON native_sessions(owner_id, expires_at)");
        await tx.execute("CREATE TABLE native_admission (key TEXT PRIMARY KEY, count INTEGER NOT NULL, expires_at INTEGER NOT NULL)");
        await tx.execute("PRAGMA user_version = 1");
      }
      // Also detect corrupt/missing tables in a supposedly current database.
      await tx.execute("SELECT id FROM native_transactions LIMIT 1");
      await tx.execute("SELECT id FROM native_sessions LIMIT 1");
      await tx.execute("SELECT key FROM native_admission LIMIT 1");
      // Check and add each nullable column under the same write lock, without changing schema 1.
      for (const [table, additions] of [["native_transactions", ["scope", "consented_scope"]], ["native_sessions", ["scope"]]] as const) {
        const columns = (await tx.execute(`PRAGMA table_info(${table})`)).rows;
        for (const column of additions) if (!columns.some(({ name }) => name === column)) await tx.execute(`ALTER TABLE ${table} ADD COLUMN ${column} TEXT`);
      }
      // Additive: existing rows and older deployments' inserts read as the Mac client.
      const transactionColumns = (await tx.execute("PRAGMA table_info(native_transactions)")).rows;
      if (!transactionColumns.some(({ name }) => name === "client")) await tx.execute("ALTER TABLE native_transactions ADD COLUMN client TEXT NOT NULL DEFAULT 'macos'");
      // Additive to schema 1: the 0.18.0 rollback can still read/revoke existing sessions.
      await tx.execute("CREATE TABLE IF NOT EXISTS native_refresh_grants (token_hash TEXT PRIMARY KEY, session_id TEXT NOT NULL, access_hash TEXT NOT NULL, expires_at INTEGER NOT NULL, consumed_at INTEGER)");
      await tx.execute("CREATE INDEX IF NOT EXISTS native_refresh_session ON native_refresh_grants(session_id, expires_at)");
      await tx.execute("CREATE INDEX IF NOT EXISTS native_refresh_access ON native_refresh_grants(access_hash)");
    });
    // Attach the store's reader to the WAL so closing a writer cannot remove live sidecars.
    await this.query("SELECT id FROM native_sessions LIMIT 1");
  }
  private async transactionRow(id: string, executor?: Executor): Promise<TxRow> {
    const statement = { sql: "SELECT * FROM native_transactions WHERE id = ? AND issuer = ?", args: [id, this.issuer] };
    const row = (await (executor ? executor.execute(statement) : this.query(statement))).rows[0];
    if (!row) throw new NativeAuthError("invalid_grant");
    return txRowSchema.parse(row);
  }
  private async sessionRow(tokenHash: string, executor?: Executor): Promise<SessionRow> {
    const statement = { sql: "SELECT * FROM native_sessions WHERE token_hash = ? AND issuer = ?", args: [tokenHash, this.issuer] };
    const row = (await (executor ? executor.execute(statement) : this.query(statement))).rows[0];
    if (!row) throw new NativeAuthError("session_revoked");
    return sessionRowSchema.parse(row);
  }
  private pending(row: TxRow) {
    if (row.status !== "pending") throw new NativeAuthError("consent_used");
    if (row.expires_at <= this.now()) throw new NativeAuthError("session_expired");
  }
  private async prune(tx: Executor) {
    const now = this.now();
    await tx.execute({ sql: "DELETE FROM native_transactions WHERE retain_until <= ?", args: [now] });
    await tx.execute({ sql: "DELETE FROM native_refresh_grants WHERE expires_at <= ?", args: [now] });
    await tx.execute({ sql: "DELETE FROM native_sessions WHERE expires_at <= ? AND NOT EXISTS (SELECT 1 FROM native_refresh_grants WHERE session_id = native_sessions.id AND consumed_at IS NULL AND expires_at > ?)", args: [now, now] });
    await tx.execute("DELETE FROM native_refresh_grants WHERE NOT EXISTS (SELECT 1 FROM native_sessions WHERE id = native_refresh_grants.session_id)");
    await tx.execute({ sql: "DELETE FROM native_admission WHERE expires_at <= ?", args: [now] });
  }
  private async budget(tx: Executor, key: string, limit: number) {
    const now = this.now();
    const current = (await tx.execute({ sql: "SELECT count, expires_at FROM native_admission WHERE key = ?", args: [key] })).rows[0];
    const count = current && Number(current.expires_at) > now ? Number(current.count) : 0;
    if (count >= limit) throw new NativeAuthError("rate_limited");
    const expires = current && Number(current.expires_at) > now ? Number(current.expires_at) : now + 60_000;
    await tx.execute({ sql: "INSERT INTO native_admission(key, count, expires_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET count = excluded.count, expires_at = excluded.expires_at", args: [key, count + 1, expires] });
  }
  async start(value: unknown) {
    const input = parseNative(startRequestSchema, value);
    const scopes = input.scopes ?? (input.scope ? [input.scope] : []);
    if (!scopes.every(nativeScopeEnabled)) throw new NativeAuthError("access_denied");
    return this.write(async (tx) => {
      await this.prune(tx);
      // Shared budgets are a best-effort bound, not an attacker-resistant per-IP quota.
      // No forwarding header is treated as a verified network peer.
      await this.budget(tx, "start:global", 30);
      await this.budget(tx, `start:challenge:${sha256(input.codeChallenge)}`, 3);
      const count = Number((await tx.execute("SELECT COUNT(*) AS count FROM native_transactions WHERE status IN ('pending', 'authorized')")).rows[0]?.count);
      if (count >= 256) throw new NativeAuthError("rate_limited");
      const id = randomUUID(); const expiresAt = this.now() + TRANSACTION_MS;
      await tx.execute({ sql: "INSERT INTO native_transactions (id, issuer, state, challenge, expires_at, retain_until, status, scope, client) VALUES (?, ?, ?, ?, ?, ?, 'pending', ?, ?)", args: [id, this.issuer, input.state, input.codeChallenge, expiresAt, expiresAt, serializeNativeScopes(scopes), input.client ?? "macos"] });
      const authorizationUrl = new URL("/native/auth/authorize", this.issuer); authorizationUrl.searchParams.set("transactionId", id);
      return { protocolVersion: 1 as const, issuer: this.issuer, transactionId: id, authorizationUrl: authorizationUrl.toString(), expiresAt: new Date(expiresAt).toISOString() };
    });
  }
  async prepareConsent(transactionId: string, value: NativeIdentity) {
    const identity = nativeIdentitySchema.parse(value);
    if (identity.workosSessionExpiresAt <= this.now()) throw new NativeAuthError("session_expired");
    return this.write(async (tx) => {
      const row = await this.transactionRow(transactionId, tx); this.pending(row);
      if (!storedNativeScopes(row.scope).every(nativeScopeEnabled)) throw new NativeAuthError("access_denied");
      await this.budget(tx, `consent:${sha256(identity.user.id)}`, 15);
      const nonce = randomOpaque();
      await tx.execute({ sql: "UPDATE native_transactions SET consent_hash = ?, identity = ? WHERE id = ?", args: [consentHash(nonce, row.scope), encryptedIdentity(identity), row.id] });
      return { transactionId: row.id, nonce, account: sessionResponse(this.issuer, row.id, row.expires_at, identity).account, scope: row.scope, scopes: storedNativeScopes(row.scope), client: row.client };
    });
  }
  async authorize(transactionId: string, nonce: string, value: NativeIdentity, approved: boolean) {
    const identity = nativeIdentitySchema.parse(value);
    return this.write(async (tx) => {
      const row = await this.transactionRow(transactionId, tx); this.pending(row);
      if (approved && !storedNativeScopes(row.scope).every(nativeScopeEnabled)) throw new NativeAuthError("access_denied");
      if (!row.consent_hash || !equalSecret(row.consent_hash, consentHash(nonce, row.scope)) || !sameAuthority(identityFrom(row.identity), identity)) throw new NativeAuthError("invalid_grant");
      if (identity.workosSessionExpiresAt <= this.now()) throw new NativeAuthError("session_expired");
      const callback = new URL(NATIVE_CALLBACKS[row.client]);
      callback.searchParams.set("transactionId", row.id); callback.searchParams.set("state", row.state); callback.searchParams.set("issuer", this.issuer);
      if (!approved) {
        await tx.execute({ sql: "UPDATE native_transactions SET status = 'cancelled', consent_hash = NULL, identity = NULL WHERE id = ?", args: [row.id] });
        callback.searchParams.set("error", "access_denied");
      } else {
        const code = randomOpaque();
        await tx.execute({ sql: "UPDATE native_transactions SET status = 'authorized', consent_hash = NULL, identity = ?, code_hash = ?, code_expires_at = ?, consented_scope = ? WHERE id = ?", args: [encryptedIdentity(identity), sha256(code), Math.min(this.now() + CODE_MS, row.expires_at), row.scope, row.id] });
        callback.searchParams.set("code", code);
      }
      return callback.toString();
    });
  }
  private checkExchange(row: TxRow, code: string, verifier: string) {
    if (row.status !== "authorized" || row.expires_at <= this.now() || !row.code_expires_at || row.code_expires_at <= this.now() || !row.code_hash || !equalSecret(row.code_hash, sha256(code)) || !equalSecret(row.challenge, challengeFor(verifier))) throw new NativeAuthError("invalid_grant");
    if (row.scope !== row.consented_scope || !storedNativeScopes(row.scope).every(nativeScopeEnabled)) throw new NativeAuthError("access_denied");
  }
  async exchange(value: unknown, validate: NativeIdentityValidator, refreshSupported = false, workosRefreshWindow = false) {
    const input = parseNative(exchangeRequestSchema, value);
    const before = await this.transactionRow(input.transactionId); this.checkExchange(before, input.code, input.codeVerifier);
    const original = identityFrom(before.identity); const identity = nativeIdentitySchema.parse(await validate(original));
    if (!sameAuthority(original, identity)) throw new NativeAuthError("access_denied");
    return this.write(async (tx) => {
      const row = await this.transactionRow(input.transactionId, tx); this.checkExchange(row, input.code, input.codeVerifier);
      const now = this.now(); const expiresAt = Math.min(now + SESSION_MS, identity.workosSessionExpiresAt);
      if (expiresAt <= now) throw new NativeAuthError("session_expired");
      const ownerId = nativeOwnerId(identity.user.id);
      const active = "revoked_at IS NULL AND (expires_at > ? OR EXISTS (SELECT 1 FROM native_refresh_grants WHERE session_id = native_sessions.id AND consumed_at IS NULL AND expires_at > ?))";
      const total = Number((await tx.execute({ sql: `SELECT COUNT(*) AS count FROM native_sessions WHERE ${active}`, args: [now, now] })).rows[0]?.count);
      const owned = Number((await tx.execute({ sql: `SELECT COUNT(*) AS count FROM native_sessions WHERE owner_id = ? AND ${active}`, args: [ownerId, now, now] })).rows[0]?.count);
      if (total >= 2048 || owned >= 8) throw new NativeAuthError("rate_limited");
      const id = randomUUID(); const accessToken = `fna1_${randomOpaque()}`;
      await tx.execute({ sql: "INSERT INTO native_sessions(id, issuer, token_hash, owner_id, identity, expires_at, scope) VALUES (?, ?, ?, ?, ?, ?, ?)", args: [id, this.issuer, sha256(accessToken), ownerId, encryptedIdentity(identity), expiresAt, row.scope] });
      const refresh = refreshSupported ? await this.issueRefresh(tx, id, accessToken, identity, workosRefreshWindow) : undefined;
      await tx.execute({ sql: "UPDATE native_transactions SET status = 'consumed', code_hash = NULL, identity = NULL, session_id = ?, retain_until = ? WHERE id = ?", args: [id, Math.max(refresh ? Date.parse(refresh.refreshExpiresAt) : expiresAt, row.expires_at), row.id] });
      return { ...sessionResponse(this.issuer, id, expiresAt, identity, row.scope), tokenType: "Bearer" as const, accessToken, ...refresh };
    });
  }
  private async issueRefresh(tx: Executor, sessionId: string, accessToken: string, identity: NativeIdentity, workosRefreshWindow: boolean) {
    const expiresAt = workosRefreshWindow ? identity.workosSessionExpiresAt : Math.min(this.now() + 1_800_000, identity.workosSessionExpiresAt);
    const count = Number((await tx.execute({ sql: "SELECT COUNT(*) AS count FROM native_refresh_grants WHERE session_id = ? AND expires_at > ?", args: [sessionId, this.now()] })).rows[0]?.count);
    if (count >= 64) throw new NativeAuthError("rate_limited");
    const refreshToken = `fnr1_${randomOpaque()}`;
    await tx.execute({ sql: "INSERT INTO native_refresh_grants(token_hash, session_id, access_hash, expires_at) VALUES (?, ?, ?, ?)", args: [sha256(refreshToken), sessionId, sha256(accessToken), expiresAt] });
    return { refreshToken, refreshExpiresAt: new Date(expiresAt).toISOString() };
  }
  private async refreshRow(sessionId: string, tokenHash: string, executor?: Executor) {
    const statement = { sql: "SELECT s.*, g.expires_at AS refresh_expires_at, g.consumed_at FROM native_sessions s JOIN native_refresh_grants g ON g.session_id = s.id WHERE s.id = ? AND s.issuer = ? AND g.token_hash = ?", args: [sessionId, this.issuer, tokenHash] };
    const row = (await (executor ? executor.execute(statement) : this.query(statement))).rows[0];
    if (!row) throw new NativeAuthError("invalid_grant");
    const parsed = refreshRowSchema.parse(row);
    if (parsed.revoked_at !== null) throw new NativeAuthError("session_revoked");
    if (parsed.consumed_at !== null) throw new NativeAuthError("invalid_grant");
    if (parsed.refresh_expires_at <= this.now()) throw new NativeAuthError("session_expired");
    return parsed;
  }
  async refresh(value: unknown, validate: NativeIdentityValidator, workosRefreshWindow = false) {
    const input = parseNative(refreshRequestSchema, value);
    const hash = sha256(input.refreshToken);
    const before = await this.refreshRow(input.sessionId, hash);
    await this.write(async (tx) => { await this.budget(tx, `refresh:${before.id}`, 10); });
    const original = identityFrom(before.identity);
    let identity: NativeIdentity;
    try {
      identity = nativeIdentitySchema.parse(await validate(original));
      if (!sameAuthority(original, identity) || before.owner_id !== nativeOwnerId(identity.user.id)) throw new NativeAuthError("access_denied");
      if (identity.workosSessionExpiresAt <= this.now()) throw new NativeAuthError("session_expired");
    } catch (error) {
      // A confirmed authority loss invalidates the stable session, even if another refresh won.
      if (error instanceof NativeAuthError && ["access_denied", "session_revoked", "session_expired"].includes(error.code)) {
        await this.write(async (tx) => { await tx.execute({ sql: "UPDATE native_sessions SET revoked_at = COALESCE(revoked_at, ?) WHERE id = ? AND issuer = ?", args: [this.now(), before.id, this.issuer] }); });
      }
      throw error;
    }
    return this.write(async (tx) => {
      const row = await this.refreshRow(input.sessionId, hash, tx);
      const now = this.now(); const expiresAt = Math.min(now + SESSION_MS, identity.workosSessionExpiresAt);
      if (expiresAt <= now) throw new NativeAuthError("session_expired");
      await this.prune(tx);
      const accessToken = `fna1_${randomOpaque()}`;
      const refresh = await this.issueRefresh(tx, row.id, accessToken, identity, workosRefreshWindow);
      // Used grants only retain the old access-token revocation alias, not a full WorkOS lifetime of rows.
      await tx.execute({ sql: "UPDATE native_refresh_grants SET consumed_at = ?, expires_at = MIN(expires_at, ?) WHERE token_hash = ?", args: [now, now + SESSION_MS, hash] });
      await tx.execute({ sql: "UPDATE native_sessions SET token_hash = ?, identity = ?, expires_at = ? WHERE id = ? AND issuer = ?", args: [sha256(accessToken), encryptedIdentity(identity), expiresAt, row.id, this.issuer] });
      await tx.execute({ sql: "UPDATE native_transactions SET retain_until = MAX(retain_until, ?) WHERE session_id = ? AND issuer = ?", args: [Date.parse(refresh.refreshExpiresAt), row.id, this.issuer] });
      return { ...sessionResponse(this.issuer, row.id, expiresAt, identity, row.scope), tokenType: "Bearer" as const, accessToken, ...refresh };
    });
  }
  async cancel(value: unknown) {
    const input = parseNative(cancelRequestSchema, value);
    await this.write(async (tx) => {
      let row: TxRow;
      try { row = await this.transactionRow(input.transactionId, tx); } catch (error) { if (error instanceof NativeAuthError && error.code === "invalid_grant") return; throw error; }
      if (!equalSecret(row.challenge, challengeFor(input.codeVerifier))) throw new NativeAuthError("invalid_grant");
      if (row.session_id) await tx.execute({ sql: "UPDATE native_sessions SET revoked_at = COALESCE(revoked_at, ?) WHERE id = ? AND issuer = ?", args: [this.now(), row.session_id, this.issuer] });
      await tx.execute({ sql: "UPDATE native_transactions SET status = 'cancelled', code_hash = NULL, consent_hash = NULL, identity = NULL WHERE id = ?", args: [row.id] });
    });
  }
  private validSession(row: SessionRow) {
    if (row.revoked_at !== null) throw new NativeAuthError("session_revoked");
    if (row.expires_at <= this.now()) throw new NativeAuthError("session_expired");
  }
  private async validatedSession(token: string, validate: NativeIdentityValidator, scoped?: { scope: NativeScope; authorize: (identity: NativeIdentity) => Promise<void> }) {
    if (!/^fna1_[A-Za-z0-9_-]{43}$/.test(token)) throw new NativeAuthError("session_revoked");
    const hash = sha256(token); const row = await this.sessionRow(hash); this.validSession(row);
    if (scoped && (!storedNativeScopes(row.scope).includes(scoped.scope) || !nativeScopeEnabled(scoped.scope))) throw new NativeAuthError("access_denied");
    const original = identityFrom(row.identity); const identity = nativeIdentitySchema.parse(await validate(original));
    if (!sameAuthority(original, identity) || row.owner_id !== nativeOwnerId(identity.user.id)) throw new NativeAuthError("access_denied");
    if (scoped) await scoped.authorize(identity);
    // Re-read after upstream checks so cancellation/logout during those checks wins.
    const current = await this.sessionRow(hash);
    this.validSession(current);
    if (scoped && (!storedNativeScopes(current.scope).includes(scoped.scope) || !nativeScopeEnabled(scoped.scope))) throw new NativeAuthError("access_denied");
    if (identity.workosSessionExpiresAt <= this.now()) throw new NativeAuthError("session_expired");
    return { row, identity };
  }
  async session(token: string, validate: NativeIdentityValidator) {
    const { row, identity } = await this.validatedSession(token, validate);
    return sessionResponse(this.issuer, row.id, Math.min(row.expires_at, identity.workosSessionExpiresAt), identity, row.scope);
  }
  async scopedOwner(token: string, validate: NativeIdentityValidator, scope: NativeScope, authorize: (identity: NativeIdentity) => Promise<void>) {
    const { row } = await this.validatedSession(token, validate, { scope, authorize });
    return row.owner_id;
  }
  async revoke(token: string) {
    if (!/^fna1_[A-Za-z0-9_-]{43}$/.test(token)) throw new NativeAuthError("session_revoked");
    await this.write(async (tx) => { await tx.execute({ sql: "UPDATE native_sessions SET revoked_at = COALESCE(revoked_at, ?) WHERE issuer = ? AND (token_hash = ? OR id IN (SELECT session_id FROM native_refresh_grants WHERE access_hash = ? AND expires_at > ?))", args: [this.now(), this.issuer, sha256(token), sha256(token), this.now()] }); });
  }
}
