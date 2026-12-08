"use client";

import {
  ArchiveRestore,
  Box,
  ChevronRight,
  Clock3,
  Code2,
  Download,
  Eye,
  FileSearch,
  Import,
  Search,
  ShieldCheck,
  Play,
  Square,
  TerminalSquare,
  X,
} from "lucide-react";
import { useMemo, useState } from "react";
import type { HostedCheckpointSummary } from "@/hooks/use-workspace-connection-controller";
import type { WorkspaceCheckpoint } from "@/hooks/use-workspace-recovery-controller";

export type { WorkspaceCheckpoint } from "@/hooks/use-workspace-recovery-controller";

export type CodeSearchResult = {
  path: string;
  line: number;
  preview: string;
};

export type PromptTask = "build" | "debug" | "review" | "plan" | "mobile" | "release";

export type PromptRecipe = {
  id: string;
  title: string;
  detail: string;
  prompt: string;
  mode: "plan" | "build" | "review";
  task: PromptTask;
};

const PROMPT_TASKS: readonly { id: "all" | PromptTask; label: string }[] = [
  { id: "all", label: "All tasks" },
  { id: "build", label: "Build" },
  { id: "debug", label: "Debug" },
  { id: "review", label: "Review" },
  { id: "plan", label: "Plan" },
  { id: "mobile", label: "Mobile" },
  { id: "release", label: "Release" },
] as const;

export function PromptReactor({
  open,
  recipes,
  onClose,
  onSelect,
}: {
  open: boolean;
  recipes: PromptRecipe[];
  onClose: () => void;
  onSelect: (recipe: PromptRecipe) => void;
}) {
  const [activeTask, setActiveTask] = useState<"all" | PromptTask>("all");
  const visibleRecipes = useMemo(
    () => activeTask === "all" ? recipes : recipes.filter((recipe) => recipe.task === activeTask),
    [activeTask, recipes],
  );
  if (!open) return null;
  return (
    <div className="command-deck-backdrop" role="presentation">
      <section className="prompt-reactor" role="dialog" aria-modal="true" aria-labelledby="prompt-reactor-title" onKeyDown={(event) => { if (event.key === "Escape") onClose(); }}>
        <header>
          <div><span className="settings-kicker">Guided launch</span><h2 id="prompt-reactor-title">Prompt Reactor</h2><p>Start with a strong brief, then tune it before launch.</p></div>
          <button onClick={onClose} aria-label="Close Prompt Reactor"><X size={17} /></button>
        </header>
        <div className="prompt-task-filter" role="radiogroup" aria-label="Prompt task">
          {PROMPT_TASKS.map((task) => (
            <button key={task.id} type="button" role="radio" aria-checked={activeTask === task.id} onClick={() => setActiveTask(task.id)}>{task.label}</button>
          ))}
        </div>
        <div className="prompt-recipe-grid">
          {visibleRecipes.map((recipe, index) => (
            <button key={recipe.id} onClick={() => onSelect(recipe)}>
              <span className="recipe-index">0{index + 1}</span>
              <span><strong>{recipe.title}</strong><small>{recipe.detail}</small></span>
              <em>{recipe.task} · {recipe.mode}</em>
              <ChevronRight size={15} />
            </button>
          ))}
        </div>
        <footer>Recipes fill the composer without sending, so you stay in control.</footer>
      </section>
    </div>
  );
}

