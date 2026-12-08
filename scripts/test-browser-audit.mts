import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-browser-audit-"));
process.env.FUSION_BROWSER_AUDIT_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-browser-audit-regression-secret-at-least-32-characters";
process.env.FUSION_BROWSER_AUDIT_MAX_EVENTS_PER_OWNER = "10";
process.env.FUSION_BROWSER_AUDIT_RETENTION_DAYS = "1";

const {
  browserAuditLimits,
  listBrowserAuditEvents,
  recordBrowserAuditEvent,
  sanitizeBrowserAuditLocation,
} = await import("../src/lib/browser-audit");

assert.deepEqual(browserAuditLimits(), { retentionDays: 1, maxEventsPerOwner: 10 });
assert.equal(
  sanitizeBrowserAuditLocation("https://example.com/private/path?token=top-secret#fragment"),
  "https://example.com/private/path",
);
assert.equal(sanitizeBrowserAuditLocation("file:///etc/passwd"), null);
assert.equal(sanitizeBrowserAuditLocation("not a URL"), null);

const now = Date.now();
await recordBrowserAuditEvent("owner-a", {
  threadId: "thread-a",
  workspaceKey: "workspace-a",
  actor: "user",
  action: "navigate",
  label: "Navigated the browser",
  status: "success",
  location: "https://example.com/expired",
  durationMs: 12,
  createdAt: new Date(now - 2 * 86_400_000).toISOString(),
});

for (let index = 0; index < 12; index += 1) {
  await recordBrowserAuditEvent("owner-a", {
    threadId: "thread-a",
    workspaceKey: "workspace-a",
    actor: index % 2 === 0 ? "agent" : "user",
    action: index % 2 === 0 ? "browser_snapshot" : "type",
    label: index % 2 === 0 ? "Inspected the accessible page" : "Entered text (content redacted)",
    status: index === 11 ? "blocked" : "success",
    location: index === 0
      ? "https://example.com/review?authorization=must-not-persist#private"
      : "https://example.com/review",
    durationMs: index,
    createdAt: new Date(now + index).toISOString(),
  });
}

await recordBrowserAuditEvent("owner-b", {
  threadId: "thread-a",
  workspaceKey: "workspace-a",
  actor: "user",
  action: "type",
  label: "Entered text (content redacted)",
  status: "success",
  location: "https://other.example/private",
  durationMs: 2,
});

const ownerA = await listBrowserAuditEvents("owner-a", "thread-a", "workspace-a");
assert.equal(ownerA.length, 10);
assert.equal(ownerA[0]?.status, "blocked");
assert.equal(ownerA.some((event) => event.location?.includes("expired")), false);
assert.equal(ownerA.some((event) => event.location?.includes("authorization")), false);
assert.equal(ownerA.some((event) => event.location?.includes("#private")), false);
assert.equal((await listBrowserAuditEvents("owner-a", "thread-a", "workspace-b")).length, 0);
const ownerB = await listBrowserAuditEvents("owner-b", "thread-a", "workspace-a");
assert.equal(ownerB.length, 1);
assert.equal(ownerB[0]?.actor, "user");

const ownerFiles = await readdir(path.join(root, "owners"));
assert.equal(ownerFiles.length, 2);
for (const file of ownerFiles) {
  const raw = await readFile(path.join(root, "owners", file), "utf8");
  assert.equal(raw.includes("owner-a"), false);
  assert.equal(raw.includes("owner-b"), false);
  assert.equal(raw.includes("example.com"), false);
  assert.equal(raw.includes("Entered text"), false);
}

await rm(root, { recursive: true, force: true });
console.log("Fusion encrypted browser audit regression passed.");
