"use client";

import { useEffect, useState } from "react";
import type { DeploymentPayload } from "@/hooks/use-deployment-status-controller";
import type { AgentAccessMode } from "@/lib/agent-access";
import styles from "./workspace-system-pulse.module.css";

const approvalLabels: Record<AgentAccessMode, string> = {
  ask: "Ask for approval",
  "approve-edits": "Approve for me",
  "full-access": "Full access",
};

interface WorkspaceSystemPulseProps {
  readonly workspaceKey: string;
  readonly modelReady: boolean;
  readonly modelName: string;
  readonly modelUnavailableReason?: string;
  readonly deployment: DeploymentPayload | null;
  readonly identity?: { email?: string | null; organizationId?: string | null; role?: string | null } | null;
  readonly approvalMode: AgentAccessMode;
  readonly canExportSession: boolean;
  readonly onExportSession: () => void;
}

export function WorkspaceSystemPulse({
  workspaceKey,
  modelReady,
  modelName,
  modelUnavailableReason,
  deployment,
  identity,
  approvalMode,
  canExportSession,
  onExportSession,
}: WorkspaceSystemPulseProps) {
  const [memoryCount, setMemoryCount] = useState<number | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    const query = new URLSearchParams({ workspaceKey });
    void fetch(`/api/connected-servers?${query}`, { cache: "no-store", signal: controller.signal })
      .then(async (response) => {
        if (!response.ok) return;
        const payload = await response.json() as { servers?: { kind: string; memoryCount: number }[] };
        if (!controller.signal.aborted) setMemoryCount(payload.servers?.find(({ kind }) => kind === "local")?.memoryCount ?? null);
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, [workspaceKey]);

  return (
    <div className={styles.content}>
      <dl className={styles.rows}>
        <div>
          <dt>Model</dt>
          <dd><strong>{modelName}</strong><span>{modelReady ? "Available" : "Unavailable"}</span>
            {!modelReady && modelUnavailableReason && <small>{modelUnavailableReason}</small>}
          </dd>
        </div>
        <div>
          <dt>Memory</dt>
          <dd><strong>Server vault</strong><span>{memoryCount === null ? "Note count unavailable" : `${memoryCount} ${memoryCount === 1 ? "note" : "notes"}`}</span></dd>
        </div>
        <div>
          <dt>Sign-in</dt>
          <dd><strong>{deployment?.identity?.enabled || identity?.email ? "WorkOS" : "Local profile"}</strong>
            {identity?.email && <span>Signed in as {identity.email}</span>}
          </dd>
        </div>
        <div>
          <dt>Organisation</dt>
          <dd>{identity?.organizationId ? identity.role ?? "Member" : "Personal account"}</dd>
        </div>
        <div>
          <dt>Agent browser</dt>
          <dd>{deployment?.browserRuntime?.enabled ? "Ready" : "Not ready"}</dd>
        </div>
        <div>
          <dt>Approvals</dt>
          <dd>{approvalLabels[approvalMode]}</dd>
        </div>
      </dl>
      <button type="button" className={styles.export} disabled={!canExportSession} onClick={onExportSession}>Export session</button>
    </div>
  );
}
