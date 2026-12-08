"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import {
  BookOpenCheck,
  Check,
  CircleOff,
  LoaderCircle,
  Plus,
  Save,
  Trash2,
} from "lucide-react";
import { useCallback, useEffect, useMemo, useState } from "react";

type ManagedSkill = {
  id: string;
  name: string;
  description: string;
  instructions: string;
  enabledWorkspaceKeys: string[];
  createdAt: string;
  updatedAt: string;
  enabled: boolean;
};

type SkillDraft = Pick<ManagedSkill, "name" | "description" | "instructions" | "enabled">;

const EMPTY_DRAFT: SkillDraft = {
  name: "",
  description: "",
  instructions: "",
  enabled: true,
};

async function responsePayload(response: Response) {
  const payload = await response.json() as { error?: string; skill?: ManagedSkill; skills?: ManagedSkill[] };
  if (!response.ok) throw new Error(payload.error ?? "Fusion could not update the skill library.");
  return payload;
}

export function SkillSettings({ workspaceKey, workspaceLabel }: {
  workspaceKey: string;
  workspaceLabel: string;
}) {
  const [skills, setSkills] = useState<ManagedSkill[]>([]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [draft, setDraft] = useState<SkillDraft>(EMPTY_DRAFT);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [deleteArmed, setDeleteArmed] = useState(false);
  const [status, setStatus] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const selected = useMemo(
    () => skills.find((skill) => skill.id === selectedId) ?? null,
    [selectedId, skills],
  );
  const dirty = useMemo(() => {
    if (!selected) return Object.values(draft).some((value) => typeof value === "boolean" ? !value : value.trim().length > 0);
    return draft.name !== selected.name ||
      draft.description !== selected.description ||
      draft.instructions !== selected.instructions ||
      draft.enabled !== selected.enabled;
  }, [draft, selected]);
  const valid = draft.name.trim().length > 0 && draft.description.trim().length > 0 && draft.instructions.trim().length > 0;

  const choose = useCallback((skill: ManagedSkill) => {
    setSelectedId(skill.id);
    setDraft({
      name: skill.name,
      description: skill.description,
      instructions: skill.instructions,
      enabled: skill.enabled,
    });
    setDeleteArmed(false);
    setStatus(null);
    setError(null);
  }, []);

  const load = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const response = await fetch(`/api/skills?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store" });
      const payload = await responsePayload(response);
      const next = payload.skills ?? [];
      setSkills(next);
      if (next.length > 0) choose(next[0]);
      else {
        setSelectedId(null);
        setDraft(EMPTY_DRAFT);
      }
    } catch (loadError) {
      setError(loadError instanceof Error ? loadError.message : "Skills could not be loaded.");
    } finally {
      setLoading(false);
    }
  }, [choose, workspaceKey]);

  useEffect(() => {
    let active = true;
    void fetch(`/api/skills?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store" })
      .then(responsePayload)
      .then((payload) => {
        if (!active) return;
        const next = payload.skills ?? [];
        setSkills(next);
        if (next.length > 0) choose(next[0]);
        else {
          setSelectedId(null);
          setDraft(EMPTY_DRAFT);
        }
      })
      .catch((loadError: unknown) => {
        if (active) setError(loadError instanceof Error ? loadError.message : "Skills could not be loaded.");
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => { active = false; };
  }, [choose, workspaceKey]);

  const newSkill = () => {
    setSelectedId(null);
    setDraft(EMPTY_DRAFT);
    setDeleteArmed(false);
    setStatus(null);
    setError(null);
  };

  const save = async () => {
    if (!valid || saving) return;
    setSaving(true);
    setStatus(null);
    setError(null);
    try {
      const response = await fetch("/api/skills", {
        method: selected ? "PATCH" : "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...(selected ? { id: selected.id } : {}),
          name: draft.name,
          description: draft.description,
          instructions: draft.instructions,
          workspaceKey,
          enabled: draft.enabled,
        }),
      });
      const payload = await responsePayload(response);
      if (!payload.skill) throw new Error("Fusion saved the skill without returning its state.");
      const saved = payload.skill;
      setSkills((current) => {
        const next = selected
          ? current.map((skill) => skill.id === saved.id ? saved : skill)
          : [...current, saved];
        return next.sort((left, right) => left.name.localeCompare(right.name));
      });
      choose(saved);
      setStatus(selected ? "Skill saved." : "Skill created and enabled for this workspace.");
    } catch (saveError) {
      setError(saveError instanceof Error ? saveError.message : "The skill could not be saved.");
    } finally {
      setSaving(false);
    }
  };

  const remove = async () => {
    if (!selected || deleting) return;
    if (!deleteArmed) {
      setDeleteArmed(true);
      setStatus("Confirm permanent deletion below.");
      return;
    }
    setDeleting(true);
    setError(null);
    try {
      await responsePayload(await fetch("/api/skills", {
        method: "DELETE",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: selected.id }),
      }));
      const next = skills.filter((skill) => skill.id !== selected.id);
      setSkills(next);
      if (next.length > 0) choose(next[0]);
      else newSkill();
      setStatus("Skill deleted.");
    } catch (deleteError) {
      setError(deleteError instanceof Error ? deleteError.message : "The skill could not be deleted.");
    } finally {
      setDeleting(false);
      setDeleteArmed(false);
    }
  };

  return (
    <SettingsPageFrame className="skill-settings">
        <header className="settings-header">
          <div><span className="settings-kicker">Reusable agent guidance</span><h2 id="skill-settings-title">Agent skills</h2></div>
        </header>

        <div className="skill-settings-intro">
          <BookOpenCheck size={18} aria-hidden="true" />
          <div><strong>Owned by your Fusion identity</strong><span>Enable a skill per workspace. Mastra loads matching skills on demand; subscription runtimes receive the same bounded instructions.</span></div>
        </div>

        <div className="skill-settings-body">
          <aside className="skill-library" aria-label="Skill library">
            <div className="skill-library-heading">
              <div><span>Workspace</span><strong title={workspaceKey}>{workspaceLabel}</strong></div>
              <button type="button" onClick={newSkill}><Plus size={15} /> New skill</button>
            </div>
            {loading ? (
              <div className="skill-library-state" role="status"><LoaderCircle className="spin" size={18} /> Loading skills</div>
            ) : error && skills.length === 0 ? (
              <div className="skill-library-state skill-library-error" role="alert">
                <CircleOff size={18} />
                <strong>Skills unavailable</strong>
                <span>{error}</span>
                <button type="button" onClick={() => void load()}>Try again</button>
              </div>
            ) : skills.length === 0 ? (
              <div className="skill-library-state"><CircleOff size={18} /><strong>No skills yet</strong><span>Create focused guidance for review, testing, releases, or your own workflow.</span></div>
            ) : (
              <div className="skill-library-list">
                {skills.map((skill) => (
                  <button type="button" key={skill.id} className={skill.id === selectedId ? "active" : ""} aria-pressed={skill.id === selectedId} onClick={() => choose(skill)}>
                    <BookOpenCheck size={16} aria-hidden="true" />
                    <span><strong>{skill.name}</strong><small>{skill.description}</small></span>
                    <em className={skill.enabled ? "enabled" : ""}>{skill.enabled ? "Enabled" : "Off"}</em>
                  </button>
                ))}
              </div>
            )}
          </aside>

          <form className="skill-editor" onSubmit={(event) => { event.preventDefault(); void save(); }}>
            <div className="skill-editor-heading">
              <div><span>{selected ? "Edit skill" : "New skill"}</span><strong>{selected?.name ?? "Define reusable instructions"}</strong></div>
              <button type="button" role="switch" aria-checked={draft.enabled} className={draft.enabled ? "enabled" : ""} onClick={() => setDraft((current) => ({ ...current, enabled: !current.enabled }))}>
                <i aria-hidden="true"><Check size={12} /></i><span>{draft.enabled ? `Enabled for ${workspaceLabel}` : `Disabled for ${workspaceLabel}`}</span>
              </button>
            </div>

            <label htmlFor="skill-name"><span>Skill ID</span><input id="skill-name" autoComplete="off" spellCheck={false} value={draft.name} placeholder="release-checklist" onChange={(event) => setDraft((current) => ({ ...current, name: event.target.value.toLowerCase().replace(/[^a-z0-9-]/g, "-").replace(/-+/g, "-") }))} /><small>Lowercase letters, numbers, and hyphens. The agent uses this identifier to invoke the skill.</small></label>
            <label htmlFor="skill-description"><span>When to use it</span><input id="skill-description" value={draft.description} maxLength={600} placeholder="Use when preparing a production release." onChange={(event) => setDraft((current) => ({ ...current, description: event.target.value }))} /><small>Describe the trigger clearly so the agent can choose the skill correctly.</small></label>
            <label className="skill-instructions-field" htmlFor="skill-instructions"><span>Instructions</span><textarea id="skill-instructions" value={draft.instructions} maxLength={20_000} placeholder={"## Release checklist\n\n1. Run the relevant checks\n2. Update release notes\n3. Report unresolved risk"} onChange={(event) => setDraft((current) => ({ ...current, instructions: event.target.value }))} /><small>Markdown, up to 20,000 characters. Fusion safety and the current request remain higher priority.</small></label>

            <div className="skill-editor-status" aria-live="polite">
              {error ? <span role="alert" className="error">{error}</span> : <span>{status ?? (dirty ? "Unsaved changes" : selected ? "Skill saved" : "Complete every field to create this skill")}</span>}
            </div>
            <footer className="skill-editor-actions">
              {selected ? (
                deleteArmed ? <div className="skill-delete-confirm"><span>Delete this skill permanently?</span><button type="button" onClick={() => { setDeleteArmed(false); setStatus(null); }}>Cancel</button><button type="button" className="danger" disabled={deleting} onClick={() => void remove()}>{deleting ? <LoaderCircle className="spin" size={14} /> : <Trash2 size={14} />} Delete</button></div>
                  : <button type="button" className="skill-delete" onClick={() => void remove()}><Trash2 size={14} /> Delete skill</button>
              ) : <span />}
              <button type="submit" className="settings-save" disabled={!valid || !dirty || saving}>{saving ? <LoaderCircle className="spin" size={14} /> : <Save size={14} />}{saving ? "Saving" : selected ? "Save skill" : "Create skill"}</button>
            </footer>
          </form>
        </div>
      </SettingsPageFrame>
  );
}
