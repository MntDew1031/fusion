import {
  Check,
  ChevronDown,
  Code2,
  Folder,
  GitBranch,
  Info,
  Monitor,
  Orbit,
} from "lucide-react";
import { useRef } from "react";
import type { FusionAgentMode } from "@/hooks/use-fusion-chat";
import { MemoryWriteFolderPicker } from "@/components/memory-write-folder-picker";
import {
  ContextOverflowInspector,
} from "@/components/chat/context-overflow-inspector";
import type { ContextContribution } from "@/lib/context-contributions";
import type { resolveModelContext } from "@/lib/provider-model";

const AGENT_MODES: readonly {
  value: FusionAgentMode;
  label: string;
  description: string;
}[] = [
  { value: "auto", label: "Auto", description: "Fusion chooses the right approach for each request." },
  { value: "plan", label: "Plan", description: "Inspect and map the work without changing files." },
  { value: "build", label: "Build", description: "Implement requested changes behind the human gate." },
  { value: "review", label: "Review", description: "Audit correctness, security, and regressions." },
] as const;

export interface ComposerStatusBarProps {
  codeWorkspaceEnabled: boolean;
  mode: FusionAgentMode;
  menuOpen: boolean;
  estimatedContextTokens: number;
  modelContext: ReturnType<typeof resolveModelContext>;
  contextContributions: readonly ContextContribution[];
  contextInspectorOpen: boolean;
  onMenuOpenChange: (open: boolean) => void;
  onModeChange: (mode: FusionAgentMode) => void;
  onContextInspectorOpenChange: (open: boolean) => void;
  onContextContributionAction: (contribution: ContextContribution) => void;
}

export function ComposerStatusBar({
  codeWorkspaceEnabled,
  mode,
  menuOpen,
  onMenuOpenChange,
  onModeChange,
}: ComposerStatusBarProps) {
  if (!codeWorkspaceEnabled) return null;

  const activeMode = AGENT_MODES.find((candidate) => candidate.value === mode) ?? AGENT_MODES[0];

  return (
    <div className="composer-manifold">
      <div className="agent-mode-picker" onKeyDown={(event) => { if (event.key === "Escape") onMenuOpenChange(false); }}>
        {menuOpen && <button type="button" className="agent-mode-dismiss" aria-label="Close agent mode menu" onClick={() => onMenuOpenChange(false)} />}
        <button
          type="button"
          className="agent-mode-trigger"
          aria-haspopup="menu"
          aria-expanded={menuOpen}
          onClick={() => onMenuOpenChange(!menuOpen)}
        >
          <Orbit size={12} /><span>{activeMode.label}</span><ChevronDown size={12} />
        </button>
        {menuOpen && (
          <div className="agent-mode-menu" role="menu" aria-label="Agent operating mode">
            <header><strong>Operating mode</strong><span>Auto keeps this out of your way.</span></header>
            {AGENT_MODES.map((candidate) => (
              <button
                type="button"
                role="menuitemradio"
                aria-checked={mode === candidate.value}
                key={candidate.value}
                className={mode === candidate.value ? "active" : ""}
                onClick={() => { onModeChange(candidate.value); onMenuOpenChange(false); }}
              >
                <i />
                <span><strong>{candidate.label}</strong><small>{candidate.description}</small></span>
                {mode === candidate.value && <Check size={14} />}
              </button>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}

export function ComposerContextInspector({
  estimatedContextTokens,
  modelContext,
  contextContributions,
  contextInspectorOpen,
  onContextInspectorOpenChange,
  onContextContributionAction,
}: ComposerStatusBarProps) {
  const triggerRef = useRef<HTMLButtonElement>(null);
  const { inputBudgetTokens, source } = modelContext;
  const estimated = Math.min(estimatedContextTokens, inputBudgetTokens);
  const label = `${estimatedContextTokens.toLocaleString()} estimated tokens of ${inputBudgetTokens.toLocaleString()} available${source === "unknown" ? " · Unknown size" : source === "override" ? " · Set by you" : ""}`;

  return (
    <div className="context-inspector-anchor">
      <button
        ref={triggerRef}
        type="button"
        className="context-inspector-trigger"
        aria-haspopup="dialog"
        aria-expanded={contextInspectorOpen}
        aria-label="Inspect prompt context contributions"
        title={label}
        onClick={() => onContextInspectorOpenChange(!contextInspectorOpen)}
      >
        <Info size={14} aria-hidden="true" />
      </button>
      <meter className="sr-only" aria-label="Context used" aria-valuemax={inputBudgetTokens} aria-valuetext={label} min={0} max={inputBudgetTokens} value={estimated} />
      <ContextOverflowInspector
        open={contextInspectorOpen}
        contributions={contextContributions}
        estimatedContextTokens={estimatedContextTokens}
        modelContext={modelContext}
        onOpenChange={(open) => {
          onContextInspectorOpenChange(open);
          if (!open) triggerRef.current?.focus();
        }}
        onContributionAction={onContextContributionAction}
      />
    </div>
  );
}

export interface ComposerContextBarProps {
  codeWorkspaceEnabled: boolean;
  workspaceLabel: string;
  memoryWorkspaceKey: string;
  memoryWorkspaceLabel: string;
  activeFilePath: string | null;
  selectionLabel: string;
  gitBranch: string | null;
  onBrowseWorkspace: () => void;
  onOpenMemoryVault: () => void;
  onOpenActiveFile: () => void;
  onInspectSelection: () => void;
  onOpenBranchPicker: () => void;
}

export function ComposerContextBar({
  codeWorkspaceEnabled,
  workspaceLabel,
  memoryWorkspaceKey,
  memoryWorkspaceLabel,
  activeFilePath,
  selectionLabel,
  gitBranch,
  onBrowseWorkspace,
  onOpenMemoryVault,
  onOpenActiveFile,
  onInspectSelection,
  onOpenBranchPicker,
}: ComposerContextBarProps) {
  if (!codeWorkspaceEnabled) return null;

  return (
    <div className="composer-context" aria-label="Prompt context">
      <button type="button" data-action="browse-prompt-workspace" onClick={onBrowseWorkspace} title="Browse workspace files"><Folder size={13} /><span>{workspaceLabel}</span><ChevronDown size={11} /></button>
      <MemoryWriteFolderPicker workspaceKey={memoryWorkspaceKey} workspaceLabel={memoryWorkspaceLabel} onOpenVault={onOpenMemoryVault} />
      <button type="button" disabled={!activeFilePath} onClick={onOpenActiveFile} title={activeFilePath ? "Open active file" : "No file selected"}><Code2 size={13} /><span>{activeFilePath ?? "No file selected"}</span></button>
      <button type="button" onClick={onInspectSelection} title="Inspect editor selection"><Monitor size={13} /><span>{selectionLabel}</span></button>
      {gitBranch && <button type="button" onClick={onOpenBranchPicker} title="Change branch"><GitBranch size={13} /><span>{gitBranch}</span></button>}
    </div>
  );
}
