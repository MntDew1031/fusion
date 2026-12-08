// Run apply only in a maintenance pod with every web writer stopped and a verified data backup.
import { constants } from "node:fs";
import { lstat, readdir, open, rename, unlink } from "node:fs/promises";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { decryptWithKeyring, encryptWithKeyring, encryptionKeyringStatus } = require("../dist/rewrap-keyring.cjs");
const mode = process.argv.slice(2);
const apply = mode.length === 1 && mode[0] === "--apply";
const report = { stores: {} };
const counts = () => ({ byKeyId: Object.create(null), current: 0, needsRotation: 0, rewritten: 0, failures: 0 });

function root(variable, directory) {
  return path.resolve(process.env[variable] ?? (process.env.NODE_ENV === "production" ? `/data/${directory}` : path.join(process.cwd(), ".fusion-data", directory)));
}
const buckets = [
  ["citations-records", "FUSION_CITATION_DATA_ROOT", "citation-evidence", "records", "artifact-citations"],
  ["citations-owners", "FUSION_CITATION_DATA_ROOT", "citation-evidence", "owners", "artifact-citations"],
  ["shares-tokens", "FUSION_CHAT_SHARE_DATA_ROOT", "chat-shares", "tokens", "conversation-shares"],
  ["shares-owners", "FUSION_CHAT_SHARE_DATA_ROOT", "chat-shares", "owners", "conversation-shares"],
  ["native-shares-tokens", "FUSION_CHAT_SHARE_DATA_ROOT", "chat-shares", "native-tokens", "conversation-shares"],
  ["native-shares-owners", "FUSION_CHAT_SHARE_DATA_ROOT", "chat-shares", "native-owners", "conversation-shares"],
  ["browser-audit", "FUSION_BROWSER_AUDIT_DATA_ROOT", "browser-audit", "owners", "browser-audit"],
  ["connections", "FUSION_CONNECTION_DATA_ROOT", "connections", "", "server-connections"],
  ["git-remotes", "FUSION_GIT_REMOTE_DATA_ROOT", "git-remotes", "", "git-remotes"],
  ["mcp-servers", "FUSION_MCP_DATA_ROOT", "mcp-servers", "", "user-mcp-servers"],
  ["model-budgets", "FUSION_MODEL_BUDGET_DATA_ROOT", "model-budgets", "", "model-budget"],
  ["governance-audit", "FUSION_AUDIT_DATA_ROOT", "governance-audit", "owners", "governance-audit"],
  ["memberships", "FUSION_MEMBERSHIP_DATA_ROOT", "memberships", "", "memberships", "members.json"],
  ["telemetry", "FUSION_TELEMETRY_DATA_ROOT", "production-telemetry", "", "production-telemetry", "deployment.json"],
  ["incident-controls", "FUSION_POLICY_DATA_ROOT", "policies", "", "incident-controls", "incident-controls.json"],
  ["shared-projects", "FUSION_SHARED_PROJECT_DATA_ROOT", "shared-projects", "projects", "shared-project"],
  ["shared-project-index", "FUSION_SHARED_PROJECT_DATA_ROOT", "shared-projects", "owners", "shared-project-index"],
];

function decode(purpose, encrypted, stats) {
  const decoded = decryptWithKeyring(purpose, encrypted);
  const value = JSON.parse(decoded.plaintext);
  stats.byKeyId[decoded.keyId] = (stats.byKeyId[decoded.keyId] ?? 0) + 1;
  stats[decoded.needsRotation ? "needsRotation" : "current"]++;
  return { value, needsRotation: decoded.needsRotation };
}

async function directoryWithoutLinks(directory) {
  const relative = path.resolve(directory).split(path.sep).filter(Boolean);
  let current = path.parse(directory).root;
  for (const part of relative) {
    current = path.join(current, part);
    const stat = await lstat(current);
    if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error("Invalid store directory");
  }
}