export function CodeSearchDeck({
  open,
  query,
  results,
  onQuery,
  onClose,
  onOpenResult,
}: {
  open: boolean;
  query: string;
  results: CodeSearchResult[];
  onQuery: (query: string) => void;
  onClose: () => void;
  onOpenResult: (result: CodeSearchResult) => void;
}) {
  if (!open) return null;
  return (
    <div className="command-deck-backdrop" role="presentation">
      <section className="code-search-deck" role="dialog" aria-modal="true" aria-labelledby="code-search-title">
        <header>
          <div><span className="settings-kicker">Workspace index</span><h2 id="code-search-title">Search the code field</h2><p>{results.length} matching line{results.length === 1 ? "" : "s"}</p></div>
          <button onClick={onClose} aria-label="Close code search"><X size={17} /></button>
        </header>
        <label><Search size={15} /><input autoFocus aria-label="Search every loaded file" value={query} onChange={(event) => onQuery(event.target.value)} placeholder="Search every loaded file…" /></label>
        <div className="code-search-results">
          {!query.trim() && <div className="tool-empty"><FileSearch size={24} /><strong>Search paths and contents</strong><span>Results include the exact file and line.</span></div>}
          {query.trim() && results.length === 0 && <div className="tool-empty"><FileSearch size={24} /><strong>No matching signal</strong><span>Try a symbol, class name, or visible string.</span></div>}
          {results.map((result) => (
            <button key={`${result.path}:${result.line}`} onClick={() => onOpenResult(result)}>
              <span><strong>{result.path}</strong><small>line {result.line}</small></span>
              <code>{result.preview}</code>
              <ChevronRight size={14} />
            </button>
          ))}
        </div>
        <footer><Code2 size={13} /> Search stays inside the active browser or server workspace snapshot.</footer>
      </section>
    </div>
  );
}

export function WorkspaceVault({
  open,
  browserAvailable,
  checkpointAvailable,
  serverWorkspace,
  checkpoints,
  hostedCheckpoints,
  onClose,
  onCreate,
  onRestore,
  onRestoreHosted,
  onExport,
  onImport,
}: {
  open: boolean;
  browserAvailable: boolean;
  checkpointAvailable: boolean;
  serverWorkspace: boolean;
  checkpoints: WorkspaceCheckpoint[];
  hostedCheckpoints?: HostedCheckpointSummary[];
  onClose: () => void;
  onCreate: () => void;
  onRestore: (checkpoint: WorkspaceCheckpoint) => void;
  onRestoreHosted: (checkpoint: HostedCheckpointSummary) => Promise<string | null>;
  onExport: () => void;
  onImport: () => void;
}) {
  const [hostedRestoreBusy, setHostedRestoreBusy] = useState(false);
  const [hostedRestoreError, setHostedRestoreError] = useState<string | null>(null);
  const restoreHosted = async (checkpoint: HostedCheckpointSummary) => {
    const prompt = checkpoint.undo ? "Undo this restore?" : "Restore this checkpoint?";
    if (!window.confirm(`${prompt}\n\n${checkpoint.label}\n\nFusion will stop if any affected file changed again.`)) return;
    setHostedRestoreBusy(true);
    setHostedRestoreError(null);
    try {
      setHostedRestoreError(await onRestoreHosted(checkpoint));
    } finally {
      setHostedRestoreBusy(false);
    }
  };
  if (!open) return null;
  return (
    <div className="settings-backdrop" role="presentation">
      <section className="workspace-vault" role="dialog" aria-modal="true" aria-labelledby="workspace-vault-title">
        <header>
          <div><span className="settings-kicker">Workspace backup & restore</span><h2 id="workspace-vault-title">Workspace Vault</h2><p>{hostedCheckpoints ? "Restore saved versions of files in this workspace." : "Conflict-safe snapshots for the active browser, mounted, or SSH workspace."}</p></div>
          <button onClick={onClose} aria-label="Close Workspace Vault"><X size={17} /></button>
        </header>
        {hostedCheckpoints ? (
          <>
            <div className="checkpoint-list hosted-checkpoints" aria-busy={hostedRestoreBusy}>
              <div className="checkpoint-heading"><span>Checkpoints</span><em>{hostedCheckpoints.length} retained</em></div>
              {hostedRestoreError && <div role="alert" className="tool-empty">{hostedRestoreError}</div>}
              {hostedCheckpoints.length === 0 && <div className="tool-empty"><Clock3 size={24} /><strong>No checkpoints yet</strong><span>Fusion saves a checkpoint before changing any workspace files.</span></div>}
              {hostedCheckpoints.map((checkpoint) => (
                <article key={checkpoint.id}>
                  <div><strong>{checkpoint.label}</strong><small>{new Date(checkpoint.createdAt).toLocaleString()} · {checkpoint.fileCount} {checkpoint.fileCount === 1 ? "file" : "files"}</small></div>
                  <button type="button" onClick={() => void restoreHosted(checkpoint)} disabled={hostedRestoreBusy}><ArchiveRestore size={14} /> {checkpoint.undo ? "Undo" : "Restore"}</button>
                </article>
              ))}
            </div>
            <footer>Fusion keeps up to 16 checkpoints and saves an Undo point before every restore.</footer>
          </>
        ) : checkpointAvailable ? (
          <>
            <div className="vault-explainer"><ShieldCheck size={19} /><div><strong>What the Vault does</strong><p>Fusion keeps up to 12 snapshots scoped to the exact active workspace. It automatically captures one before agent edits, and you can create one whenever you want.</p><small>{serverWorkspace ? "Server restore atomically restores captured files without deleting files created later. Portable bundle import/export remains browser-only." : "Export downloads a portable backup; Import restores one from your laptop."}</small></div></div>
            <div className="vault-actions">
              <button onClick={onCreate}><Box size={16} /><span><strong>Create checkpoint</strong><small>Capture every loaded file now</small></span></button>
              <button onClick={onExport} disabled={!browserAvailable}><Download size={16} /><span><strong>Export bundle</strong><small>Download a portable .fusion.json file</small></span></button>
              <button onClick={onImport} disabled={!browserAvailable}><Import size={16} /><span><strong>Import bundle</strong><small>Replace the browser field from a bundle</small></span></button>
            </div>
            <div className="checkpoint-list">
              <div className="checkpoint-heading"><span>Checkpoints</span><em>{checkpoints.length} retained</em></div>
              {checkpoints.length === 0 && <div className="tool-empty"><Clock3 size={24} /><strong>No checkpoints yet</strong><span>Fusion automatically captures one before applying agent edits.</span></div>}
              {checkpoints.map((checkpoint) => (
                <article key={checkpoint.id}>
                  <span className={`checkpoint-source ${checkpoint.source}`}>{checkpoint.source}</span>
                  <div><strong>{checkpoint.label}</strong><small>{new Date(checkpoint.createdAt).toLocaleString()} · {checkpoint.files.length} files</small></div>
                  <button onClick={() => onRestore(checkpoint)}><ArchiveRestore size={14} /> Restore</button>
                </article>
              ))}
            </div>
            <footer>Fusion creates a return-point snapshot first. Server restores remain stale-base protected and preserve later files.</footer>
          </>
        ) : <div className="tool-empty" role="status">Connect to a workspace to see its checkpoints.</div>}
      </section>
    </div>
  );
}

