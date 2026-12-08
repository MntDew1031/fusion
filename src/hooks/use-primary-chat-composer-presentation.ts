"use client";

import { useMemo } from "react";
import type { PrimaryChatWorkspacePaneProps } from "@/components/chat/primary-chat-workspace-pane";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import type { SubscriptionRuntime } from "@/lib/provider-config";

type ComposerProps = PrimaryChatWorkspacePaneProps["composer"];
type StatusBarProps = ComposerProps["statusBar"];
type ContextExplorerProps = NonNullable<ComposerProps["contextExplorer"]>;
type ContextBarProps = ComposerProps["contextBar"];
type InputShellProps = ComposerProps["inputShell"];

export interface PrimaryChatComposerPresentationOptions {
  readonly codeWorkspaceEnabled: boolean;
  readonly onSubmit: ComposerProps["onSubmit"];
  readonly statusBar: Omit<StatusBarProps,
    "codeWorkspaceEnabled" | "onMenuOpenChange" | "onModeChange" |
    "onContextInspectorOpenChange" | "onContextContributionAction"
  > & Pick<StatusBarProps,
    "onMenuOpenChange" | "onModeChange" | "onContextInspectorOpenChange" |
    "onContextContributionAction"
  >;
  readonly contextExplorer: {
    readonly open: boolean;
    readonly workspaceLabel: string;
    readonly query: ContextExplorerProps["query"];
    readonly rows: ContextExplorerProps["rows"];
    readonly files: ContextExplorerProps["files"];
    readonly activePath: ContextExplorerProps["activePath"];
    readonly expandedFolders: ContextExplorerProps["expandedFolders"];
    readonly onQueryChange: ContextExplorerProps["onQueryChange"];
    readonly onToggleDirectory: ContextExplorerProps["onToggleDirectory"];
    readonly onOpenFile: ContextExplorerProps["onOpenFile"];
    readonly onOpenFullIde: ContextExplorerProps["onOpenFullIde"];
    readonly onOpenWorkspaceSettings: ContextExplorerProps["onOpenWorkspaceSettings"];
    readonly onClose: ContextExplorerProps["onClose"];
  };
  readonly contextBar: {
    readonly workspaceMode: "browser" | "server";
    readonly connectionId: string | null | undefined;
    readonly workspaceRoot: string;
    readonly serverLabel: string;
    readonly activeFilePath: ContextBarProps["activeFilePath"];
    readonly selectionLabel: ContextBarProps["selectionLabel"];
    readonly gitBranch: ContextBarProps["gitBranch"];
    readonly onBrowseWorkspace: ContextBarProps["onBrowseWorkspace"];
    readonly onOpenMemoryVault: ContextBarProps["onOpenMemoryVault"];
    readonly onOpenActiveFile: ContextBarProps["onOpenActiveFile"];
    readonly onInspectSelection: ContextBarProps["onInspectSelection"];
    readonly onOpenBranchPicker: ContextBarProps["onOpenBranchPicker"];
  };
  readonly inputShell: Omit<InputShellProps, "automaticModel" | "codeWorkspaceEnabled"> & {
    readonly subscriptionRuntime: SubscriptionRuntime | null | undefined;
  };
  readonly modelToolsUnavailable?: boolean;
}

