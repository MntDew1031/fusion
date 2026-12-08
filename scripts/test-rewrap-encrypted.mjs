import assert from "node:assert/strict";
import { mkdtemp, mkdir, writeFile, readFile, symlink, rm, realpath } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { createCipheriv, createHash, randomBytes } from "node:crypto";
import { spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { DatabaseSync } from "node:sqlite";

const require = createRequire(import.meta.url);
const { encryptWithKeyring, decryptWithKeyring } = require("../dist/rewrap-keyring.cjs");
const root = await realpath(await mkdtemp(path.join(tmpdir(), "fusion-rewrap-")));
const old = "synthetic-old-key-at-least-thirty-two-characters";
const fresh = "synthetic-new-key-at-least-thirty-two-characters";
const marker = "PRIVATE-FIXTURE-DO-NOT-PRINT";
const settings = {
  FUSION_CITATION_DATA_ROOT: "citation-evidence", FUSION_CHAT_SHARE_DATA_ROOT: "chat-shares",
  FUSION_BROWSER_AUDIT_DATA_ROOT: "browser-audit", FUSION_CONNECTION_DATA_ROOT: "connections",
  FUSION_AUDIT_DATA_ROOT: "governance-audit", FUSION_MODEL_BUDGET_DATA_ROOT: "model-budgets",
  FUSION_MCP_DATA_ROOT: "mcp-servers", FUSION_GIT_REMOTE_DATA_ROOT: "git-remotes",
  FUSION_MEMBERSHIP_DATA_ROOT: "memberships", FUSION_TELEMETRY_DATA_ROOT: "production-telemetry",
  FUSION_POLICY_DATA_ROOT: "policies", FUSION_SHARED_PROJECT_DATA_ROOT: "shared-projects",
  FUSION_NATIVE_AUTH_DATA_ROOT: "native-auth",
};
const env = { ...process.env, FUSION_ENCRYPTION_KEY_ID: "fresh", FUSION_CONNECTION_SECRET: fresh,
  FUSION_ENCRYPTION_PREVIOUS_KEYS: `old:${old}`, ...Object.fromEntries(Object.entries(settings).map(([k,v]) => [k,path.join(root,v)])) };
delete env.FUSION_REWRAP_WRITERS_STOPPED;
function legacy(purpose) {
  const iv = randomBytes(12);
  const key = createHash("sha256").update(`fusion/${purpose}/v1\0`).update(old).digest();
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  return { version: 1, iv: iv.toString("base64"), tag: "", ciphertext: "", ...(() => {
    const bytes = Buffer.concat([cipher.update(JSON.stringify({ marker })), cipher.final()]);
    return { tag: cipher.getAuthTag().toString("base64"), ciphertext: bytes.toString("base64") };
  })() };
}
async function fixture(relative, envelope) {
  const p = path.join(root, relative); await mkdir(path.dirname(p), { recursive: true });
  await writeFile(p, JSON.stringify(envelope)); return p;
}
function run(mode, overrides = {}) {
  const result = spawnSync(process.execPath, ["scripts/rewrap-encrypted.mjs", mode], { env: { ...env, ...overrides }, encoding: "utf8" });
  assert.ok(!result.stdout.includes(marker) && !result.stderr.includes(marker));
  assert.ok(!result.stdout.includes(root) && !result.stderr.includes(root));
  return { status: result.status, output: JSON.parse(result.stdout) };
}
try {
  const files = [];
  for (const [purpose,relative] of [
    ["artifact-citations", "citation-evidence/records/record.json"],
    ["artifact-citations", "citation-evidence/owners/owner.json"],
    ["conversation-shares", "chat-shares/tokens/token.json"],
    ["conversation-shares", "chat-shares/owners/owner.json"],
    ["browser-audit", "browser-audit/owners/owner.json"],
  ]) files.push({ p: await fixture(relative,legacy(purpose)), purpose });
  process.env.FUSION_ENCRYPTION_KEY_ID = "old"; process.env.FUSION_CONNECTION_SECRET = old;
  delete process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS;
  for (const [purpose,relative] of [
    ["conversation-shares", "chat-shares/native-tokens/token.json"],
    ["conversation-shares", "chat-shares/native-owners/owner.json"],
    ["server-connections","connections/owner.json"],
    ["server-connections","connections/owner.json.unreadable-123.bak"],
    ["git-remotes","git-remotes/owner.json"], ["user-mcp-servers","mcp-servers/owner.json"],
    ["model-budget","model-budgets/owner.json"], ["governance-audit","governance-audit/owners/owner.json"],
    ["memberships","memberships/members.json"], ["production-telemetry","production-telemetry/deployment.json"],
    ["incident-controls","policies/incident-controls.json"], ["shared-project","shared-projects/projects/project.json"],
    ["shared-project-index","shared-projects/owners/owner.json"],
  ]) files.push({p:await fixture(relative,encryptWithKeyring(purpose,{marker})),purpose});
  await mkdir(env.FUSION_NATIVE_AUTH_DATA_ROOT, {recursive:true});
  const db = new DatabaseSync(path.join(env.FUSION_NATIVE_AUTH_DATA_ROOT,"sessions.db"));
  db.exec("CREATE TABLE native_transactions(id TEXT PRIMARY KEY, identity TEXT); CREATE TABLE native_sessions(id TEXT PRIMARY KEY, identity TEXT)");
  const identity = JSON.stringify(encryptWithKeyring("native-auth-identity-v1",{marker}));
  for (const table of ["native_transactions","native_sessions"]) db.prepare(`INSERT INTO ${table} VALUES (?,?)`).run(marker,identity);
  db.close();
  const before = await Promise.all(files.map(({p})=>readFile(p,"utf8")));
  let result = run("--dry-run"); assert.equal(result.status,0);
  assert.equal(result.output.stores["citations-records"].byKeyId.old,1);
  assert.equal(result.output.stores["native-sessions"].byKeyId.old,1);
  assert.equal(Object.keys(result.output.stores).length,19);
  assert.equal(result.output.stores["native-shares-tokens"].byKeyId.old,1);
  assert.equal(result.output.stores["native-shares-owners"].byKeyId.old,1);
  for (const counts of Object.values(result.output.stores)) assert.ok(counts.byKeyId.old >= 1);
  assert.deepEqual(await Promise.all(files.map(({p})=>readFile(p,"utf8"))),before);
  result = run("--apply"); assert.notEqual(result.status,0, "live-writer apply must be refused");
  result = run("--apply", {FUSION_REWRAP_WRITERS_STOPPED:"1"}); assert.equal(result.status,0);
  assert.equal(result.output.stores["citations-records"].rewritten,1);
  Object.assign(process.env, {FUSION_ENCRYPTION_KEY_ID:"fresh",FUSION_CONNECTION_SECRET:fresh,FUSION_ENCRYPTION_PREVIOUS_KEYS:`old:${old}`});
  for (const {p,purpose} of files) {
    const envelope = JSON.parse(await readFile(p,"utf8")); assert.equal(envelope.keyId,"fresh");
    assert.equal(JSON.parse(decryptWithKeyring(purpose,envelope).plaintext).marker,marker);
  }
  result = run("--apply", {FUSION_REWRAP_WRITERS_STOPPED:"1"}); assert.equal(result.status,0);
  for (const counts of Object.values(result.output.stores)) assert.equal(counts.rewritten,0);
  result = run("--dry-run", { FUSION_ENCRYPTION_PREVIOUS_KEYS:"" }); assert.equal(result.status,0);
  const checkDb = new DatabaseSync(path.join(env.FUSION_NATIVE_AUTH_DATA_ROOT,"sessions.db"),{readOnly:true});
  for (const table of ["native_transactions","native_sessions"]) {
    const rows=checkDb.prepare(`SELECT identity FROM ${table}`).all();assert.equal(rows.length,1);
    assert.equal(JSON.parse(rows[0].identity).keyId,"fresh");
  }
  checkDb.close();
  for (const keyId of ["__proto__", "constructor", "toString"]) {
    Object.assign(process.env,{FUSION_ENCRYPTION_KEY_ID:keyId,FUSION_CONNECTION_SECRET:old,FUSION_ENCRYPTION_PREVIOUS_KEYS:""});
    await fixture(`connections/${keyId}.json`,encryptWithKeyring("server-connections",{marker}));
    const previous={FUSION_ENCRYPTION_PREVIOUS_KEYS:`old:${old},${keyId}:${old}`};
    result=run("--dry-run",previous);assert.equal(result.status,0);
    assert.equal(result.output.stores.connections.byKeyId[keyId],1,"Every valid key ID needs an exact numeric count");
    result=run("--apply",{...previous,FUSION_REWRAP_WRITERS_STOPPED:"1"});assert.equal(result.status,0);
    result=run("--apply",{...previous,FUSION_REWRAP_WRITERS_STOPPED:"1"});assert.equal(result.status,0);
    assert.equal(result.output.stores.connections.rewritten,0);
  }
  const broken=await fixture("browser-audit/owners/broken.json",{version:2,keyId:"missing",iv:"",tag:"",ciphertext:""});
  const brokenBytes=await readFile(broken);
  result=run("--apply",{FUSION_REWRAP_WRITERS_STOPPED:"1"});assert.notEqual(result.status,0);
  assert.equal(result.output.stores["browser-audit"].failures,1);assert.deepEqual(await readFile(broken),brokenBytes);
  await rm(broken);
  await symlink(files[0].p,path.join(root,"chat-shares/tokens/link.json"));
  result=run("--dry-run");assert.notEqual(result.status,0);assert.equal(result.output.stores["shares-tokens"].failures,1);
  console.log("PASS: rewrap dry-run, all legacy buckets, SQLite identities, atomic apply, second apply, missing key, offline guard, symlink refusal and private output");
} finally { await rm(root,{recursive:true,force:true}); }
