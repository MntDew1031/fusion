"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import { AlertTriangle, Database, Gauge, KeyRound, LoaderCircle, Mail, PackageCheck, Play, ShieldAlert, Trash2, UserPlus, Users } from "lucide-react";
import { useEffect, useState } from "react";

type Suspension = { suspended: boolean; reason: string | null; updatedAt: string | null };

type MemberRole = "admin" | "member" | "viewer";
type MemberStatus = "invited" | "active" | "suspended";
type Member = {
  id: string;
  email: string | null;
  userId: string | null;
  role: MemberRole;
  status: MemberStatus;
  expiresAt: string | null;
  acceptedAt: string | null;
  expired: boolean;
};
type ControlKey = "agentExecution" | "browserSessions" | "subscriptionRuntimes";

type Observability = {
  generatedAt: string;
  storage: {
    stores: Array<{ store: string; records: number; bytes: number; newestAt: string | null }>;
    totalRecords: number;
    totalBytes: number;
  };
  quotas: {
    ceiling: { monthlyRequestLimit: number; monthlyEstimatedInputTokens: number; allowedProviderModes: string[] };
    consumption: {
      identities: number;
      requests: number;
      estimatedInputTokens: number;
      identitiesAtRequestLimit: number;
      identitiesAtInputLimit: number;
      unreadableRecords: number;
    };
  };
  retention: { governanceAudit: { retentionDays: number; maxEventsPerOwner: number } };
  membership: { total: number; byRole: { admin: number; member: number; viewer: number }; suspended: number };
  keyring: { currentKeyId: string; readableKeyIds: string[]; previousKeyCount: number };
  marketplace: { enabled: boolean; publishers: string[]; revokedEntries: string[] };
  incidentControls: Record<ControlKey, Suspension> & { version: number };
};

const CONTROLS: ReadonlyArray<{ key: ControlKey; label: string; detail: string }> = [
  { key: "agentExecution", label: "Agent execution", detail: "Stops Mastra, API, and subscription agent runs for every identity" },
  { key: "browserSessions", label: "Browser sessions", detail: "Stops new browser activity; returning an existing control lease still works" },
  { key: "subscriptionRuntimes", label: "Subscription runtimes", detail: "Stops Codex and Claude subscription runs while local execution continues" },
];