async function fileRecord(target, purpose, stats) {
  const file = await open(target, constants.O_RDONLY | constants.O_NOFOLLOW);
  let temporary;
  try {
    const before = await file.stat();
    if (!before.isFile() || before.size > 32 * 1024 * 1024) throw new Error("Invalid record");
    const bytes = await file.readFile("utf8");
    const decoded = decode(purpose, JSON.parse(bytes), stats);
    if (!apply || !decoded.needsRotation) return;
    temporary = path.join(path.dirname(target), `.rewrap-${randomUUID()}.tmp`);
    const replacement = await open(temporary, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
    try {
      await replacement.writeFile(JSON.stringify(encryptWithKeyring(purpose, decoded.value)), "utf8");
      await replacement.sync();
    } finally { await replacement.close(); }
    // Detect changed writers as a backstop; offline maintenance remains mandatory.
    const current = await lstat(target);
    if (current.isSymbolicLink() || current.ino !== before.ino || current.dev !== before.dev || current.size !== before.size || current.mtimeMs !== before.mtimeMs) throw new Error("Record changed");
    await rename(temporary, target); temporary = undefined;
    const directory = await open(path.dirname(target), constants.O_RDONLY);
    try { await directory.sync(); } finally { await directory.close(); }
    stats.rewritten++;
  } finally {
    await file.close();
    if (temporary) await unlink(temporary).catch(() => undefined);
  }
}

async function files() {
  for (const [store, variable, directory, subdirectory, purpose, only] of buckets) {
    const stats = report.stores[store] = counts();
    const location = path.join(root(variable, directory), subdirectory);
    let entries;
    try { await directoryWithoutLinks(location); entries = await readdir(location); }
    catch (error) { if (error.code !== "ENOENT") stats.failures++; continue; }
    for (const entry of entries.sort()) {
      // Include explicitly archived encrypted connection records, so retirement cannot hide them.
      if (only ? entry !== only : !/\.json(?:\.unreadable-\d+\.bak)?$/.test(entry)) continue;
      try { await fileRecord(path.join(location, entry), purpose, stats); }
      catch { stats.failures++; }
    }
  }
}

async function database() {
  const tables = [["native-transactions", "native_transactions"], ["native-sessions", "native_sessions"]];
  for (const [store] of tables) report.stores[store] = counts();
  const directory = root("FUSION_NATIVE_AUTH_DATA_ROOT", "native-auth");
  const target = path.join(directory, "sessions.db");
  try { await directoryWithoutLinks(directory); const stat = await lstat(target); if (!stat.isFile() || stat.isSymbolicLink()) throw new Error("Invalid database"); }
  catch (error) { if (error.code !== "ENOENT") for (const [store] of tables) report.stores[store].failures++; return; }
  const { DatabaseSync } = await import("node:sqlite");
  const db = new DatabaseSync(target, { readOnly: !apply });
  try {
    db.exec("PRAGMA busy_timeout = 2000");
    for (const [store, table] of tables) {
      const stats = report.stores[store];
      try {
        const rows = db.prepare(`SELECT rowid, identity FROM ${table} WHERE identity IS NOT NULL`).all();
        for (const row of rows) {
          let inTransaction = false;
          try {
            const decoded = decode("native-auth-identity-v1", JSON.parse(row.identity), stats);
            if (apply && decoded.needsRotation) {
              const encrypted = JSON.stringify(encryptWithKeyring("native-auth-identity-v1", decoded.value));
              db.exec("BEGIN IMMEDIATE"); inTransaction = true;
              const updated = db.prepare(`UPDATE ${table} SET identity = ? WHERE rowid = ? AND identity = ?`).run(encrypted, row.rowid, row.identity);
              if (Number(updated.changes) !== 1) throw new Error("Record changed");
              db.exec("COMMIT"); inTransaction = false; stats.rewritten++;
            }
          } catch { if (inTransaction) db.exec("ROLLBACK"); stats.failures++; }
        }
      } catch { stats.failures++; }
    }
  } finally { db.close(); }
}

try {
  if (mode.length !== 1 || !["--dry-run", "--apply"].includes(mode[0])) throw new Error("Invalid mode");
  // Separate pods have separate process tables: the operator must first stop all writers.
  if (apply && process.env.FUSION_REWRAP_WRITERS_STOPPED !== "1") throw new Error("Offline maintenance required");
  encryptionKeyringStatus();
  await files(); await database();
} catch { report.stores.configuration = { failures: 1 }; }
console.log(JSON.stringify(report));
process.exitCode = Object.values(report.stores).some((stats) => stats.failures > 0) ? 1 : 0;