export function usePrimaryChatComposerPresentation(
  options: PrimaryChatComposerPresentationOptions,
): ComposerProps {
  return useMemo(() => {
    const subscriptionRuntime = options.inputShell.subscriptionRuntime;
    const automaticModel = subscriptionRuntime ? {
      id: subscriptionRuntime === "codex-subscription"
        ? "codex-auto"
        : "claude-code-auto",
      label: subscriptionRuntime === "codex-subscription"
        ? "ChatGPT / Automatic"
        : "Claude / Automatic",
      detail: "Let the provider choose",
    } : undefined;

    return {
      onSubmit: options.onSubmit,
      modelToolsUnavailable: options.modelToolsUnavailable,
      statusBar: {
        codeWorkspaceEnabled: options.codeWorkspaceEnabled,
        mode: options.statusBar.mode,
        menuOpen: options.statusBar.menuOpen,
        estimatedContextTokens: options.statusBar.estimatedContextTokens,
        modelContext: options.statusBar.modelContext,
        contextContributions: options.statusBar.contextContributions,
        contextInspectorOpen: options.statusBar.contextInspectorOpen,
        onMenuOpenChange: options.statusBar.onMenuOpenChange,
        onModeChange: options.statusBar.onModeChange,
        onContextInspectorOpenChange: options.statusBar.onContextInspectorOpenChange,
        onContextContributionAction: options.statusBar.onContextContributionAction,
      },
      contextExplorer: options.codeWorkspaceEnabled && options.contextExplorer.open ? {
        workspaceLabel: options.contextExplorer.workspaceLabel,
        query: options.contextExplorer.query,
        rows: options.contextExplorer.rows,
        files: options.contextExplorer.files,
        activePath: options.contextExplorer.activePath,
        expandedFolders: options.contextExplorer.expandedFolders,
        onQueryChange: options.contextExplorer.onQueryChange,
        onToggleDirectory: options.contextExplorer.onToggleDirectory,
        onOpenFile: options.contextExplorer.onOpenFile,
        onOpenFullIde: options.contextExplorer.onOpenFullIde,
        onOpenWorkspaceSettings: options.contextExplorer.onOpenWorkspaceSettings,
        onClose: options.contextExplorer.onClose,
      } : null,
      contextBar: {
        codeWorkspaceEnabled: options.codeWorkspaceEnabled,
        workspaceLabel: options.contextBar.workspaceMode === "server"
          ? options.contextBar.serverLabel
          : "Fusion",
        memoryWorkspaceKey: memoryWorkspaceKey(
          options.contextBar.workspaceMode,
          options.contextBar.connectionId ?? undefined,
          options.contextBar.workspaceRoot,
        ),
        memoryWorkspaceLabel: options.contextBar.workspaceMode === "server"
          ? options.contextBar.serverLabel
          : "Browser workspace",
        activeFilePath: options.contextBar.activeFilePath,
        selectionLabel: options.contextBar.selectionLabel,
        gitBranch: options.contextBar.gitBranch,
        onBrowseWorkspace: options.contextBar.onBrowseWorkspace,
        onOpenMemoryVault: options.contextBar.onOpenMemoryVault,
        onOpenActiveFile: options.contextBar.onOpenActiveFile,
        onInspectSelection: options.contextBar.onInspectSelection,
        onOpenBranchPicker: options.contextBar.onOpenBranchPicker,
      },
      inputShell: {
        codeWorkspaceEnabled: options.codeWorkspaceEnabled,
        input: options.inputShell.input,
        attachments: options.inputShell.attachments,
        accessMode: options.inputShell.accessMode,
        maximumAccessMode: options.inputShell.maximumAccessMode,
        approveForMeSummary: options.inputShell.approveForMeSummary,
        pendingApprovals: options.inputShell.pendingApprovals,
        selectedModelId: options.inputShell.selectedModelId,
        models: options.inputShell.models,
        automaticModel,
        modelOnline: options.inputShell.modelOnline,
        providerOffline: options.inputShell.providerOffline,
        modelCatalogStaleSince: options.inputShell.modelCatalogStaleSince,
        modelUnavailableReason: options.inputShell.modelUnavailableReason,
        showModelReasoning: options.inputShell.showModelReasoning,
        onShowModelReasoningChange: options.inputShell.onShowModelReasoningChange,
        running: options.inputShell.running,
        onInputChange: options.inputShell.onInputChange,
        onInputKeyDown: options.inputShell.onInputKeyDown,
        onRemoveAttachment: options.inputShell.onRemoveAttachment,
        onBrowseFiles: options.inputShell.onBrowseFiles,
        onBrowseFolder: options.inputShell.onBrowseFolder,
        onOpenPromptReactor: options.inputShell.onOpenPromptReactor,
        onOpenCommandDeck: options.inputShell.onOpenCommandDeck,
        onAccessModeChange: options.inputShell.onAccessModeChange,
        onModelChange: options.inputShell.onModelChange,
        onManageModels: options.inputShell.onManageModels,
        onStop: options.inputShell.onStop,
      },
    };
  }, [
    options.codeWorkspaceEnabled,
    options.contextBar.activeFilePath,
    options.contextBar.connectionId,
    options.contextBar.gitBranch,
    options.contextBar.onBrowseWorkspace,
    options.contextBar.onInspectSelection,
    options.contextBar.onOpenActiveFile,
    options.contextBar.onOpenBranchPicker,
    options.contextBar.onOpenMemoryVault,
    options.contextBar.selectionLabel,
    options.contextBar.serverLabel,
    options.contextBar.workspaceMode,
    options.contextBar.workspaceRoot,
    options.contextExplorer.activePath,
    options.contextExplorer.expandedFolders,
    options.contextExplorer.files,
    options.contextExplorer.onClose,
    options.contextExplorer.onOpenFile,
    options.contextExplorer.onOpenFullIde,
    options.contextExplorer.onOpenWorkspaceSettings,
    options.contextExplorer.onQueryChange,
    options.contextExplorer.onToggleDirectory,
    options.contextExplorer.open,
    options.contextExplorer.query,
    options.contextExplorer.rows,
    options.contextExplorer.workspaceLabel,
    options.modelToolsUnavailable,
    options.inputShell.accessMode,
    options.inputShell.approveForMeSummary,
    options.inputShell.attachments,
    options.inputShell.maximumAccessMode,
    options.inputShell.modelOnline,
    options.inputShell.providerOffline,
    options.inputShell.modelCatalogStaleSince,
    options.inputShell.modelUnavailableReason,
    options.inputShell.showModelReasoning,
    options.inputShell.onShowModelReasoningChange,
    options.inputShell.models,
    options.inputShell.onAccessModeChange,
    options.inputShell.onBrowseFiles,
    options.inputShell.onBrowseFolder,
    options.inputShell.onInputChange,
    options.inputShell.onInputKeyDown,
    options.inputShell.onManageModels,
    options.inputShell.onModelChange,
    options.inputShell.onOpenCommandDeck,
    options.inputShell.onOpenPromptReactor,
    options.inputShell.onRemoveAttachment,
    options.inputShell.onStop,
    options.inputShell.pendingApprovals,
    options.inputShell.running,
    options.inputShell.selectedModelId,
    options.inputShell.subscriptionRuntime,
    options.inputShell.input,
    options.onSubmit,
    options.statusBar.contextContributions,
    options.statusBar.contextInspectorOpen,
    options.statusBar.estimatedContextTokens,
    options.statusBar.modelContext,
    options.statusBar.menuOpen,
    options.statusBar.mode,
    options.statusBar.onContextContributionAction,
    options.statusBar.onContextInspectorOpenChange,
    options.statusBar.onMenuOpenChange,
    options.statusBar.onModeChange,
  ]);
}
