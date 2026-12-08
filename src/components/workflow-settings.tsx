"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import {
  ArrowDown,
  ArrowUp,
  Check,
  CircleOff,
  GitBranch,
  LoaderCircle,
  Play,
  Plus,
  Save,
  Trash2,
  Workflow,
} from "lucide-react";
import { useCallback, useEffect, useMemo, useState } from "react";

type ManagedWorkflowStep = {
  id: string;
  title: string;
  instructions: string;
};

type ManagedWorkflow = {
  id: string;
  name: string;
  description: string;
  steps: ManagedWorkflowStep[];
  enabledWorkspaceKeys: string[];
  createdAt: string;
  updatedAt: string;
  enabled: boolean;
};

type WorkflowDraft = Pick<ManagedWorkflow, "name" | "description" | "steps" | "enabled">;

function newStep(index = 0): ManagedWorkflowStep {
  return { id: crypto.randomUUID(), title: index === 0 ? "Understand the task" : "Next step", instructions: "" };
}

function emptyDraft(): WorkflowDraft {
  return { name: "", description: "", steps: [newStep()], enabled: true };
}

async function responsePayload(response: Response) {
  const payload = await response.json() as {
    error?: string;
    workflow?: ManagedWorkflow;
    workflows?: ManagedWorkflow[];
    compiled?: { prompt: string; stepCount: number };
  };
  if (!response.ok) throw new Error(payload.error ?? "Fusion could not update the workflow library.");
  return payload;
}

