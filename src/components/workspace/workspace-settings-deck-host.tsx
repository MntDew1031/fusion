"use client";

import {
  forwardRef,
  memo,
  useCallback,
  useEffect,
  useEffectEvent,
  useImperativeHandle,
  useRef,
  useState,
  type ComponentProps,
  type ReactNode,
} from "react";
import {
  Activity, Archive, Blocks, BookOpen, Cpu, Database, FolderCode, FolderKanban,
  Gauge, History, Plug, Server, Settings, Shield, UserRound, Users, Workflow,
} from "lucide-react";
import { AdminSettings } from "@/components/admin-settings";
import { CitationStorageSettings } from "@/components/citation-storage-settings";
import { ConnectedServersSettings } from "@/components/connected-servers-settings";
import { ExtensionGovernanceSettings } from "@/components/extension-governance-settings";
import { GovernanceAuditSettings } from "@/components/governance-audit-settings";
import { McpSettings } from "@/components/mcp-settings";
import { ModelBudgetSettings } from "@/components/model-budget-settings";
import { ProviderSettings } from "@/components/provider-settings";
import { ProfileView } from "@/components/profile-view";
import { SettingsHub } from "@/components/settings-hub";
import { SettingsDialog, SettingsPageFrame } from "@/components/settings-page-frame";
import { SharedProjectsSettings } from "@/components/shared-projects-settings";
import { SkillSettings } from "@/components/skill-settings";
import { WorkflowSettings } from "@/components/workflow-settings";
import { WorkspaceSettings } from "@/components/workspace-settings";
import { WorkspaceSystemPulse } from "@/components/workspace/workspace-system-pulse";

const SETTINGS_SECTIONS = [
  ["hub", "General", Settings, "settings-hub-title"],
  ["profile", "Account", UserRound, "account-settings-title"],
  ["models", "Models", Cpu, "provider-settings-title"],
  ["memory", "Memory", Database, "memory-settings-title"],
  ["connected-servers", "Connected servers", Server, "connected-servers-settings-title"],
  ["skills", "Skills", Blocks, "skill-settings-title"],
  ["mcp", "MCP", Plug, "mcp-settings-title"],
  ["workflows", "Workflows", Workflow, "workflow-settings-title"],
  ["status", "Status", Activity, "status-settings-title"],
  ["administration", "Admin", Users, "admin-settings-title", "admin"],
  ["workspace", "Workspace", FolderCode, "workspace-connections-title", "code"],
  ["vault", "Backup", Archive, "", "code"],
  ["extension-governance", "Governance", Shield, "extension-governance-title", "code"],
  ["citations", "Citations", BookOpen, "citation-storage-title", "code"],
  ["audit", "Audit", History, "governance-audit-title", "code"],
  ["budget", "Budgets", Gauge, "model-budget-title", "code"],
  ["projects", "Shares", FolderKanban, "shared-project-title", "code"],
] as const;
type SettingsRoute = (typeof SETTINGS_SECTIONS)[number][0];
type SettingsSurface = Exclude<SettingsRoute, "vault">;
type SettingsHubProps = ComponentProps<typeof SettingsHub>;

