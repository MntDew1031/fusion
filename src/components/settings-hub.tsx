"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import { LoaderCircle, PanelLeft, PanelRight, ShieldCheck } from "lucide-react";
import { useMemo, useState } from "react";
import { ThemePreference } from "@/components/theme-preference";
import type { UserToolPolicy } from "@/lib/agent-access";

export type InterfaceDensity = "comfortable" | "compact";
export type EditorSide = "left" | "right";

export function SettingsHub({
  codeWorkspaceEnabled,
  density,
  editorSide,
  toolPolicy,
  maximumToolPolicy,
  onDensityChange,
  onEditorSideChange,
  onToolPolicySave,
}: {
  codeWorkspaceEnabled: boolean;
  density: InterfaceDensity;
  editorSide: EditorSide;
  toolPolicy: UserToolPolicy;
  maximumToolPolicy: UserToolPolicy;
  onDensityChange: (density: InterfaceDensity) => void;
  onEditorSideChange: (side: EditorSide) => void;
  onToolPolicySave: (policy: UserToolPolicy) => Promise<void>;
}) {
  const [policyDraft, setPolicyDraft] = useState(toolPolicy);
  const [policySaving, setPolicySaving] = useState(false);
  const [policyError, setPolicyError] = useState<string | null>(null);
  const policyDirty = useMemo(
    () => JSON.stringify(policyDraft) !== JSON.stringify(toolPolicy),
    [policyDraft, toolPolicy],
  );
  const policyRows: Array<{
    key: "fileEdits" | "verification" | "agentCommands";
    label: string;
    detail: string;
  }> = [
    { key: "fileEdits", label: codeWorkspaceEnabled ? "File edits" : "Memory writes", detail: codeWorkspaceEnabled ? "Create and update workspace files proposed by the agent" : "Create and update Memory Vault notes proposed by the agent" },
    ...(codeWorkspaceEnabled ? [
      { key: "verification", label: "Verification", detail: "Run bounded checks through Fusion's durable workflow" },
      { key: "agentCommands", label: "Agent commands", detail: "Execute bounded commands requested by the agent" },
    ] as const : []),
  ];

  const savePolicy = async () => {
    setPolicySaving(true);
    setPolicyError(null);
    try {
      await onToolPolicySave(policyDraft);
    } catch (error) {
      setPolicyError(error instanceof Error ? error.message : "The policy could not be saved.");
    } finally {
      setPolicySaving(false);
    }
  };

  return (
    <SettingsPageFrame className={codeWorkspaceEnabled ? "settings-hub" : "settings-hub companion-general-settings"}>
        <header className="settings-header">
          <h2>General</h2>
        </header>

        <div className="settings-hub-body" tabIndex={0} aria-label="Settings options">
          <section className="settings-section" aria-labelledby="appearance-title">
            <h3 id="appearance-title">Appearance</h3>
            <ThemePreference />
          </section>
          <section className="settings-section" aria-labelledby="interface-scale-title">
            <h3 id="interface-scale-title">Interface scale</h3>
            <div className="density-options" role="radiogroup" aria-label="Interface scale">
              <button role="radio" aria-checked={density === "comfortable"} className={density === "comfortable" ? "active" : ""} onClick={() => onDensityChange("comfortable")}>
                <strong>Comfortable</strong>{codeWorkspaceEnabled && <span>Larger text, controls, and spacing</span>}
              </button>
              <button role="radio" aria-checked={density === "compact"} className={density === "compact" ? "active" : ""} onClick={() => onDensityChange("compact")}>
                <strong>Compact</strong>{codeWorkspaceEnabled && <span>Smaller controls and tighter spacing</span>}
              </button>
            </div>
          </section>

          {codeWorkspaceEnabled && <section className="settings-section" aria-labelledby="workspace-arrangement-title">
            <div className="settings-section-heading"><PanelLeft size={18} /><div><h3 id="workspace-arrangement-title">Workspace arrangement</h3><p>Choose where the IDE sits when code and chat share the screen.</p></div></div>
            <div className="layout-options" role="radiogroup" aria-label="IDE position">
              <button role="radio" aria-checked={editorSide === "left"} className={editorSide === "left" ? "active" : ""} onClick={() => onEditorSideChange("left")}>
                <PanelLeft size={19} aria-hidden="true" /><span><strong>IDE on left</strong><small>Code first, conversation alongside</small></span>
              </button>
              <button role="radio" aria-checked={editorSide === "right"} className={editorSide === "right" ? "active" : ""} onClick={() => onEditorSideChange("right")}>
                <PanelRight size={19} aria-hidden="true" /><span><strong>IDE on right</strong><small>Conversation first, code alongside</small></span>
              </button>
            </div>
          </section>}

          <section className="settings-section" aria-labelledby="agent-policy-title">
            <div className="settings-section-heading"><ShieldCheck size={18} /><div><h3 id="agent-policy-title">Approve for me policy</h3><p>Choose which tool categories run without a prompt when the composer is set to Approve for me. Ask mode always asks; Full Access remains session-only.</p></div></div>
            <div className="tool-policy-list">
              {policyRows.map(({ key, label, detail }) => {
                const allowAvailable = maximumToolPolicy[key] === "allow";
                return (
                  <div className="tool-policy-row" key={key}>
                    <span><strong>{label}</strong><small>{detail}</small></span>
                    <div role="radiogroup" aria-label={`${label} approval policy`}>
                      <button type="button" role="radio" aria-checked={policyDraft[key] === "ask"} className={policyDraft[key] === "ask" ? "active" : ""} onClick={() => setPolicyDraft((current) => ({ ...current, [key]: "ask" }))}>Ask</button>
                      <button type="button" role="radio" aria-checked={policyDraft[key] === "allow"} className={policyDraft[key] === "allow" ? "active" : ""} disabled={!allowAvailable} title={allowAvailable ? `Allow ${label.toLowerCase()}` : "Restricted by the deployment operator"} onClick={() => setPolicyDraft((current) => ({ ...current, [key]: "allow" }))}>Allow</button>
                    </div>
                    {!allowAvailable && <em>Operator requires approval</em>}
                  </div>
                );
              })}
            </div>
            <div className="tool-policy-save-row">
              <span role="status">{policyError ?? (policyDirty ? "Unsaved policy changes" : "Policy saved to your Fusion identity")}</span>
              <button type="button" disabled={!policyDirty || policySaving} onClick={savePolicy}>{policySaving ? <LoaderCircle className="spin" size={14} /> : null}{policySaving ? "Saving" : "Save policy"}</button>
            </div>
          </section>

          <section className="settings-section" aria-labelledby="settings-shortcuts-title">
            <h3 id="settings-shortcuts-title">Keyboard shortcuts</h3>
            <dl className="settings-keyboard-shortcuts">
              <div><dt>Send message</dt><dd><kbd>Enter</kbd></dd></div>
              <div><dt>Start a new line</dt><dd><kbd>Shift</kbd> + <kbd>Enter</kbd></dd></div>
            </dl>
          </section>
        </div>
      </SettingsPageFrame>
  );
}
