import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  auxiliaryChatPaneIsolationEqual,
  auxiliaryEditorPaneIsolationEqual,
  browserPaneIsolationEqual,
  primaryEditorPaneIsolationEqual,
} from "../src/lib/workspace-pane-isolation";

const close = () => undefined;
const toggle = () => undefined;
const files = [{ path: "src/app.tsx" }];
const threads = [{ id: "thread-1" }];
const transport = {};
const change = () => undefined;
const save = async () => undefined;
const changeThread = () => undefined;

const browser = {
  active: false,
  order: 2,
  size: 40,
  threadId: "thread-1",
  workspaceKey: "browser",
  splitView: true,
  codeWorkspaceEnabled: false,
  onClose: close,
  onToggleSplit: toggle,
};
assert.equal(browserPaneIsolationEqual(browser, { ...browser }), true, "unrelated parent renders must not invalidate the browser pane");
assert.equal(browserPaneIsolationEqual(browser, { ...browser, size: 41 }), false, "layout changes must reach the browser pane");
assert.equal(browserPaneIsolationEqual(browser, { ...browser, threadId: "thread-2" }), false, "thread changes must reach the browser pane");
assert.equal(browserPaneIsolationEqual(browser, { ...browser, codeWorkspaceEnabled: true }), false, "workspace capability changes must reach the browser pane");

const editor = {
  active: false,
  order: 3,
  size: 30,
  files,
  workspaceLabel: "Browser workspace",
  density: "comfortable",
  onChange: change,
  onSave: save,
  onClose: close,
};
assert.equal(auxiliaryEditorPaneIsolationEqual(editor, { ...editor }), true, "chat stream ticks must not invalidate the second IDE");
assert.equal(auxiliaryEditorPaneIsolationEqual(editor, { ...editor, files: [...files] }), false, "file changes must reach the second IDE");
assert.equal(auxiliaryEditorPaneIsolationEqual(editor, { ...editor, density: "compact" }), false, "density changes must reach the second IDE");

const chat = {
  active: false,
  order: 4,
  size: 30,
  threadId: "thread-2",
  threads,
  transport,
  resourceId: "user-1",
  files,
  displayName: "Fusion Developer",
  onThreadChange: changeThread,
  onClose: close,
};
assert.equal(auxiliaryChatPaneIsolationEqual(chat, { ...chat }), true, "primary chat stream ticks must not invalidate the second chat");
assert.equal(auxiliaryChatPaneIsolationEqual(chat, { ...chat, transport: {} }), false, "transport changes must reach the second chat");
assert.equal(auxiliaryChatPaneIsolationEqual(chat, { ...chat, threads: [...threads] }), false, "thread list changes must reach the second chat");

const activeFile = { path: "src/app.tsx", language: "typescript", content: "export {};", version: 1 };
const mount = () => undefined;
const update = () => undefined;
const primaryEditor = { file: activeFile, density: "comfortable", onMount: mount, onChange: update };
assert.equal(primaryEditorPaneIsolationEqual(primaryEditor, { ...primaryEditor }), true, "chat stream ticks must not invalidate Monaco");
assert.equal(primaryEditorPaneIsolationEqual(primaryEditor, { ...primaryEditor, file: { ...activeFile } }), true, "semantic-equivalent file projections must not invalidate Monaco");
assert.equal(primaryEditorPaneIsolationEqual(primaryEditor, { ...primaryEditor, file: { ...activeFile, content: "export const changed = true;", version: 2 } }), false, "file updates must reach Monaco");
assert.equal(primaryEditorPaneIsolationEqual(primaryEditor, { ...primaryEditor, onChange: () => undefined }), false, "editor mutation changes must reach Monaco");

const coordinatorSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const paneSurfaceSource = readFileSync(new URL("../src/components/workspace/workspace-pane-surface.tsx", import.meta.url), "utf8");
const primaryChromeSource = readFileSync(new URL("../src/components/workspace/primary-ide-chrome.tsx", import.meta.url), "utf8");
const primaryIdeWorkspaceSource = readFileSync(new URL("../src/components/workspace/primary-ide-workspace-pane.tsx", import.meta.url), "utf8");
const primaryChatWorkspaceSource = readFileSync(new URL("../src/components/chat/primary-chat-workspace-pane.tsx", import.meta.url), "utf8");
const primaryChatComposerPresentationSource = readFileSync(new URL("../src/hooks/use-primary-chat-composer-presentation.ts", import.meta.url), "utf8");
const sidebarPresentationSource = readFileSync(new URL("../src/hooks/use-workspace-sidebar-presentation.ts", import.meta.url), "utf8");
const coreRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-core-runtime.ts", import.meta.url), "utf8");
const foundationControllerSource = readFileSync(new URL("../src/hooks/use-workspace-foundation-controller.ts", import.meta.url), "utf8");
const synchronizationControllerSource = readFileSync(new URL("../src/hooks/use-workspace-synchronization-controller.ts", import.meta.url), "utf8");
const primaryPaneEventsSource = readFileSync(new URL("../src/hooks/use-primary-workspace-pane-events.ts", import.meta.url), "utf8");
const sessionPresentationSource = readFileSync(new URL("../src/hooks/use-workspace-session-presentation.ts", import.meta.url), "utf8");
const chatRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-chat-runtime.ts", import.meta.url), "utf8");
const clientChatContextSource = readFileSync(new URL("../src/lib/client-chat-context.ts", import.meta.url), "utf8");
const appSidebarSource = readFileSync(new URL("../src/components/workspace/workspace-app-sidebar.tsx", import.meta.url), "utf8");
const overlayLayerSource = readFileSync(new URL("../src/components/workspace/workspace-overlay-layer.tsx", import.meta.url), "utf8");
const settingsDeckSource = readFileSync(new URL("../src/components/workspace/workspace-settings-deck-host.tsx", import.meta.url), "utf8");
const commandControllerSource = readFileSync(new URL("../src/hooks/use-workspace-command-controller.ts", import.meta.url), "utf8");
for (const leaf of ["PrimaryEditorEmptyState", "PrimaryChangeLattice", "PrimaryGitDiffSheet"]) {
  assert.doesNotMatch(coordinatorSource, new RegExp(`<${leaf}\\b`), `${leaf} composition must not return to the workbench coordinator`);
  assert.match(primaryIdeWorkspaceSource, new RegExp(`<${leaf}\\b`), `${leaf} must remain composed through the typed primary IDE pane`);
}
for (const inlineClass of ["editor-empty-state", "change-lattice", "source-diff-sheet"]) {
  assert.doesNotMatch(coordinatorSource, new RegExp(`className=[\\"']${inlineClass}`), `${inlineClass} presentation must not return to the coordinator`);
  assert.match(primaryChromeSource, new RegExp(`className=[\\"']${inlineClass}`), `${inlineClass} must be owned by primary IDE chrome`);
}
assert.match(coordinatorSource, /useWorkspaceCommandController\(\{/, "the workbench must compose commands through the bounded controller");
assert.doesNotMatch(coordinatorSource, /addEventListener\("keydown"/, "global command keyboard routing must not return to the workbench coordinator");
assert.doesNotMatch(coordinatorSource, /id: "toggle-browser"/, "command definitions must not return to the workbench coordinator");
assert.match(commandControllerSource, /const runCommand = useStableEvent/, "command dispatch must retain a stable event boundary");
assert.match(commandControllerSource, /window\.addEventListener\("keydown", handleShortcut\)/, "the command controller must own global shortcut registration");
assert.match(coordinatorSource, /<WorkspaceAppSidebar\b/, "the workbench must compose navigation through the bounded sidebar surface");
assert.doesNotMatch(coordinatorSource, /<aside className="app-sidebar">/, "sidebar presentation must not return to the workbench coordinator");
assert.match(appSidebarSource, /memo\(function WorkspaceAppSidebar/, "the sidebar must remain isolated from unrelated chat and browser stream renders");
assert.match(appSidebarSource, /<aside className="app-sidebar">/, "the bounded sidebar surface must own navigation presentation");
assert.match(coordinatorSource, /useWorkspaceSidebarPresentation\(\{/, "the workbench must project sidebar behavior through a bounded presentation hook");
assert.doesNotMatch(coordinatorSource, /const onOpenCodeWorkspace = useStableEvent/, "sidebar navigation behavior must not return to the coordinator");
assert.match(sidebarPresentationSource, /return useMemo\(\(\) =>/, "the sidebar prop projection must retain a memoized boundary");
assert.match(sidebarPresentationSource, /const onOpenThread = useStableEvent/, "sidebar thread actions must retain stable event boundaries");
assert.match(coordinatorSource, /useWorkspaceCoreRuntime\(\{ identity, resourceId, codeWorkspaceEnabled \}\)/, "the workbench must compose durable runtime foundations through a bounded core runtime");
assert.match(coreRuntimeSource, /useWorkspaceFoundationController\(resourceId, codeWorkspaceEnabled\)/, "the core runtime must compose durable UI foundations through a bounded controller");
assert.doesNotMatch(coordinatorSource, /useState\("fusion-local-thread"\)/, "base workspace state must not return to the coordinator");
assert.match(foundationControllerSource, /useWorkspaceConnectionController\(\{/, "the foundation controller must own connection state");
assert.match(foundationControllerSource, /useWorkspaceLayoutController\(\{/, "the foundation controller must own layout state");
assert.match(foundationControllerSource, /useThreadIndexController\(\{ hydrated \}\)/, "the foundation controller must own thread indexing");
assert.match(coreRuntimeSource, /useWorkspaceSynchronizationController\(\{/, "the core runtime must compose persistence and context synchronization through a bounded controller");
assert.doesNotMatch(coordinatorSource, /localStorage\.setItem\(/, "durable UI preference writes must not return to the coordinator");
assert.match(synchronizationControllerSource, /captureBrowserWorkspace\(\{/, "the synchronization controller must preserve the browser workspace snapshot");
assert.match(synchronizationControllerSource, /fusion-secondary-thread-id/, "the synchronization controller must preserve secondary-thread durability");
assert.match(synchronizationControllerSource, /previousChatStatusRef/, "the synchronization controller must retain post-stream thread-index refresh ownership");
assert.match(coordinatorSource, /usePrimaryWorkspacePaneEvents\(\{/, "the workbench must compose primary pane event bridges through a bounded controller");
assert.doesNotMatch(coordinatorSource, /const openPrimaryExplorer = useStableEvent/, "primary IDE event projection must not return to the coordinator");
assert.doesNotMatch(coordinatorSource, /const approvePrimaryTool = useStableEvent/, "primary chat tool event projection must not return to the coordinator");
assert.match(primaryPaneEventsSource, /const primaryIde = \{/, "the pane event controller must own the primary IDE event bridge");
assert.match(primaryPaneEventsSource, /const primaryChat = \{/, "the pane event controller must own the primary chat event bridge");
assert.match(primaryPaneEventsSource, /approvedToolSelections\.current\.set/, "the pane event controller must preserve reviewed tool-selection ownership");
assert.match(coordinatorSource, /useWorkspaceSessionPresentation\(\{/, "the workbench must compose session presentation through a bounded controller");
assert.doesNotMatch(coordinatorSource, /useChatBranchController\(/, "chat branch presentation must not return to the coordinator");
assert.doesNotMatch(coordinatorSource, /toolParts\.map\(/, "run-ledger projection must not return to the coordinator");
assert.doesNotMatch(coordinatorSource, /window\.setTimeout\(\(\) => \{\s*setSourceControlOpen\(false\)/, "non-repository cleanup must not return to the coordinator");
assert.match(sessionPresentationSource, /useProviderModelPresentation\(provider\)/, "session presentation must own provider readiness projection");
assert.match(sessionPresentationSource, /useChatBranchController\(\{ \.\.\.branch, pendingApprovals \}\)/, "session presentation must own branch and edit state");
assert.match(sessionPresentationSource, /usePromptContextContributions\(\{\s*\.\.\.context, contextWindowTokens: model\.modelContext\.inputBudgetTokens/, "session presentation must project prompt contributions against the selected model's input budget");
assert.match(sessionPresentationSource, /buildPreviewDocument\(files, activePath\)/, "session presentation must own preview derivation");
assert.match(coreRuntimeSource, /useWorkspaceChatRuntime\(\{/, "the core runtime must compose chat lifecycle through a bounded runtime");
for (const runtimeHook of [
  "usePromptContextScope",
  "useFusionChatTransport",
  "useFusionChatController",
  "useSmartChatScroll",
  "useChatTranscriptWindow",
]) {
  assert.doesNotMatch(coordinatorSource, new RegExp(`${runtimeHook}\\(`), `${runtimeHook} ownership must not return to the workbench coordinator`);
  assert.match(chatRuntimeSource, new RegExp(`${runtimeHook}\\(`), `${runtimeHook} must remain owned by the bounded chat runtime`);
}
assert.doesNotMatch(coordinatorSource, /class ClientChatContext/, "mutable editor/chat request context must not return to the coordinator");
assert.match(clientChatContextSource, /class ClientChatContext/, "the client-context module must own editor/chat request snapshots");
assert.match(coordinatorSource, /<WorkspacePaneSurface\b/, "the workbench must compose its panes through the bounded presentation surface");
assert.doesNotMatch(coordinatorSource, /<PrimaryIdeWorkspacePane\b/, "primary IDE prop projection must not return to the workbench coordinator");
assert.match(paneSurfaceSource, /<PrimaryIdeWorkspacePane\b/, "the bounded pane surface must compose the primary IDE");
assert.doesNotMatch(coordinatorSource, /<section className=\{`ide-workbench/, "primary IDE presentation must not return to the workbench coordinator");
assert.match(primaryIdeWorkspaceSource, /memo\(PrimaryIdeWorkspacePaneComponent, primaryIdeWorkspacePaneEqual\)/, "the primary IDE pane must remain isolated from unrelated parent renders");
assert.match(primaryIdeWorkspaceSource, /<section[\s\S]*className=\{`ide-workbench/, "the bounded primary IDE surface must own pane presentation");
assert.doesNotMatch(coordinatorSource, /<PrimaryChatWorkspacePane\b/, "primary conversation prop projection must not return to the workbench coordinator");
assert.match(paneSurfaceSource, /<PrimaryChatWorkspacePane\b/, "the bounded pane surface must compose the primary conversation");
assert.doesNotMatch(coordinatorSource, /<section className=\{`chat-surface/, "primary chat presentation must not return to the workbench coordinator");
assert.doesNotMatch(coordinatorSource, /<ChatPartRenderer\b/, "primary chat part projection must not return to the workbench coordinator");
assert.doesNotMatch(coordinatorSource, /<ToolExecutionCard\b/, "primary tool presentation must not return to the workbench coordinator");
assert.match(primaryChatWorkspaceSource, /memo\(PrimaryChatWorkspacePaneComponent, primaryChatWorkspacePaneEqual\)/, "the primary chat pane must remain isolated from unrelated parent renders");
assert.match(primaryChatWorkspaceSource, /className=\{`chat-surface/, "the bounded primary chat surface must own pane presentation");
assert.match(primaryChatWorkspaceSource, /<ChatPartRenderer\b/, "the bounded primary chat surface must own chat part projection");
assert.match(primaryChatWorkspaceSource, /<ToolExecutionCard\b/, "the bounded primary chat surface must own tool presentation");
assert.match(coordinatorSource, /usePrimaryChatComposerPresentation\(\{/, "the workbench must compose the primary composer through its bounded presentation hook");
assert.doesNotMatch(coordinatorSource, /const primaryChatStatusBar = useMemo/, "composer status projection must not return to the coordinator");
assert.doesNotMatch(coordinatorSource, /const primaryChatInputShell = useMemo/, "composer input projection must not return to the coordinator");
assert.match(primaryChatComposerPresentationSource, /return useMemo\(\(\) =>/, "the primary composer projection must retain a memoized boundary");
assert.match(primaryChatComposerPresentationSource, /memoryWorkspaceKey\(/, "the primary composer projection must preserve account-scoped memory targeting");
assert.match(primaryChatComposerPresentationSource, /codex-auto/, "the primary composer projection must preserve subscription automatic-model presentation");
assert.match(coordinatorSource, /<WorkspaceOverlayLayer\b/, "the workbench must compose infrequent overlays through a typed leaf boundary");
for (const overlay of [
  "WorkspaceDeckHost",
  "WorkspaceUtilityDeckHost",
  "WorkspaceConversationDialogHost",
  "WorkspaceSettingsDeckHost",
  "ArtifactCitationInspector",
  "GitRemoteSettings",
  "WorkspaceGitPushDialogHost",
  "WorkspaceSourceControlDialogHost",
  "WorkspaceUploadDialogHost",
  "WorkspaceFileDialogHost",
  "WorkspaceCodeReviewDialogHost",
]) {
  assert.doesNotMatch(coordinatorSource, new RegExp(`<${overlay}\\b`), `${overlay} presentation must not return to the workbench coordinator`);
  assert.match(overlayLayerSource, new RegExp(`<${overlay}\\b`), `${overlay} must remain owned by the typed overlay layer`);
}
assert.doesNotMatch(coordinatorSource, /<WorkspaceSystemPulse\b/, "Status presentation must stay outside the workbench coordinator");
assert.doesNotMatch(overlayLayerSource, /<WorkspaceSystemPulse\b/, "Status must not open as a separate overlay");
assert.match(settingsDeckSource, /<WorkspaceSystemPulse\b/, "the Settings deck must own Status");
assert.doesNotMatch(coordinatorSource, /className="workspace-import-input"/, "hidden file inputs must not return to the workbench coordinator");
assert.match(overlayLayerSource, /className="workspace-import-input"/, "the overlay layer must own hidden file input presentation");

console.log("Fusion workspace pane isolation contract passed.");