function settingsDeepLink() {
  const url = new URL(window.location.href);
  return url.searchParams.get("settings")
    ?? url.hash.match(/^#settings(?:[=/](.*))?$/)?.[1]
    ?? url.pathname.match(/^\/settings(?:\/([^/]+))?\/?$/)?.[1]
    ?? (url.hash === "#settings" || /^\/settings\/?$/.test(url.pathname) ? "hub" : null);
}
type ProviderSettingsProps = Omit<ComponentProps<typeof ProviderSettings>, "onClose" | "onSave"> & {
  readonly onSave: ComponentProps<typeof ProviderSettings>["onSave"];
};
type WorkspaceSettingsProps = Omit<ComponentProps<typeof WorkspaceSettings>, "onClose" | "onSave"> & {
  readonly onSave: ComponentProps<typeof WorkspaceSettings>["onSave"];
};

function restoreFocusAfterDialogClose(target: HTMLElement | null) {
  if (!target) return;

  const restoreWhenUnclaimed = () => {
    if (!target.isConnected) return;
    const activeElement = document.activeElement;
    const focusIsUnclaimed = activeElement === null
      || activeElement === document.body
      || activeElement === document.documentElement;
    if (focusIsUnclaimed || activeElement === target) {
      target.focus({ preventScroll: true });
    }
  };

  // WebKit can move focus back to the document root after React removes an
  // aria-modal surface, even when the opener was focused in the first frame.
  // Restore across the modal teardown frames, then make one bounded fallback
  // attempt. The guard above never steals focus if the user has already moved
  // to another control.
  window.requestAnimationFrame(() => {
    restoreWhenUnclaimed();
    window.requestAnimationFrame(restoreWhenUnclaimed);
  });
  // Native Safari can perform a second accessibility-focus reset well after
  // the visual dialog has disappeared. Keep the recovery bounded, but cover
  // that delayed WebKit teardown window. Every attempt is conditional, so a
  // keyboard user who has already moved focus is never pulled back.
  [120, 350, 750, 1_500].forEach((delay) => {
    window.setTimeout(restoreWhenUnclaimed, delay);
  });
}

export interface WorkspaceSettingsMemoryTarget {
  readonly workspaceKey: string;
  readonly workspaceLabel: string;
  readonly initialPath?: string | null;
  readonly serverSelection?: string;
}

export interface WorkspaceSettingsDeckHostHandle {
  readonly openHub: (opener?: HTMLElement | null) => void;
  readonly openProvider: () => void;
  readonly openWorkspace: () => void;
  readonly openStatus: (opener?: HTMLElement | null) => void;
  readonly openConnectedServers: (startAdding?: boolean) => void;
  readonly openMemory: (target?: Partial<WorkspaceSettingsMemoryTarget>) => void;
  readonly closeAll: () => void;
}

export interface WorkspaceSettingsDeckHostProps {
  readonly hub: SettingsHubProps;
  readonly canAdminister: boolean;
  readonly status: Omit<ComponentProps<typeof WorkspaceSystemPulse>, "workspaceKey">;
  readonly provider: ProviderSettingsProps;
  readonly workspace: WorkspaceSettingsProps;
  readonly memory: WorkspaceSettingsMemoryTarget;
  readonly onShowMemory: (target: WorkspaceSettingsMemoryTarget) => void;
  readonly profile: Omit<ComponentProps<typeof ProfileView>, "onBack" | "embedded">;
  readonly onShowMemoryGalaxy: () => void;
  readonly onOpenChatShares: () => void;
  readonly onShowWorkspaceVault: () => void;
  readonly onUseWorkflowPrompt: (prompt: string) => void;
}

/**
 * Owns the complete Settings surface stack. Route selection and close events
 * stay inside this leaf controller instead of rerendering the workbench shell,
 * Monaco, browser frames, or active transcripts.
 */
export const WorkspaceSettingsDeckHost = memo(forwardRef<WorkspaceSettingsDeckHostHandle, WorkspaceSettingsDeckHostProps>(function WorkspaceSettingsDeckHost({
  hub,
  canAdminister,
  status,
  provider,
  workspace,
  memory,
  onShowMemory,
  profile,
  onShowMemoryGalaxy,
  onOpenChatShares,
  onShowWorkspaceVault,
  onUseWorkflowPrompt,
}, ref) {
  const [activeSurface, setActiveSurface] = useState<SettingsSurface | null>(null);
  const [showSectionOnPhone, setShowSectionOnPhone] = useState(false);
  const [startAddingServer, setStartAddingServer] = useState(false);
  const restoreFocusTargetRef = useRef<HTMLElement | null>(null);

  const rememberFocusTarget = useCallback((opener?: HTMLElement | null) => {
    if (restoreFocusTargetRef.current?.isConnected) return;
    if (opener?.isConnected) {
      restoreFocusTargetRef.current = opener;
      return;
    }
    const activeElement = document.activeElement;
    if (activeElement instanceof HTMLElement && activeElement !== document.body) {
      restoreFocusTargetRef.current = activeElement;
    }
  }, []);
  const openHub = useCallback((opener?: HTMLElement | null) => {
    rememberFocusTarget(opener);
    setShowSectionOnPhone(false);
    setActiveSurface("hub");
  }, [rememberFocusTarget]);
  const openProvider = useCallback(() => {
    rememberFocusTarget();
    setShowSectionOnPhone(true);
    setActiveSurface("models");
  }, [rememberFocusTarget]);
  const openStatus = useCallback((opener?: HTMLElement | null) => {
    rememberFocusTarget(opener);
    setShowSectionOnPhone(true);
    setActiveSurface("status");
  }, [rememberFocusTarget]);
  const openConnectedServers = useCallback((startAdding = false) => {
    rememberFocusTarget();
    setStartAddingServer(startAdding);
    setShowSectionOnPhone(true);
    setActiveSurface("connected-servers");
  }, [rememberFocusTarget]);
  const openWorkspace = useCallback(() => {
    if (!hub.codeWorkspaceEnabled) {
      openHub();
      return;
    }
    rememberFocusTarget();
    setShowSectionOnPhone(true);
    setActiveSurface("workspace");
  }, [hub.codeWorkspaceEnabled, openHub, rememberFocusTarget]);
  const openMemory = useCallback((target: Partial<WorkspaceSettingsMemoryTarget> = {}) => {
    setActiveSurface(null);
    restoreFocusTargetRef.current = null;
    onShowMemory({
      workspaceKey: target.workspaceKey ?? memory.workspaceKey,
      workspaceLabel: target.workspaceLabel ?? memory.workspaceLabel,
      initialPath: target.initialPath ?? null,
    });
  }, [memory.workspaceKey, memory.workspaceLabel, onShowMemory]);
  const closeAll = useCallback(() => {
    setActiveSurface(null);
    const target = restoreFocusTargetRef.current;
    restoreFocusTargetRef.current = null;
    restoreFocusAfterDialogClose(target);
  }, []);

  useImperativeHandle(ref, () => ({
    openHub,
    openProvider,
    openWorkspace,
    openStatus,
    openConnectedServers,
    openMemory,
    closeAll,
  }), [closeAll, openConnectedServers, openHub, openMemory, openProvider, openStatus, openWorkspace]);

  const navigate = useCallback((requested: string) => {
    if (requested === "connected-servers") setStartAddingServer(false);
    const section = SETTINGS_SECTIONS.find(([route, label]) => route === requested || label.toLowerCase().replaceAll(" ", "-") === requested);
    const availability = section?.[4];
    const route = (availability === "code" && !hub.codeWorkspaceEnabled)
      || (availability === "admin" && !canAdminister)
      ? "hub"
      : section?.[0] ?? (requested === "pulse" || requested === "system-pulse" ? "status" : "hub");
    if (route === "vault") {
      closeAll();
      onShowWorkspaceVault();
      return;
    }
    rememberFocusTarget();
    setActiveSurface(route);
    setShowSectionOnPhone(true);
  }, [canAdminister, closeAll, hub.codeWorkspaceEnabled, onShowWorkspaceVault, rememberFocusTarget]);

  const openFromUrl = useEffectEvent(() => {
    const route = settingsDeepLink();
    if (route !== null) navigate(route);
  });
  useEffect(() => {
    const followSettingsLink = () => openFromUrl();
    followSettingsLink();
    window.addEventListener("hashchange", followSettingsLink);
    window.addEventListener("popstate", followSettingsLink);
    return () => {
      window.removeEventListener("hashchange", followSettingsLink);
      window.removeEventListener("popstate", followSettingsLink);
    };
  }, []);

  if (!activeSurface) return null;
  let page: ReactNode;
  switch (activeSurface) {
    case "hub":
      page = <SettingsHub {...hub} />;
      break;
    case "profile":
      page = <SettingsPageFrame className="account-settings">
        <header className="settings-header"><h2 id="account-settings-title">Account</h2></header>
        <ProfileView {...profile} embedded onBack={closeAll} />
      </SettingsPageFrame>;
      break;
    case "memory":
      page = <SettingsPageFrame className="memory-settings-page">
        <header className="settings-header"><h2 id="memory-settings-title">Memory</h2></header>
        <div className="settings-hub-body">
          <section className="settings-section">
            <h3>Memory Vault</h3>
            <div className="mac-settings-actions">
              <button type="button" onClick={() => openMemory()}>Open Memory Vault editor</button>
              <button type="button" onClick={() => { closeAll(); onShowMemoryGalaxy(); }}>Open Memory Galaxy</button>
            </div>
          </section>
        </div>
      </SettingsPageFrame>;
      break;
    case "connected-servers":
      page = <SettingsPageFrame className="connected-servers-settings">
        <header className="settings-header"><h2 id="connected-servers-settings-title">Connected servers</h2></header>
        <ConnectedServersSettings workspaceKey={memory.workspaceKey} serverSelection={memory.serverSelection} startAddingServer={startAddingServer} onAddServer={() => navigate("workspace")} />
      </SettingsPageFrame>;
      break;
    case "status":
      page = <SettingsPageFrame className="status-settings-page">
        <header className="settings-header"><h2 id="status-settings-title">Status</h2></header>
        <WorkspaceSystemPulse {...status} workspaceKey={memory.workspaceKey} />
      </SettingsPageFrame>;
      break;
    case "models":
      page = <ProviderSettings {...provider} onClose={closeAll} />;
      break;
    case "workspace":
      page = <WorkspaceSettings {...workspace} onClose={closeAll} onSave={async (value, load) => { await workspace.onSave(value, load); closeAll(); }} />;
      break;
    case "citations":
      page = <CitationStorageSettings />;
      break;
    case "audit":
      page = <GovernanceAuditSettings />;
      break;
    case "budget":
      page = <ModelBudgetSettings onClose={closeAll} />;
      break;
    case "extension-governance":
      page = <ExtensionGovernanceSettings />;
      break;
    case "projects":
      page = <SharedProjectsSettings onOpenChatShares={() => { closeAll(); onOpenChatShares(); }} />;
      break;
    case "skills":
      page = <SkillSettings workspaceKey={memory.workspaceKey} workspaceLabel={memory.workspaceLabel} />;
      break;
    case "workflows":
      page = <WorkflowSettings workspaceKey={memory.workspaceKey} workspaceLabel={memory.workspaceLabel} onUsePrompt={(prompt) => { onUseWorkflowPrompt(prompt); closeAll(); }} />;
      break;
    case "mcp":
      page = <McpSettings workspaceKey={memory.workspaceKey} workspaceLabel={memory.workspaceLabel} />;
      break;
    case "administration":
      page = <AdminSettings />;
      break;
  }
  const navigation = (
    <nav className="mac-settings-navigation" aria-label="Settings section">
      {SETTINGS_SECTIONS.filter(([, , , , availability]) =>
        (availability !== "code" || hub.codeWorkspaceEnabled) && (availability !== "admin" || canAdminister)
      ).map(([route, label, Icon]) => (
        <button type="button" key={route} aria-current={activeSurface === route ? "page" : undefined} onClick={() => navigate(route)}>
          <Icon size={16} aria-hidden="true" />
          <span>{label}</span>
        </button>
      ))}
    </nav>
  );
  const titleId = activeSurface === "hub" ? undefined : SETTINGS_SECTIONS.find(([route]) => route === activeSurface)?.[3];
  return (
    <SettingsDialog titleId={titleId} showSectionOnPhone={showSectionOnPhone} navigation={navigation}
      onBack={() => setShowSectionOnPhone(false)} onClose={closeAll}>
      {page}
    </SettingsDialog>
  );
}));

WorkspaceSettingsDeckHost.displayName = "WorkspaceSettingsDeckHost";
