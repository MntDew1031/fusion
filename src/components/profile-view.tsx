"use client";

import { ArrowLeft, Check, Edit3, Flame, LogIn, LogOut, Save, X } from "lucide-react";
import Image from "next/image";
import { useEffect, useMemo, useRef, useState } from "react";
import {
  type ActivityMap,
  type FusionProfile,
  activityDateKey,
  DEFAULT_PROFILE,
} from "@/lib/profile";

type AuthIdentity = {
  firstName?: string | null;
  lastName?: string | null;
  email?: string | null;
  profilePictureUrl?: string | null;
} | null;

function startOfHeatmap() {
  const date = new Date();
  date.setHours(0, 0, 0, 0);
  date.setDate(date.getDate() - 364 - date.getDay());
  return date;
}

function streak(activity: ActivityMap) {
  let count = 0;
  const date = new Date();
  while ((activity[activityDateKey(date)] ?? 0) > 0) {
    count += 1;
    date.setDate(date.getDate() - 1);
  }
  return count;
}

export function ProfileView({
  profile,
  activity,
  identity,
  authEnabled,
  onBack,
  onSave,
  embedded = false,
}: {
  profile: FusionProfile;
  activity: ActivityMap;
  identity: AuthIdentity;
  authEnabled: boolean;
  onBack: () => void;
  onSave: (profile: FusionProfile) => void;
  embedded?: boolean;
}) {
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState(profile);
  const editButtonRef = useRef<HTMLButtonElement>(null);
  const heatmapScrollRef = useRef<HTMLDivElement>(null);
  const cells = useMemo(() => {
    const start = startOfHeatmap();
    return Array.from({ length: 371 }, (_, index) => {
      const date = new Date(start);
      date.setDate(start.getDate() + index);
      const key = activityDateKey(date);
      return { key, count: activity[key] ?? 0 };
    });
  }, [activity]);
  const total = Object.values(activity).reduce((sum, count) => sum + count, 0);
  const activeDays = Object.values(activity).filter(Boolean).length;
  const displayName = profile.displayName || [identity?.firstName, identity?.lastName].filter(Boolean).join(" ") || "Fusion Developer";
  const avatar = profile.avatarUrl || identity?.profilePictureUrl || "";

  useEffect(() => {
    const scrollArea = heatmapScrollRef.current;
    if (scrollArea) scrollArea.scrollLeft = scrollArea.scrollWidth;
  }, [cells]);

  const closeEditor = () => {
    setEditing(false);
    if (embedded) editButtonRef.current?.focus();
  };

  const editor = editing && (
    <section className="profile-editor" role={embedded ? undefined : "dialog"} aria-modal={embedded ? undefined : true} aria-labelledby="profile-editor-title" onMouseDown={(event) => event.stopPropagation()}>
      <header><div><span>Personalization</span><h2 id="profile-editor-title">Edit profile</h2></div>{!embedded && <button onClick={closeEditor} aria-label="Close profile editor"><X size={17} /></button>}</header>
      <label><span>Display name</span><input autoFocus={embedded} value={draft.displayName} onChange={(event) => setDraft({ ...draft, displayName: event.target.value })} /></label>
      <label><span>Handle</span><input value={draft.handle} onChange={(event) => setDraft({ ...draft, handle: event.target.value.replace(/[^a-zA-Z0-9-_]/g, "") })} /></label>
      <label><span>Bio</span><textarea value={draft.bio} onChange={(event) => setDraft({ ...draft, bio: event.target.value })} /></label>
      <label><span>Avatar URL</span><input type="url" value={draft.avatarUrl} onChange={(event) => setDraft({ ...draft, avatarUrl: event.target.value })} placeholder="https://…" /></label>
      <label><span>Accent</span><input type="color" value={draft.accent} onChange={(event) => setDraft({ ...draft, accent: event.target.value })} /></label>
      <footer><button onClick={closeEditor}>Cancel</button><button className="primary" onClick={() => { onSave(draft); closeEditor(); }}><Save size={15} /> Save profile</button></footer>
    </section>
  );

  return (
    <section className="profile-view" style={{ "--profile-accent": profile.accent === DEFAULT_PROFILE.accent ? undefined : profile.accent } as React.CSSProperties}>
      <header className="profile-toolbar">
        {!embedded && <button onClick={onBack}><ArrowLeft size={16} /> Back to workspace</button>}
        <div>
          {authEnabled ? (
            <a href="/sign-out"><LogOut size={15} /> Sign out</a>
          ) : (
            <a href="/sign-in"><LogIn size={15} /> Connect WorkOS</a>
          )}
          <button ref={editButtonRef} onClick={() => { setDraft(profile); setEditing(true); }}><Edit3 size={15} /> Edit profile</button>
        </div>
      </header>

      {embedded && editor}

      <div className="profile-content" hidden={embedded && editing}>
        <div className="profile-identity">
          <div className="profile-avatar">
            {avatar ? <Image src={avatar} alt="" width={84} height={84} unoptimized /> : <span>{displayName.slice(0, 1).toUpperCase()}</span>}
          </div>
          <h1>{displayName}</h1>
          <p>@{profile.handle}</p>
          <small>{profile.bio}</small>
          {identity?.email && <em>{identity.email}</em>}
        </div>

        <div className="profile-stats">
          <div><strong>{total}</strong><span>AI actions</span></div>
          <div><strong>{activeDays}</strong><span>Active days</span></div>
          <div><strong>{streak(activity)}</strong><span>Current streak</span></div>
          <div><strong>{Math.max(0, ...Object.values(activity))}</strong><span>Peak day</span></div>
        </div>

        <section className="activity-card">
          <div className="activity-heading">
            <div><Flame size={17} /><strong>Fusion activity</strong></div>
            <span>Last 52 weeks</span>
          </div>
          <div className="heatmap-scroll" ref={heatmapScrollRef}>
            <div className="heatmap" role="img" aria-label={`Fusion usage heat map: ${total} AI actions across ${activeDays} active days in the last 52 weeks.`}>
              {cells.map((cell) => {
                const level = cell.count === 0 ? 0 : cell.count < 3 ? 1 : cell.count < 6 ? 2 : cell.count < 10 ? 3 : 4;
                return <span key={cell.key} aria-hidden="true" className={`heat-cell level-${level}`} title={`${cell.key}: ${cell.count} actions`} />;
              })}
            </div>
          </div>
          <div className="heat-legend"><span>Less</span>{[0, 1, 2, 3, 4].map((level) => <i key={level} className={`heat-cell level-${level}`} />)}<span>More</span></div>
        </section>

        <section className="identity-card">
          <div><Check size={17} /><strong>{authEnabled ? "WorkOS identity ready" : "Local profile mode"}</strong></div>
          <p>{authEnabled ? "Authentication and session management are provided by WorkOS AuthKit." : "Add the WorkOS environment variables to require sign-in for Fusion and its APIs."}</p>
        </section>
      </div>

      {!embedded && editing && (
        <div className="settings-backdrop" onMouseDown={closeEditor}>{editor}</div>
      )}
    </section>
  );
}
