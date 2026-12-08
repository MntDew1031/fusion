"use client";

import { Check, ChevronDown, LoaderCircle, Orbit, RefreshCw, Search, Settings2 } from "lucide-react";
import { useEffect, useId, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from "react";

export type ModelOption = {
  id: string;
  label?: string;
  detail?: string;
};

export function ModelCombobox({
  label,
  value,
  models,
  selectedDetail,
  automatic,
  loading = false,
  online = true,
  unavailableReason,
  offline,
  staleSince,
  compact = false,
  helperText,
  footerExtra,
  onChange,
  onRefresh,
  onManage,
}: {
  label: string;
  value: string;
  models: readonly (string | ModelOption)[];
  selectedDetail?: string;
  automatic?: ModelOption;
  loading?: boolean;
  online?: boolean;
  unavailableReason?: string;
  offline?: boolean;
  staleSince?: string | null;
  compact?: boolean;
  helperText?: string;
  footerExtra?: ReactNode;
  onChange: (modelId: string) => void;
  onRefresh?: () => void;
  onManage?: () => void;
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [activeIndex, setActiveIndex] = useState(0);
  const rootRef = useRef<HTMLDivElement>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const searchRef = useRef<HTMLInputElement>(null);
  const listboxId = useId();
  const descriptionId = useId();

  const options = useMemo(() => {
    const entries = new Map<string, ModelOption>();
    for (const model of models) {
      const option = typeof model === "string" ? { id: model.trim() } : model;
      if (option.id && !entries.has(option.id)) entries.set(option.id, option);
    }
    const discovered = [...entries.values()].sort((left, right) => (left.label ?? left.id).localeCompare(right.label ?? right.id));
    return automatic ? [automatic, ...discovered.filter((option) => option.id !== automatic.id)] : discovered;
  }, [automatic, models]);

  const filtered = useMemo(() => {
    const normalized = query.trim().toLowerCase();
    const matches = normalized
      ? options.filter((option) => `${option.label ?? ""} ${option.id}`.toLowerCase().includes(normalized))
      : options;
    if (!compact && normalized && normalized.length <= 200 && !options.some((option) => option.id.toLowerCase() === normalized)) {
      return [...matches, { id: query.trim(), label: "Use exact model ID", detail: query.trim() }];
    }
    return matches;
  }, [compact, options, query]);
  const clampedActiveIndex = Math.min(activeIndex, Math.max(0, filtered.length - 1));

  useEffect(() => {
    if (!open) return;
    const closeOnOutsidePress = (event: PointerEvent) => {
      if (!rootRef.current?.contains(event.target as Node)) setOpen(false);
    };
    window.document.addEventListener("pointerdown", closeOnOutsidePress);
    return () => window.document.removeEventListener("pointerdown", closeOnOutsidePress);
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const frame = window.requestAnimationFrame(() => searchRef.current?.focus());
    return () => window.cancelAnimationFrame(frame);
  }, [open]);

  const openMenu = () => {
    setActiveIndex(0);
    setOpen(true);
  };

  const select = (modelId: string) => {
    onChange(modelId);
    setOpen(false);
    setQuery("");
    window.requestAnimationFrame(() => triggerRef.current?.focus());
  };

  const onSearchKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "ArrowDown") {
      event.preventDefault();
      setActiveIndex((current) => Math.min(current + 1, filtered.length - 1));
    }
    if (event.key === "ArrowUp") {
      event.preventDefault();
      setActiveIndex((current) => Math.max(current - 1, 0));
    }
    if (event.key === "Enter" && filtered[clampedActiveIndex]) {
      event.preventDefault();
      select(filtered[clampedActiveIndex].id);
    }
    if (event.key === "Escape") {
      event.preventDefault();
      setOpen(false);
      triggerRef.current?.focus();
    }
  };

  const selected = options.find((option) => option.id === value);
  const displayName = selected?.label ?? (value || "Deployment default");
  const modelCharacters = compact ? Array.from(displayName) : [];
  const shortenedName = modelCharacters.length > 16 ? modelCharacters.slice(0, 16).join("") + "…" : null;
  const modelStatus = `${displayName} is ${online ? "available" : "unavailable"}`;
  const statusDetail = !online && unavailableReason ? `${modelStatus}. ${unavailableReason}` : modelStatus;
  const staleTime = staleSince ? new Date(staleSince) : null;
  const updatedLabel = staleTime && Number.isFinite(staleTime.getTime()) ? staleTime.toLocaleString() : null;

  return (
    <div className={`model-combobox ${compact ? "compact" : ""}`} ref={rootRef}>
      {!compact && (
        <div className="model-combobox-label">
          <span>{label}</span>
          <em>{loading ? "discovering…" : `${models.length} available`}</em>
        </div>
      )}
      <button
        ref={triggerRef}
        type="button"
        className={compact ? "model-picker" : "model-combobox-trigger"}
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-controls={open ? listboxId : undefined}
        aria-describedby={compact ? (!online && unavailableReason ? descriptionId : undefined) : (helperText ? descriptionId : undefined)}
        title={compact ? `${label}: ${value || displayName}` : undefined}
        onClick={() => {
          if (open) setOpen(false);
          else openMenu();
        }}
        onKeyDown={(event) => {
          if (event.key === "ArrowDown" || event.key === "Enter" || event.key === " ") {
            event.preventDefault();
            openMenu();
          }
        }}
      >
        {compact ? <span className={`connection-dot ${online ? "online" : ""}`} role="img" aria-label={modelStatus} title={statusDetail} /> : <Orbit size={15} />}
        <span className={shortenedName ? "model-name-full" : undefined} aria-hidden={compact || undefined}>{displayName}</span>
        {shortenedName && <span className="model-name-short" aria-hidden="true">{shortenedName}</span>}
        {!compact && <em>{selectedDetail ?? selected?.detail ?? (value === automatic?.id ? "Provider chooses" : "Selected model")}</em>}
        <ChevronDown size={14} aria-hidden="true" />
      </button>
      {compact && !online && unavailableReason && <span className="sr-only" id={descriptionId}>{unavailableReason}</span>}

      {open && (
        <section className="model-combobox-popover" aria-label={`${label} choices`}>
          <header>
            <div>
              <strong>{label}</strong>
              <span>{loading ? "Reading provider catalog" : `${models.length} models discovered`}</span>
              {offline && <span>Provider offline. Your current choice is kept.</span>}
              {updatedLabel && <span>Last updated <time dateTime={staleSince ?? undefined}>{updatedLabel}</time></span>}
            </div>
            {onRefresh && (
              <button type="button" onClick={onRefresh} disabled={loading} aria-label="Refresh available models">
                {loading ? <LoaderCircle className="spin" size={15} /> : <RefreshCw size={15} />}
              </button>
            )}
          </header>

          <label className="model-combobox-search">
            <Search size={15} aria-hidden="true" />
            <span className="sr-only">Search or enter a model ID</span>
            <input
              ref={searchRef}
              role="combobox"
              aria-expanded="true"
              aria-controls={listboxId}
              aria-activedescendant={filtered[clampedActiveIndex] ? `${listboxId}-${clampedActiveIndex}` : undefined}
              aria-autocomplete="list"
              autoCapitalize="none"
              autoCorrect="off"
              spellCheck={false}
              value={query}
              placeholder="Search available models…"
              onChange={(event) => { setQuery(event.target.value); setActiveIndex(0); }}
              onKeyDown={onSearchKeyDown}
            />
          </label>

          <div className="model-combobox-list" id={listboxId} role="listbox" aria-label="Available models">
            {filtered.map((option, index) => (
              <button
                type="button"
                role="option"
                aria-selected={option.id === value}
                id={`${listboxId}-${index}`}
                className={`${option.id === value ? "selected" : ""} ${index === clampedActiveIndex ? "keyboard-active" : ""}`}
                key={`${option.id}-${index}`}
                onMouseEnter={() => setActiveIndex(index)}
                onClick={() => select(option.id)}
              >
                <span>
                  <strong>{option.label ?? option.id}</strong>
                  {(option.label || option.detail) && <small>{option.detail ?? option.id}</small>}
                </span>
                {option.id === value && <Check size={15} aria-hidden="true" />}
              </button>
            ))}
            {filtered.length === 0 && (
              <div className="model-combobox-empty">
                <Orbit size={22} />
                <strong>No models match</strong>
                <span>Change the search or refresh the provider catalog.</span>
              </div>
            )}
          </div>

          {(onManage || footerExtra) && (
            <footer>
              {footerExtra}
              {onManage && <button type="button" onClick={() => { setOpen(false); onManage(); }}>
                <Settings2 size={14} /> Provider settings
              </button>}
            </footer>
          )}
        </section>
      )}
      {!compact && helperText && <small className="model-combobox-help" id={descriptionId}>{helperText}</small>}
    </div>
  );
}