function bytes(value: number) {
  if (value < 1024) return `${value} B`;
  if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB`;
  return `${(value / (1024 * 1024)).toFixed(1)} MB`;
}

export function AdminSettings() {
  const [data, setData] = useState<Observability | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [busyControl, setBusyControl] = useState<ControlKey | null>(null);
  const [reasonFor, setReasonFor] = useState<ControlKey | null>(null);
  const [reason, setReason] = useState("");
  const [reloadToken, setReloadToken] = useState(0);
  const [members, setMembers] = useState<Member[] | null>(null);
  const [memberError, setMemberError] = useState<string | null>(null);
  const [inviteEmail, setInviteEmail] = useState("");
  const [inviteRole, setInviteRole] = useState<MemberRole>("member");
  const [memberBusy, setMemberBusy] = useState<string | null>(null);

  // Matches the fetch-on-mount pattern used by the other settings surfaces: the
  // effect owns its own request and drops the result if the dialog closed first.
  useEffect(() => {
    let active = true;
    void fetch("/api/admin", { cache: "no-store" })
      .then(async (response) => {
        const payload = (await response.json()) as Observability & { error?: string };
        if (!response.ok) throw new Error(payload.error ?? "Deployment administration is unavailable.");
        return payload;
      })
      .then((payload) => {
        if (!active) return;
        setData(payload);
        setError(null);
      })
      .catch((caught: unknown) => {
        if (!active) return;
        setError(caught instanceof Error ? caught.message : "Deployment administration is unavailable.");
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    void fetch("/api/memberships", { cache: "no-store" })
      .then(async (response) => {
        const payload = (await response.json()) as { members?: Member[]; error?: string };
        if (!response.ok) throw new Error(payload.error ?? "Memberships are unavailable.");
        return payload.members ?? [];
      })
      .then((payload) => {
        if (active) setMembers(payload);
      })
      .catch((caught: unknown) => {
        if (active) setMemberError(caught instanceof Error ? caught.message : "Memberships are unavailable.");
      });
    return () => {
      active = false;
    };
  }, [reloadToken]);

  const mutateMembership = async (method: "POST" | "PATCH" | "DELETE", body: unknown, busyKey: string) => {
    setMemberBusy(busyKey);
    try {
      const response = await fetch("/api/memberships", {
        method,
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
      });
      const payload = (await response.json()) as { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "The membership could not be changed.");
      setMemberError(null);
      setReloadToken((current) => current + 1);
    } catch (caught) {
      setMemberError(caught instanceof Error ? caught.message : "The membership could not be changed.");
    } finally {
      setMemberBusy(null);
    }
  };

  const refresh = () => {
    setLoading(true);
    setReloadToken((current) => current + 1);
  };

  const apply = async (control: ControlKey, suspended: boolean, why?: string) => {
    setBusyControl(control);
    try {
      const response = await fetch("/api/admin", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ control, suspended, reason: why }),
      });
      const payload = (await response.json()) as Observability["incidentControls"] & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "The capability could not be changed.");
      setData((current) => (current ? { ...current, incidentControls: payload } : current));
      setError(null);
      setReasonFor(null);
      setReason("");
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : "The capability could not be changed.");
    } finally {
      setBusyControl(null);
    }
  };

  const consumption = data?.quotas.consumption;

  return (
    <SettingsPageFrame className="settings-hub admin-settings">
        <header className="settings-header">
          <div><span className="settings-kicker">Deployment administration</span><h2 id="admin-settings-title">Administration</h2><p>Aggregate only. Per-identity records stay private to their owner.</p></div>
        </header>

        <div className="settings-hub-body" tabIndex={0} aria-label="Administration">
          {loading && !data && <div className="settings-section" role="status"><LoaderCircle className="spin" size={18} /> Reading deployment state…</div>}
          {error && <p className="file-dialog-error" role="alert">{error}</p>}

          {data && (
            <>
              <section className="settings-section" aria-labelledby="incident-controls-title">
                <div className="settings-section-heading"><ShieldAlert size={18} /><div><h3 id="incident-controls-title">Incident controls</h3><p>Suspension stops a capability for the whole deployment and is recorded in the governance audit. Nothing is deleted, so restoring returns the previous state exactly.</p></div></div>
                <div className="tool-policy-list">
                  {CONTROLS.map(({ key, label, detail }) => {
                    const state = data.incidentControls[key];
                    return (
                      <div className="tool-policy-row admin-control-row" key={key}>
                        <span>
                          <strong>{label}</strong>
                          <small>{detail}</small>
                          {state.suspended && state.reason && <em className="admin-control-reason">Suspended: {state.reason}</em>}
                        </span>
                        {state.suspended ? (
                          <button type="button" disabled={busyControl === key} onClick={() => void apply(key, false)}>
                            {busyControl === key ? <LoaderCircle className="spin" size={14} /> : <Play size={14} />} Restore
                          </button>
                        ) : (
                          <button type="button" className="danger" disabled={busyControl === key} onClick={() => { setReasonFor(key); setReason(""); }}>
                            <AlertTriangle size={14} /> Suspend
                          </button>
                        )}
                      </div>
                    );
                  })}
                </div>
                {reasonFor && (
                  <form
                    className="admin-reason-form"
                    onSubmit={(event) => { event.preventDefault(); void apply(reasonFor, true, reason); }}
                  >
                    <label htmlFor="admin-suspend-reason">Reason for suspending {CONTROLS.find((entry) => entry.key === reasonFor)?.label.toLowerCase()}</label>
                    <input
                      id="admin-suspend-reason"
                      autoFocus
                      value={reason}
                      maxLength={300}
                      placeholder="Recorded in the governance audit"
                      onChange={(event) => setReason(event.target.value)}
                    />
                    <div className="admin-reason-actions">
                      <button type="button" className="settings-cancel" onClick={() => { setReasonFor(null); setReason(""); }}>Cancel</button>
                      <button type="submit" className="settings-save danger" disabled={!reason.trim() || busyControl !== null}>Suspend capability</button>
                    </div>
                  </form>
                )}
              </section>

              <section className="settings-section" aria-labelledby="admin-quota-title">
                <div className="settings-section-heading"><Gauge size={18} /><div><h3 id="admin-quota-title">Quota consumption</h3><p>Current UTC month across every identity, summed without reading who they are.</p></div></div>
                <div className="admin-metric-grid">
                  <div><strong>{consumption?.identities ?? 0}</strong><small>identities with a budget</small></div>
                  <div><strong>{(consumption?.requests ?? 0).toLocaleString()}</strong><small>model requests</small></div>
                  <div><strong>{(consumption?.estimatedInputTokens ?? 0).toLocaleString()}</strong><small>estimated input units</small></div>
                  <div><strong>{consumption?.identitiesAtRequestLimit ?? 0}</strong><small>at the request ceiling</small></div>
                  <div><strong>{consumption?.identitiesAtInputLimit ?? 0}</strong><small>at the input ceiling</small></div>
                  {(consumption?.unreadableRecords ?? 0) > 0 && (
                    <div className="admin-metric-warning"><strong>{consumption?.unreadableRecords}</strong><small>unreadable records — check the keyring</small></div>
                  )}
                </div>
                <p className="branch-note">Operator ceiling: {data.quotas.ceiling.monthlyRequestLimit.toLocaleString()} requests and {data.quotas.ceiling.monthlyEstimatedInputTokens.toLocaleString()} input units per identity per month. Allowed provider modes: {data.quotas.ceiling.allowedProviderModes.join(", ")}.</p>
              </section>

              <section className="settings-section" aria-labelledby="admin-storage-title">
                <div className="settings-section-heading"><Database size={18} /><div><h3 id="admin-storage-title">Storage and retention</h3><p>{data.storage.totalRecords.toLocaleString()} records across {bytes(data.storage.totalBytes)}. Record counts come from directory entries; contents are never read here.</p></div></div>
                <div className="admin-store-table" role="table" aria-label="Storage inventory">
                  <div role="row" className="admin-store-head"><span role="columnheader">Store</span><span role="columnheader">Records</span><span role="columnheader">Size</span><span role="columnheader">Newest</span></div>
                  {data.storage.stores.map((store) => (
                    <div role="row" key={store.store}>
                      <span role="cell">{store.store}</span>
                      <span role="cell">{store.records.toLocaleString()}</span>
                      <span role="cell">{bytes(store.bytes)}</span>
                      <span role="cell">{store.newestAt ? new Date(store.newestAt).toLocaleDateString() : "—"}</span>
                    </div>
                  ))}
                </div>
                <p className="branch-note">Governance audit retention: {data.retention.governanceAudit.retentionDays} days, {data.retention.governanceAudit.maxEventsPerOwner.toLocaleString()} events per identity. Back up <code>/data</code> and the encryption secret separately — a snapshot without its key cannot be read.</p>
              </section>

              <section className="settings-section" aria-labelledby="admin-members-title">
                <div className="settings-section-heading"><Users size={18} /><div><h3 id="admin-members-title">Members and invitations</h3><p>An invitation is a pre-authorization, not access. It binds to the exact identity that first signs in with that address, and only before it expires.</p></div></div>
                {memberError && <p className="file-dialog-error" role="alert">{memberError}</p>}
                <form
                  className="admin-invite-form"
                  onSubmit={(event) => {
                    event.preventDefault();
                    void mutateMembership("POST", { email: inviteEmail.trim(), role: inviteRole, invite: true }, "invite").then(() => setInviteEmail(""));
                  }}
                >
                  <label htmlFor="admin-invite-email">Invite by email</label>
                  <div className="admin-invite-row">
                    <input
                      id="admin-invite-email"
                      type="email"
                      value={inviteEmail}
                      maxLength={320}
                      placeholder="person@example.com"
                      onChange={(event) => setInviteEmail(event.target.value)}
                    />
                    <select aria-label="Invited role" value={inviteRole} onChange={(event) => setInviteRole(event.target.value as MemberRole)}>
                      <option value="admin">Admin</option>
                      <option value="member">Member</option>
                      <option value="viewer">Viewer</option>
                    </select>
                    <button type="submit" disabled={!inviteEmail.trim() || memberBusy !== null}>
                      {memberBusy === "invite" ? <LoaderCircle className="spin" size={14} /> : <UserPlus size={14} />} Invite
                    </button>
                  </div>
                </form>
                <div className="admin-member-list">
                  {members?.length === 0 && <p className="branch-note">No managed members yet. Until one exists, access falls back to the environment allowlist.</p>}
                  {(members ?? []).map((member) => (
                    <div className="admin-member-row" key={member.id}>
                      <span>
                        <strong>{member.email ?? member.userId ?? "Unknown identity"}</strong>
                        <small>
                          {member.status === "invited"
                            ? member.expired
                              ? "Invitation expired"
                              : `Invited · expires ${member.expiresAt ? new Date(member.expiresAt).toLocaleDateString() : "soon"}`
                            : member.status === "suspended"
                              ? "Suspended"
                              : `Active${member.userId ? ` · ${member.userId}` : ""}`}
                        </small>
                      </span>
                      <select
                        aria-label={`Role for ${member.email ?? member.id}`}
                        value={member.role}
                        disabled={memberBusy !== null}
                        onChange={(event) => void mutateMembership("PATCH", { id: member.id, role: event.target.value }, member.id)}
                      >
                        <option value="admin">Admin</option>
                        <option value="member">Member</option>
                        <option value="viewer">Viewer</option>
                      </select>
                      {member.status === "invited" && member.expired && (
                        <button type="button" disabled={memberBusy !== null} aria-label={`Renew invitation for ${member.email}`} onClick={() => void mutateMembership("PATCH", { id: member.id, renewInvitation: true }, member.id)}>
                          <Mail size={13} /> Renew
                        </button>
                      )}
                      {member.status === "active" && (
                        <button type="button" disabled={memberBusy !== null} aria-label={`Suspend ${member.email ?? member.id}`} onClick={() => void mutateMembership("PATCH", { id: member.id, status: "suspended" }, member.id)}>
                          Suspend
                        </button>
                      )}
                      {member.status === "suspended" && (
                        <button type="button" disabled={memberBusy !== null} aria-label={`Reinstate ${member.email ?? member.id}`} onClick={() => void mutateMembership("PATCH", { id: member.id, status: "active" }, member.id)}>
                          Reinstate
                        </button>
                      )}
                      <button type="button" className="danger" disabled={memberBusy !== null} aria-label={`Remove ${member.email ?? member.id}`} onClick={() => void mutateMembership("DELETE", { id: member.id }, member.id)}>
                        <Trash2 size={13} />
                      </button>
                    </div>
                  ))}
                </div>
              </section>

              <section className="settings-section" aria-labelledby="admin-identity-title">
                <div className="settings-section-heading"><Users size={18} /><div><h3 id="admin-identity-title">Membership and keys</h3><p>Role distribution and encryption keyring state.</p></div></div>
                <div className="admin-metric-grid">
                  <div><strong>{data.membership.byRole.admin}</strong><small>admin</small></div>
                  <div><strong>{data.membership.byRole.member}</strong><small>member</small></div>
                  <div><strong>{data.membership.byRole.viewer}</strong><small>viewer</small></div>
                  <div><strong>{data.membership.suspended}</strong><small>suspended</small></div>
                </div>
                <p className="branch-note">
                  <PackageCheck size={12} />{" "}
                  {data.marketplace.enabled
                    ? `Marketplace signature trust is enabled for ${data.marketplace.publishers.join(", ")}. ${data.marketplace.revokedEntries.length} revoked ${data.marketplace.revokedEntries.length === 1 ? "entry" : "entries"}.`
                    : "Marketplace installation is disabled. No trusted publisher keys are configured, so no signed package can install."}
                </p>
                <p className="branch-note"><KeyRound size={12} /> Current key <code>{data.keyring.currentKeyId}</code> with {data.keyring.previousKeyCount} previous {data.keyring.previousKeyCount === 1 ? "key" : "keys"} still readable. Remove a previous key only once nothing needs it; dropping a key that still has records is unrecoverable.</p>
              </section>
            </>
          )}
        </div>

        <footer className="settings-footer">
          <span>{data ? `Generated ${new Date(data.generatedAt).toLocaleTimeString()}` : "Administrator role required"}</span>
          <button className="settings-cancel" onClick={refresh} disabled={loading}>{loading ? <LoaderCircle className="spin" size={13} /> : null} Refresh</button>
        </footer>
      </SettingsPageFrame>
  );
}
