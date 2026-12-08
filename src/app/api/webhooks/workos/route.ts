import { NextResponse } from "next/server";
import { recordGovernanceAudit } from "@/lib/governance-audit";
import { createMembership, listMemberships, updateMembership } from "@/lib/membership-store";
import {
  DirectorySyncError,
  directoryActionFor,
  directorySyncConfigured,
  parseDirectoryEventBody,
  verifyDirectorySignature,
} from "@/lib/workos-directory-sync";

export const runtime = "nodejs";

/**
 * WorkOS Directory Sync receiver.
 *
 * This endpoint changes who can access the deployment, so the signature is the
 * only thing that authorizes it. It is verified against the raw request body
 * before the payload is interpreted at all — parsing first and verifying later
 * would mean acting on attacker-controlled structure.
 *
 * Same-origin enforcement deliberately does not apply: a webhook is by
 * definition cross-origin, and the signature replaces it.
 */
export async function POST(request: Request) {
  if (!directorySyncConfigured()) {
    return NextResponse.json({ error: "Directory Sync is not configured for this deployment." }, { status: 503 });
  }

  // Read raw bytes. Re-serializing parsed JSON would change them and break
  // verification for legitimate requests.
  const rawBody = await request.text();
  if (new TextEncoder().encode(rawBody).byteLength > 256_000) {
    return NextResponse.json({ error: "Directory event payload is too large." }, { status: 413 });
  }

  try {
    verifyDirectorySignature(rawBody, request.headers.get("workos-signature"));
  } catch (error) {
    if (error instanceof DirectorySyncError) return NextResponse.json({ error: error.message }, { status: error.status });
    return NextResponse.json({ error: "Webhook verification failed." }, { status: 401 });
  }

  let directoryEvent;
  try {
    directoryEvent = parseDirectoryEventBody(rawBody);
  } catch (error) {
    // A valid signature proves who sent the bytes, not that the bytes form a
    // usable event. Treat malformed signed input as a client error instead of
    // allowing JSON.parse to escape as an internal-server error.
    if (error instanceof DirectorySyncError) return NextResponse.json({ error: error.message }, { status: error.status });
    return NextResponse.json({ error: "Directory event payload could not be read." }, { status: 400 });
  }

  const action = directoryActionFor(directoryEvent, {
    adminGroup: process.env.FUSION_DIRECTORY_ADMIN_GROUP?.trim(),
    viewerGroup: process.env.FUSION_DIRECTORY_VIEWER_GROUP?.trim(),
  });

  // Directory-driven changes are attributed to the directory itself so they are
  // distinguishable from an administrator's own actions in the audit.
  const auditOwner = "fusion-directory-sync";

  try {
    if (action.kind === "ignore") {
      await recordGovernanceAudit(auditOwner, {
        category: "identity",
        action: "directory-event-ignored",
        target: directoryEvent.event,
        workspaceKey: null,
        outcome: "success",
        detail: action.reason,
      }).catch(() => undefined);
      return NextResponse.json({ applied: false, reason: action.reason });
    }

    const members = await listMemberships();
    const existing = members.find((member) => member.email?.toLowerCase() === action.email);

    if (action.kind === "invite") {
      if (existing) {
        await updateMembership({ id: existing.id, role: action.role, status: "active" });
      } else {
        // An invitation, not a grant: the person still has to sign in, and it
        // binds to the identity that does.
        await createMembership({ email: action.email, role: action.role, invite: true });
      }
    } else if (existing) {
      await updateMembership({ id: existing.id, status: action.kind === "suspend" ? "suspended" : "active" });
    } else {
      return NextResponse.json({ applied: false, reason: "No matching Fusion member." });
    }

    await recordGovernanceAudit(auditOwner, {
      category: "identity",
      action: `directory-${action.kind}`,
      target: action.email,
      workspaceKey: null,
      outcome: "success",
      detail: directoryEvent.event,
    }).catch(() => undefined);

    return NextResponse.json({ applied: true, action: action.kind });
  } catch (error) {
    await recordGovernanceAudit(auditOwner, {
      category: "identity",
      action: "directory-event-failed",
      target: directoryEvent.event,
      workspaceKey: null,
      outcome: "failure",
      detail: error instanceof Error ? error.message.slice(0, 300) : null,
    }).catch(() => undefined);
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "The directory event could not be applied." },
      { status: 400 },
    );
  }
}