export function LivePreview({
  open,
  document,
  available,
  onClose,
  onRequestStarter,
  serverWorkspace,
  previewDiscovery,
  previewSessions,
  selectedPreviewId,
  previewBusy,
  previewError,
  devContainer,
  devContainerRuntime,
  onSelectPreview,
  onStartPreview,
  onStopPreview,
  onRefreshPreviews,
}: {
  open: boolean;
  document: string;
  available: boolean;
  onClose: () => void;
  onRequestStarter: () => void;
  serverWorkspace: boolean;
  previewDiscovery: { packageManager: "npm" | "pnpm" | "yarn" | "bun"; scripts: string[] } | null;
  previewSessions: Array<{ id: string; script: string; status: string; logs: string; proxyPath: string }>;
  selectedPreviewId: string | null;
  previewBusy: boolean;
  previewError: string | null;
  devContainer: { configured: boolean; configurationPath: string | null; name: string | null; image: string | null; build: { dockerfile: string; context: string } | null; workspaceFolder: string | null; forwardPorts: number[]; postCreateCommand: string | null; blockedFeatures: string[]; execution: string } | null;
  devContainerRuntime: { enabled: boolean; implementation: string } | null;
  onSelectPreview: (id: string) => void;
  onStartPreview: (script: string) => void;
  onStopPreview: (id: string) => void;
  onRefreshPreviews: () => void;
}) {
  if (!open) return null;
  const selectedPreview = previewSessions.find((session) => session.id === selectedPreviewId) ?? previewSessions[0] ?? null;
  const processAvailable = serverWorkspace && Boolean(selectedPreview && (selectedPreview.status === "running" || selectedPreview.status === "starting"));
  return (
    <div className="preview-backdrop" role="presentation">
      <section className="live-preview" role="dialog" aria-modal="true" aria-labelledby="live-preview-title">
        <header>
          <div><span className="settings-kicker">Sandbox output</span><h2 id="live-preview-title">Live Preview</h2></div>
          <span className={processAvailable || available ? "preview-live" : ""}>{processAvailable ? selectedPreview?.status : available ? "Rendering" : "No entry"}</span>
          <button onClick={onClose} aria-label="Close Live Preview"><X size={17} /></button>
        </header>
        {serverWorkspace ? (
          <div className="preview-process-workbench">
            <aside>
              <header><span>Preview processes</span><button onClick={onRefreshPreviews} disabled={previewBusy}>Refresh</button></header>
              <p className="preview-runtime-warning" role="note">
                {devContainerRuntime?.enabled
                  ? "Package scripts run in a separate, resource-limited preview worker. Its workspace is ephemeral and isolated from the Fusion web pod."
                  : "The isolated preview worker is unavailable. Fusion will not execute package scripts in the web pod."}
              </p>
              {(previewDiscovery?.scripts ?? []).map((script) => <button key={script} onClick={() => onStartPreview(script)} disabled={previewBusy}><Play size={13} /><span><strong>{script}</strong><small>{previewDiscovery?.packageManager} run {script}</small></span></button>)}
              {(previewDiscovery?.scripts.length ?? 0) === 0 && <p>No `dev`, `start`, `preview`, or `serve` package script was discovered.</p>}
              <section>{previewSessions.map((session) => <button className={selectedPreview?.id === session.id ? "active" : ""} key={session.id} onClick={() => onSelectPreview(session.id)}><TerminalSquare size={13} /><span><strong>{session.script}</strong><small>{session.status}</small></span>{session.status === "running" || session.status === "starting" ? <i /> : null}</button>)}</section>
              {devContainer?.configured && <div className="devcontainer-target"><Box size={14} /><div><strong>{devContainer.name ?? "Dev Container"}</strong><span>{devContainer.image ?? devContainer.build?.dockerfile}</span><small>{devContainerRuntime?.enabled ? "Isolated preview worker ready" : "Isolated preview worker required"}</small>{devContainer.blockedFeatures.length > 0 && <em>Blocked: {devContainer.blockedFeatures.join(", ")}</em>}</div></div>}
              {selectedPreview && <button className="preview-stop" onClick={() => onStopPreview(selectedPreview.id)} disabled={previewBusy || selectedPreview.status === "stopped" || selectedPreview.status === "failed"}><Square size={12} /> Stop selected preview</button>}
              {previewError && <p className="preview-process-error" role="alert">{previewError}</p>}
            </aside>
            <div className="preview-process-stage">
              {processAvailable ? <iframe title="Fusion managed process preview" sandbox="allow-scripts allow-forms allow-modals allow-popups" src={selectedPreview?.proxyPath} /> : <div className="preview-empty"><Eye size={34} /><strong>{devContainerRuntime?.enabled ? "Start a discovered package preview" : "Preview worker unavailable"}</strong><p>{devContainerRuntime?.enabled ? "Fusion snapshots the workspace into an isolated worker, allocates a loopback-only port there, and exposes it through an authenticated proxy." : "Configure the dedicated preview runtime before running project code."}</p></div>}
              {selectedPreview && <pre aria-label="Preview process logs">{selectedPreview.logs || "Waiting for process output…"}</pre>}
            </div>
          </div>
        ) : available ? (
          <iframe title="Fusion workspace preview" sandbox="allow-scripts" srcDoc={document} />
        ) : (
          <div className="preview-empty">
            <Eye size={34} />
            <strong>Add an HTML entry point</strong>
            <p>Live Preview renders `index.html` or `public/index.html` and inlines local CSS and JavaScript files inside a sandbox.</p>
            <button onClick={onRequestStarter}><Code2 size={14} /> Ask Fusion for a preview starter</button>
          </div>
        )}
      </section>
    </div>
  );
}