export function WorkflowSettings({ workspaceKey, workspaceLabel, onUsePrompt }: {
  workspaceKey: string;
  workspaceLabel: string;
  onUsePrompt: (prompt: string) => void;
}) {
  const [workflows, setWorkflows] = useState<ManagedWorkflow[]>([]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [draft, setDraft] = useState<WorkflowDraft>(() => emptyDraft());
  const [objective, setObjective] = useState("");
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [compiling, setCompiling] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [deleteArmed, setDeleteArmed] = useState(false);
  const [status, setStatus] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const selected = useMemo(
    () => workflows.find((workflow) => workflow.id === selectedId) ?? null,
    [selectedId, workflows],
  );
  const dirty = useMemo(() => {
    if (!selected) return draft.name.length > 0 || draft.description.length > 0 || draft.steps.some((step) => step.instructions.length > 0);
    return draft.name !== selected.name || draft.description !== selected.description || draft.enabled !== selected.enabled || JSON.stringify(draft.steps) !== JSON.stringify(selected.steps);
  }, [draft, selected]);
  const valid = draft.name.trim().length > 0 && draft.description.trim().length > 0 && draft.steps.length > 0 && draft.steps.every((step) => step.title.trim() && step.instructions.trim());

  const choose = useCallback((workflow: ManagedWorkflow) => {
    setSelectedId(workflow.id);
    setDraft({ name: workflow.name, description: workflow.description, steps: workflow.steps, enabled: workflow.enabled });
    setObjective("");
    setDeleteArmed(false);
    setStatus(null);
    setError(null);
  }, []);

  const load = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const payload = await responsePayload(await fetch(`/api/workflows?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store" }));
      const next = payload.workflows ?? [];
      setWorkflows(next);
      if (next.length > 0) choose(next[0]);
      else { setSelectedId(null); setDraft(emptyDraft()); }
    } catch (loadError) {
      setError(loadError instanceof Error ? loadError.message : "Workflows could not be loaded.");
    } finally {
      setLoading(false);
    }
  }, [choose, workspaceKey]);

  useEffect(() => {
    let active = true;
    void fetch(`/api/workflows?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store" })
      .then(responsePayload)
      .then((payload) => {
        if (!active) return;
        const next = payload.workflows ?? [];
        setWorkflows(next);
        if (next.length > 0) choose(next[0]);
        else { setSelectedId(null); setDraft(emptyDraft()); }
      })
      .catch((loadError: unknown) => {
        if (active) setError(loadError instanceof Error ? loadError.message : "Workflows could not be loaded.");
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => { active = false; };
  }, [choose, workspaceKey]);

  const startNew = () => {
    setSelectedId(null);
    setDraft(emptyDraft());
    setObjective("");
    setDeleteArmed(false);
    setStatus(null);
    setError(null);
  };

  const updateStep = (id: string, patch: Partial<ManagedWorkflowStep>) => {
    setDraft((current) => ({ ...current, steps: current.steps.map((step) => step.id === id ? { ...step, ...patch } : step) }));
  };

  const moveStep = (index: number, direction: -1 | 1) => {
    const target = index + direction;
    if (target < 0 || target >= draft.steps.length) return;
    setDraft((current) => {
      const steps = [...current.steps];
      [steps[index], steps[target]] = [steps[target], steps[index]];
      return { ...current, steps };
    });
  };

  const save = async () => {
    if (!valid || saving) return;
    setSaving(true);
    setStatus(null);
    setError(null);
    try {
      const payload = await responsePayload(await fetch("/api/workflows", {
        method: selected ? "PATCH" : "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...(selected ? { id: selected.id } : {}),
          ...draft,
          workspaceKey,
        }),
      }));
      if (!payload.workflow) throw new Error("Fusion saved the workflow without returning its state.");
      const saved = payload.workflow;
      setWorkflows((current) => {
        const next = selected ? current.map((workflow) => workflow.id === saved.id ? saved : workflow) : [...current, saved];
        return next.sort((left, right) => left.name.localeCompare(right.name));
      });
      choose(saved);
      setStatus(selected ? "Workflow saved." : "Workflow created and enabled for this workspace.");
    } catch (saveError) {
      setError(saveError instanceof Error ? saveError.message : "The workflow could not be saved.");
    } finally {
      setSaving(false);
    }
  };

  const compile = async () => {
    if (!selected || !selected.enabled || dirty || compiling) return;
    setCompiling(true);
    setStatus(null);
    setError(null);
    try {
      const payload = await responsePayload(await fetch("/api/workflows/compile", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: selected.id, workspaceKey, workspaceLabel, objective }),
      }));
      if (!payload.compiled?.prompt) throw new Error("Fusion compiled the workflow without returning a prompt.");
      onUsePrompt(payload.compiled.prompt);
    } catch (compileError) {
      setError(compileError instanceof Error ? compileError.message : "The workflow could not be prepared.");
    } finally {
      setCompiling(false);
    }
  };

  const remove = async () => {
    if (!selected || deleting) return;
    if (!deleteArmed) { setDeleteArmed(true); setStatus("Confirm permanent deletion below."); return; }
    setDeleting(true);
    setError(null);
    try {
      await responsePayload(await fetch("/api/workflows", {
        method: "DELETE",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: selected.id }),
      }));
      const next = workflows.filter((workflow) => workflow.id !== selected.id);
      setWorkflows(next);
      if (next.length > 0) choose(next[0]); else startNew();
      setStatus("Workflow deleted.");
    } catch (deleteError) {
      setError(deleteError instanceof Error ? deleteError.message : "The workflow could not be deleted.");
    } finally {
      setDeleting(false);
      setDeleteArmed(false);
    }
  };

  return (
    <SettingsPageFrame className="skill-settings workflow-settings">
        <header className="settings-header">
          <div><span className="settings-kicker">Repeatable agent runbooks</span><h2 id="workflow-settings-title">Agent workflows</h2></div>
        </header>
        <div className="skill-settings-intro">
          <Workflow size={18} aria-hidden="true" />
          <div><strong>Plan once, review before execution</strong><span>Fusion persists ordered steps to your identity. A registered Mastra workflow compiles them into the composer without spending model usage or running tools.</span></div>
        </div>
        <div className="skill-settings-body">
          <aside className="skill-library" aria-label="Workflow library">
            <div className="skill-library-heading">
              <div><span>Workspace</span><strong title={workspaceKey}>{workspaceLabel}</strong></div>
              <button type="button" onClick={startNew}><Plus size={15} /> New workflow</button>
            </div>
            {loading ? (
              <div className="skill-library-state" role="status"><LoaderCircle className="spin" size={18} /> Loading workflows</div>
            ) : error && workflows.length === 0 ? (
              <div className="skill-library-state skill-library-error" role="alert"><CircleOff size={18} /><strong>Workflows unavailable</strong><span>{error}</span><button type="button" onClick={() => void load()}>Try again</button></div>
            ) : workflows.length === 0 ? (
              <div className="skill-library-state"><GitBranch size={18} /><strong>No workflows yet</strong><span>Save a focused sequence for migrations, releases, debugging, or repeatable project work.</span></div>
            ) : (
              <div className="skill-library-list">
                {workflows.map((workflow) => (
                  <button type="button" key={workflow.id} className={workflow.id === selectedId ? "active" : ""} aria-pressed={workflow.id === selectedId} onClick={() => choose(workflow)}>
                    <GitBranch size={16} aria-hidden="true" />
                    <span><strong>{workflow.name}</strong><small>{workflow.steps.length} {workflow.steps.length === 1 ? "step" : "steps"} · {workflow.description}</small></span>
                    <em className={workflow.enabled ? "enabled" : ""}>{workflow.enabled ? "Enabled" : "Off"}</em>
                  </button>
                ))}
              </div>
            )}
          </aside>
          <form className="skill-editor workflow-editor" onSubmit={(event) => { event.preventDefault(); void save(); }}>
            <div className="skill-editor-heading">
              <div><span>{selected ? "Edit workflow" : "New workflow"}</span><strong>{selected?.name ?? "Define ordered agent steps"}</strong></div>
              <button type="button" role="switch" aria-checked={draft.enabled} className={draft.enabled ? "enabled" : ""} onClick={() => setDraft((current) => ({ ...current, enabled: !current.enabled }))}>
                <i aria-hidden="true"><Check size={12} /></i><span>{draft.enabled ? `Enabled for ${workspaceLabel}` : `Disabled for ${workspaceLabel}`}</span>
              </button>
            </div>
            <label htmlFor="workflow-name"><span>Workflow ID</span><input id="workflow-name" autoComplete="off" spellCheck={false} value={draft.name} placeholder="release-readiness" onChange={(event) => setDraft((current) => ({ ...current, name: event.target.value.toLowerCase().replace(/[^a-z0-9-]/g, "-").replace(/-+/g, "-") }))} /><small>Stable lowercase identifier used in the generated runbook.</small></label>
            <label htmlFor="workflow-description"><span>Purpose</span><input id="workflow-description" value={draft.description} maxLength={600} placeholder="Prepare a release and return evidence for every gate." onChange={(event) => setDraft((current) => ({ ...current, description: event.target.value }))} /><small>Tell collaborators when this repeatable workflow is useful.</small></label>
            <fieldset className="workflow-steps">
              <legend><span>Ordered steps</span><small>{draft.steps.length} of 6</small></legend>
              {draft.steps.map((step, index) => (
                <section key={step.id} className="workflow-step">
                  <header><strong><b>{index + 1}</b> Step</strong><div><button type="button" disabled={index === 0} onClick={() => moveStep(index, -1)} aria-label={`Move step ${index + 1} up`}><ArrowUp size={14} /></button><button type="button" disabled={index === draft.steps.length - 1} onClick={() => moveStep(index, 1)} aria-label={`Move step ${index + 1} down`}><ArrowDown size={14} /></button><button type="button" disabled={draft.steps.length === 1} onClick={() => setDraft((current) => ({ ...current, steps: current.steps.filter((entry) => entry.id !== step.id) }))} aria-label={`Delete step ${index + 1}`}><Trash2 size={14} /></button></div></header>
                  <label htmlFor={`workflow-step-title-${step.id}`}><span>Title</span><input id={`workflow-step-title-${step.id}`} value={step.title} maxLength={80} onChange={(event) => updateStep(step.id, { title: event.target.value })} /></label>
                  <label htmlFor={`workflow-step-instructions-${step.id}`}><span>Instructions</span><textarea id={`workflow-step-instructions-${step.id}`} value={step.instructions} maxLength={4_000} placeholder="Inspect the relevant files and summarize the existing behavior before changing code." onChange={(event) => updateStep(step.id, { instructions: event.target.value })} /></label>
                </section>
              ))}
              <button type="button" className="workflow-add-step" disabled={draft.steps.length >= 6} onClick={() => setDraft((current) => ({ ...current, steps: [...current.steps, newStep(current.steps.length)] }))}><Plus size={14} /> Add step</button>
            </fieldset>
            {selected && (
              <section className="workflow-launch">
                <div><span>Prepare in composer</span><strong>Review before sending</strong></div>
                <label htmlFor="workflow-objective"><span>Current objective (optional)</span><textarea id="workflow-objective" value={objective} maxLength={1_000} placeholder="Add the specific task for this run." onChange={(event) => setObjective(event.target.value)} /></label>
                <button type="button" disabled={!selected.enabled || dirty || compiling} onClick={() => void compile()}>{compiling ? <LoaderCircle className="spin" size={14} /> : <Play size={14} />}{dirty ? "Save before use" : selected.enabled ? compiling ? "Preparing" : "Load into composer" : "Enable for this workspace"}</button>
              </section>
            )}
            <div className="skill-editor-status" aria-live="polite">{error ? <span role="alert" className="error">{error}</span> : <span>{status ?? (dirty ? "Unsaved changes" : selected ? "Workflow saved" : "Complete every field to create this workflow")}</span>}</div>
            <footer className="skill-editor-actions">
              {selected ? deleteArmed ? <div className="skill-delete-confirm"><span>Delete this workflow permanently?</span><button type="button" onClick={() => { setDeleteArmed(false); setStatus(null); }}>Cancel</button><button type="button" className="danger" disabled={deleting} onClick={() => void remove()}>{deleting ? <LoaderCircle className="spin" size={14} /> : <Trash2 size={14} />} Delete</button></div> : <button type="button" className="skill-delete" onClick={() => void remove()}><Trash2 size={14} /> Delete workflow</button> : <span />}
              <button type="submit" className="settings-save" disabled={!valid || !dirty || saving}>{saving ? <LoaderCircle className="spin" size={14} /> : <Save size={14} />}{saving ? "Saving" : selected ? "Save workflow" : "Create workflow"}</button>
            </footer>
          </form>
        </div>
      </SettingsPageFrame>
  );
}
