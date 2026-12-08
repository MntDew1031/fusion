"use client";

import {
  FileText,
  FolderTree,
  Link2,
  ListTree,
  LoaderCircle,
  LocateFixed,
  Orbit,
  Pause,
  Play,
  RefreshCw,
  Rotate3D,
  Search,
  Settings2,
  X,
  ZoomIn,
  ZoomOut,
} from "lucide-react";
import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type PointerEvent as ReactPointerEvent,
  type WheelEvent as ReactWheelEvent,
} from "react";
import {
  buildGalaxyLayout3D,
  galaxyNodeRadius,
  hashGalaxyValue,
  projectGalaxyPoint,
  type GalaxyCamera,
  type PositionedGalaxyNode,
  type ProjectedGalaxyPoint,
} from "@/lib/memory-galaxy-layout";
import type { MemoryGalaxyPayload, MemoryGalaxyScope } from "@/lib/memory-galaxy-types";

interface MemoryGalaxyProps {
  workspaceKey: string;
  onOpenVault: (workspaceKey: string) => void;
}

interface ProjectedNode extends ProjectedGalaxyPoint {
  node: PositionedGalaxyNode;
  radius: number;
}

interface GalaxyDrag {
  pointerId: number;
  x: number;
  y: number;
  startX: number;
  startY: number;
  mode: "orbit" | "pan";
  nodeId: string | null;
}

type ScopeFilter = "all" | MemoryGalaxyScope;
type LabelDensity = "focus" | "connected" | "all";

const DEFAULT_CAMERA: GalaxyCamera = { yaw: -0.42, pitch: 0.16, zoom: 0.92, panX: 0, panY: 0 };
const CLUSTER_VARS = [
  "--galaxy-cluster-1",
  "--galaxy-cluster-2",
  "--galaxy-cluster-3",
  "--galaxy-cluster-4",
  "--galaxy-cluster-5",
  "--galaxy-cluster-6",
  "--galaxy-cluster-7",
  "--galaxy-cluster-8",
  "--galaxy-cluster-9",
  "--galaxy-cluster-10",
  "--galaxy-cluster-11",
  "--galaxy-cluster-12",
] as const;

function scopeLabel(scope: ScopeFilter) {
  if (scope === "all") return "All memory";
  if (scope === "shared") return "Shared";
  if (scope === "handoffs") return "Handoffs";
  return "Workspaces";
}

function formatBytes(bytes = 0) {
  if (bytes < 1024) return `${bytes} B`;
  return `${(bytes / 1024).toFixed(bytes < 10_240 ? 1 : 0)} KB`;
}

function clusterColor(styles: CSSStyleDeclaration, cluster: string) {
  return styles.getPropertyValue(CLUSTER_VARS[hashGalaxyValue(cluster) % CLUSTER_VARS.length]).trim();
}

function drawNodeShape(context: CanvasRenderingContext2D, projected: ProjectedNode) {
  const { node, radius, x, y } = projected;
  context.beginPath();
  if (node.kind === "workspace") {
    context.moveTo(x, y - radius * 1.25);
    context.lineTo(x + radius * 1.25, y);
    context.lineTo(x, y + radius * 1.25);
    context.lineTo(x - radius * 1.25, y);
    context.closePath();
  } else if (node.kind === "folder") {
    context.roundRect(x - radius, y - radius * 0.72, radius * 2, radius * 1.44, Math.min(2, radius * 0.35));
  } else {
    context.arc(x, y, radius, 0, Math.PI * 2);
  }
}

function drawNodeLabel(context: CanvasRenderingContext2D, styles: CSSStyleDeclaration, node: PositionedGalaxyNode, x: number, y: number, emphasized: boolean) {
  const label = node.label.length > 38 ? `${node.label.slice(0, 36)}…` : node.label;
  context.save();
  const size = styles.getPropertyValue(emphasized ? "--spectrum-type-small" : "--spectrum-type-caption").trim();
  context.font = `${emphasized ? 600 : 400} ${size} ${styles.getPropertyValue("--font-sans").trim()}`;
  const width = context.measureText(label).width;
  const left = x + 8;
  const top = y - 8;
  if (emphasized) {
    context.fillStyle = styles.getPropertyValue("--galaxy-label-background").trim();
    context.beginPath();
    context.roundRect(left - 4, top - 4, width + 8, 20, 4);
    context.fill();
  }
  context.fillStyle = styles.getPropertyValue(emphasized ? "--galaxy-label" : "--galaxy-label-muted").trim();
  context.fillText(label, left, top + 12);
  context.restore();
}

export function MemoryGalaxy({ workspaceKey, onOpenVault }: MemoryGalaxyProps) {
  const [payload, setPayload] = useState<MemoryGalaxyPayload | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [query, setQuery] = useState("");
  const [scope, setScope] = useState<ScopeFilter>("all");
  const [showHierarchy, setShowHierarchy] = useState(true);
  const [showReferences, setShowReferences] = useState(true);
  const [showOrphans, setShowOrphans] = useState(true);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [hoveredId, setHoveredId] = useState<string | null>(null);
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [notesOpen, setNotesOpen] = useState(false);
  const [autoOrbit, setAutoOrbit] = useState(false);
  const [labelDensity, setLabelDensity] = useState<LabelDensity>("connected");
  const [nodeScale, setNodeScale] = useState(1);
  const [reducedMotion, setReducedMotion] = useState(false);
  const [viewport, setViewport] = useState({ width: 1, height: 1 });
  const [cameraEpoch, setCameraEpoch] = useState(0);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const projectedRef = useRef<ProjectedNode[]>([]);
  const cameraRef = useRef<GalaxyCamera>({ ...DEFAULT_CAMERA });
  const dragRef = useRef<GalaxyDrag | null>(null);
  const reducedMotionRef = useRef(false);

  const fetchGalaxy = useCallback(async () => {
    const response = await fetch(`/api/memory-vault?workspaceKey=${encodeURIComponent(workspaceKey)}&view=graph`, { cache: "no-store" });
    const body = await response.json() as MemoryGalaxyPayload & { error?: string };
    if (!response.ok) throw new Error(body.error ?? "Memory Galaxy could not be loaded.");
    return body;
  }, [workspaceKey]);

  const loadGalaxy = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const body = await fetchGalaxy();
      setPayload(body);
      setSelectedId((current) => current && body.nodes.some((node) => node.id === current) ? current : null);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Memory Galaxy could not be loaded.");
    } finally {
      setLoading(false);
    }
  }, [fetchGalaxy]);

  useEffect(() => {
    let active = true;
    void fetchGalaxy()
      .then((body) => {
        if (!active) return;
        setPayload(body);
        setSelectedId((current) => current && body.nodes.some((node) => node.id === current) ? current : null);
        setError(null);
      })
      .catch((reason: unknown) => {
        if (active) setError(reason instanceof Error ? reason.message : "Memory Galaxy could not be loaded.");
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => { active = false; };
  }, [fetchGalaxy]);

  useEffect(() => {
    const reload = () => void loadGalaxy();
    window.addEventListener("fusion:memory-vault-updated", reload);
    return () => window.removeEventListener("fusion:memory-vault-updated", reload);
  }, [loadGalaxy]);

  useEffect(() => {
    const media = window.matchMedia("(prefers-reduced-motion: reduce)");
    const sync = () => {
      reducedMotionRef.current = media.matches;
      setReducedMotion(media.matches);
      if (media.matches) setAutoOrbit(false);
    };
    sync();
    media.addEventListener("change", sync);
    return () => media.removeEventListener("change", sync);
  }, []);

  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const observer = new ResizeObserver(([entry]) => {
      if (!entry) return;
      setViewport({ width: Math.max(1, entry.contentRect.width), height: Math.max(1, entry.contentRect.height) });
    });
    observer.observe(canvas);
    return () => observer.disconnect();
  }, []);

  const positionedNodes = useMemo(() => buildGalaxyLayout3D(payload?.nodes ?? []), [payload?.nodes]);
  const nodeById = useMemo(() => new Map(positionedNodes.map((node) => [node.id, node])), [positionedNodes]);
  const needle = query.trim().toLowerCase();
  const visibleNodes = useMemo(() => positionedNodes.filter((node) => {
    if (scope !== "all" && node.scope !== scope) return false;
    if (!showOrphans && node.kind === "note" && node.referenceCount === 0) return false;
    return true;
  }), [positionedNodes, scope, showOrphans]);
  const visibleNodeIds = useMemo(() => new Set(visibleNodes.map((node) => node.id)), [visibleNodes]);
  const visibleEdges = useMemo(() => (payload?.edges ?? []).filter((edge) =>
    visibleNodeIds.has(edge.source)
    && visibleNodeIds.has(edge.target)
    && (edge.kind === "hierarchy" ? showHierarchy : showReferences),
  ), [payload?.edges, showHierarchy, showReferences, visibleNodeIds]);
  const noteResults = useMemo(() => visibleNodes.filter((node) => node.kind === "note" && (!needle || `${node.label} ${node.path} ${node.excerpt ?? ""}`.toLowerCase().includes(needle))).slice(0, 120), [needle, visibleNodes]);
  const selected = selectedId ? nodeById.get(selectedId) ?? null : null;
  const connectedIds = useMemo(() => {
    if (!selected || !payload) return new Set<string>();
    return new Set(payload.edges.flatMap((edge) => edge.source === selected.id ? [edge.target] : edge.target === selected.id ? [edge.source] : []));
  }, [payload, selected]);
  const connected = useMemo(() => [...connectedIds].map((id) => nodeById.get(id)).filter((node): node is PositionedGalaxyNode => Boolean(node)).slice(0, 12), [connectedIds, nodeById]);
  const referenceEdges = payload?.edges.filter((edge) => edge.kind === "reference").length ?? 0;
  const orphanCount = payload?.nodes.filter((node) => node.kind === "note" && node.referenceCount === 0).length ?? 0;

  const drawGalaxy = useCallback(() => {
    const canvas = canvasRef.current;
    if (!canvas || viewport.width <= 1 || viewport.height <= 1) return;
    const ratio = Math.min(window.devicePixelRatio || 1, 2);
    const width = viewport.width;
    const height = viewport.height;
    if (canvas.width !== Math.round(width * ratio) || canvas.height !== Math.round(height * ratio)) {
      canvas.width = Math.round(width * ratio);
      canvas.height = Math.round(height * ratio);
    }
    const context = canvas.getContext("2d");
    if (!context) return;
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    const styles = getComputedStyle(canvas);
    context.fillStyle = styles.getPropertyValue("--galaxy-canvas").trim();
    context.fillRect(0, 0, width, height);

    const starColor = styles.getPropertyValue("--galaxy-star").trim();
    context.fillStyle = starColor;
    const starCount = Math.min(180, Math.max(72, Math.floor(width * height / 9_000)));
    for (let index = 0; index < starCount; index += 1) {
      const seed = hashGalaxyValue(`fusion-star-${index}`);
      const x = (seed % 10_000) / 10_000 * width;
      const y = ((seed >>> 9) % 10_000) / 10_000 * height;
      context.globalAlpha = 0.035 + ((seed >>> 18) % 11) / 500;
      context.fillRect(x, y, 0.65, 0.65);
    }
    context.globalAlpha = 1;

    const projected = visibleNodes.map((node) => {
      const point = projectGalaxyPoint(node, cameraRef.current, width, height);
      return { ...point, node, radius: galaxyNodeRadius(node) * point.perspective * nodeScale };
    }).sort((left, right) => left.depth - right.depth);
    projectedRef.current = projected;
    const projectedById = new Map(projected.map((point) => [point.node.id, point]));

    const edgeColor = styles.getPropertyValue("--galaxy-edge").trim();
    for (const edge of visibleEdges) {
      const source = projectedById.get(edge.source);
      const target = projectedById.get(edge.target);
      if (!source || !target) continue;
      const connectedToSelection = selectedId && (edge.source === selectedId || edge.target === selectedId);
      context.beginPath();
      context.moveTo(source.x, source.y);
      context.lineTo(target.x, target.y);
      context.strokeStyle = edgeColor;
      context.globalAlpha = connectedToSelection ? 0.72 : edge.kind === "reference" ? 0.34 : 0.22;
      context.lineWidth = connectedToSelection ? 1.35 : edge.kind === "reference" ? 0.85 : 0.62;
      context.stroke();
    }
    context.globalAlpha = 1;

    const selectedStroke = styles.getPropertyValue("--galaxy-node-selected").trim();
    const defaultStroke = styles.getPropertyValue("--galaxy-node-outline").trim();
    for (const point of projected) {
      const { node } = point;
      const haystack = `${node.label} ${node.path} ${node.excerpt ?? ""}`.toLowerCase();
      const matches = !needle || haystack.includes(needle);
      const selectedNode = selectedId === node.id;
      const hoveredNode = hoveredId === node.id;
      const connectedNode = connectedIds.has(node.id);
      const color = clusterColor(styles, node.cluster);
      context.save();
      context.globalAlpha = needle && !matches ? 0.075 : selectedId && !selectedNode && !connectedNode ? 0.3 : Math.max(0.44, Math.min(1, 0.72 + point.depth / 1_800));
      context.shadowColor = color;
      context.shadowBlur = selectedNode || hoveredNode ? 12 : node.referenceCount > 1 ? 4 : 0;
      drawNodeShape(context, point);
      if (node.kind === "scope") {
        context.strokeStyle = color;
        context.lineWidth = selectedNode ? 2.2 : 1.3;
        context.stroke();
      } else {
        context.fillStyle = color;
        context.fill();
        context.strokeStyle = selectedNode ? selectedStroke : defaultStroke;
        context.lineWidth = selectedNode ? 1.8 : 0.65;
        context.stroke();
      }
      context.restore();

      const showLabel = hoveredNode
        || selectedNode
        || (labelDensity === "all" && matches)
        || (labelDensity === "connected" && (connectedNode || node.referenceCount >= 3 || node.kind === "scope"));
      if (showLabel && !(needle && !matches)) drawNodeLabel(context, styles, node, point.x + point.radius, point.y, hoveredNode || selectedNode);
    }
  }, [connectedIds, hoveredId, labelDensity, needle, nodeScale, selectedId, viewport, visibleEdges, visibleNodes]);

  useEffect(() => {
    if (!autoOrbit || reducedMotionRef.current) {
      drawGalaxy();
      return;
    }
    let frame = 0;
    let previous = performance.now();
    const orbit = (time: number) => {
      const elapsed = Math.min(32, time - previous);
      previous = time;
      if (!dragRef.current) cameraRef.current.yaw += elapsed * 0.000075;
      drawGalaxy();
      frame = requestAnimationFrame(orbit);
    };
    frame = requestAnimationFrame(orbit);
    return () => cancelAnimationFrame(frame);
  }, [autoOrbit, cameraEpoch, drawGalaxy]);

  function commitCamera(update: (camera: GalaxyCamera) => GalaxyCamera) {
    cameraRef.current = update(cameraRef.current);
    setCameraEpoch((value) => value + 1);
  }

  function zoomBy(factor: number) {
    commitCamera((camera) => ({ ...camera, zoom: Math.min(2.8, Math.max(0.42, camera.zoom * factor)) }));
  }

  function resetCamera() {
    cameraRef.current = { ...DEFAULT_CAMERA };
    setCameraEpoch((value) => value + 1);
  }

  function pointerPosition(event: ReactPointerEvent<HTMLCanvasElement>) {
    const rect = event.currentTarget.getBoundingClientRect();
    return { x: event.clientX - rect.left, y: event.clientY - rect.top };
  }

  function hitTest(x: number, y: number) {
    let match: ProjectedNode | null = null;
    for (const projected of projectedRef.current) {
      const distance = Math.hypot(projected.x - x, projected.y - y);
      if (distance <= Math.max(8, projected.radius + 4)) match = projected;
    }
    return match?.node.id ?? null;
  }

  function beginGesture(event: ReactPointerEvent<HTMLCanvasElement>) {
    const point = pointerPosition(event);
    const nodeId = hitTest(point.x, point.y);
    dragRef.current = {
      pointerId: event.pointerId,
      ...point,
      startX: point.x,
      startY: point.y,
      mode: event.button === 2 || event.shiftKey ? "pan" : "orbit",
      nodeId,
    };
    event.currentTarget.setPointerCapture(event.pointerId);
  }

  function continueGesture(event: ReactPointerEvent<HTMLCanvasElement>) {
    const point = pointerPosition(event);
    const drag = dragRef.current;
    if (!drag || drag.pointerId !== event.pointerId) {
      setHoveredId(hitTest(point.x, point.y));
      return;
    }
    const dx = point.x - drag.x;
    const dy = point.y - drag.y;
    dragRef.current = { ...drag, ...point };
    if (drag.mode === "pan") {
      commitCamera((camera) => ({ ...camera, panX: camera.panX + dx, panY: camera.panY + dy }));
    } else {
      commitCamera((camera) => ({
        ...camera,
        yaw: camera.yaw + dx * 0.006,
        pitch: Math.max(-1.2, Math.min(1.2, camera.pitch + dy * 0.005)),
      }));
    }
  }

  function endGesture(event: ReactPointerEvent<HTMLCanvasElement>) {
    const drag = dragRef.current;
    if (!drag || drag.pointerId !== event.pointerId) return;
    const point = pointerPosition(event);
    const moved = Math.hypot(point.x - drag.startX, point.y - drag.startY);
    if (moved < 6 && drag.nodeId) setSelectedId(drag.nodeId);
    dragRef.current = null;
  }

  function handleWheel(event: ReactWheelEvent<HTMLCanvasElement>) {
    event.preventDefault();
    zoomBy(event.deltaY > 0 ? 0.9 : 1.1);
  }

  function handleCanvasKey(event: React.KeyboardEvent<HTMLCanvasElement>) {
    const step = event.shiftKey ? 0.2 : 0.08;
    if (["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "+", "=", "-", "0"].includes(event.key)) event.preventDefault();
    if (event.key === "ArrowLeft") commitCamera((camera) => ({ ...camera, yaw: camera.yaw - step }));
    if (event.key === "ArrowRight") commitCamera((camera) => ({ ...camera, yaw: camera.yaw + step }));
    if (event.key === "ArrowUp") commitCamera((camera) => ({ ...camera, pitch: Math.max(-1.2, camera.pitch - step) }));
    if (event.key === "ArrowDown") commitCamera((camera) => ({ ...camera, pitch: Math.min(1.2, camera.pitch + step) }));
    if (event.key === "+" || event.key === "=") zoomBy(1.12);
    if (event.key === "-") zoomBy(0.88);
    if (event.key === "0") resetCamera();
  }

  return <section className="memory-galaxy-page" aria-labelledby="memory-galaxy-title">
    <header className="memory-galaxy-header">
      <div className="memory-galaxy-heading"><Orbit size={17} aria-hidden="true" /><h1 id="memory-galaxy-title">Memory Galaxy</h1></div>
      <button type="button" className="memory-galaxy-refresh" onClick={() => void loadGalaxy()} disabled={loading} aria-label="Refresh Memory Galaxy" title="Refresh Memory Galaxy"><RefreshCw className={loading ? "spin" : ""} size={15} /></button>
      {payload && <div className="memory-galaxy-telemetry" aria-label="Memory Galaxy summary">
        <span><strong>{payload.nodes.filter((node) => node.kind === "note").length}</strong> notes</span>
        <span><strong>{referenceEdges}</strong> links</span>
        <span><strong>{orphanCount}</strong> orphans</span>
      </div>}
      <label className="memory-galaxy-search"><Search size={14} aria-hidden="true" /><input value={query} onChange={(event) => setQuery(event.target.value)} placeholder="Search titles and relative paths" aria-label="Search Memory Galaxy" /></label>
    </header>

    <div className="memory-galaxy-controls">
      <div className="memory-galaxy-camera-strip" role="group" aria-label="Galaxy orbit and zoom controls">
        <button type="button" onClick={resetCamera} aria-label="Center galaxy" title="Reset view"><LocateFixed size={16} /></button>
        <button type="button" className={autoOrbit ? "active" : ""} onClick={() => setAutoOrbit((value) => !value)} aria-label={autoOrbit ? "Pause auto orbit" : "Start auto orbit"} aria-pressed={autoOrbit}>{autoOrbit ? <Pause size={14} /> : <Play size={14} />}</button>
        <button type="button" onClick={() => zoomBy(1.16)} aria-label="Zoom in"><ZoomIn size={14} /></button>
        <button type="button" onClick={() => zoomBy(0.86)} aria-label="Zoom out"><ZoomOut size={14} /></button>
      </div>
      <div className="memory-galaxy-toolbar" role="group" aria-label="Galaxy view options">
        <button type="button" className={notesOpen ? "active" : ""} onClick={() => { setNotesOpen((value) => !value); setSettingsOpen(false); }} aria-label="Browse memory notes" aria-pressed={notesOpen}><ListTree size={16} /></button>
        <button type="button" className={settingsOpen ? "active" : ""} onClick={() => { setSettingsOpen((value) => !value); setNotesOpen(false); }} aria-label="Galaxy display settings" aria-pressed={settingsOpen}><Settings2 size={16} /></button>
      </div>
    </div>

    <div className="memory-galaxy-body">
      <div className="memory-galaxy-field">
        {loading && <div className="memory-galaxy-state" role="status"><LoaderCircle className="spin" size={22} /><strong>Loading Memory Galaxy…</strong></div>}
        {error && <div className="memory-galaxy-state error" role="alert"><Orbit size={24} /><strong>Galaxy unavailable</strong><span>{error}</span><button onClick={() => void loadGalaxy()}>Retry</button></div>}
        {!loading && !error && visibleNodes.length === 0 && <div className="memory-galaxy-state"><Orbit size={24} /><strong>No memories in this view</strong><span>Create a Markdown memory or change the active filters.</span><button onClick={() => onOpenVault(workspaceKey)}>Open Memory Vault</button></div>}
        <canvas
          ref={canvasRef}
          className="memory-galaxy-canvas"
          role="img"
          tabIndex={0}
          aria-label={`Interactive 3D Memory Galaxy with ${visibleNodes.length} nodes and ${visibleEdges.length} visible links`}
          aria-describedby="memory-galaxy-instructions"
          onPointerDown={beginGesture}
          onPointerMove={continueGesture}
          onPointerUp={endGesture}
          onPointerCancel={endGesture}
          onPointerLeave={() => { if (!dragRef.current) setHoveredId(null); }}
          onContextMenu={(event) => event.preventDefault()}
          onWheel={handleWheel}
          onKeyDown={handleCanvasKey}
        />

        {settingsOpen && <aside className="memory-galaxy-popover memory-galaxy-settings" aria-label="Galaxy display settings">
          <header><span><Settings2 size={14} /> DISPLAY</span><button onClick={() => setSettingsOpen(false)} aria-label="Close galaxy display settings"><X size={14} /></button></header>
          <section>
            <h2>Scope</h2>
            <div className="memory-scope-filter" role="group" aria-label="Memory scope">
              {(["all", "workspace", "shared", "handoffs"] as const).map((value) => <button key={value} className={scope === value ? "active" : ""} aria-pressed={scope === value} onClick={() => setScope(value)}>{scopeLabel(value)}</button>)}
            </div>
          </section>
          <section>
            <h2>Connections</h2>
            <label><input type="checkbox" checked={showReferences} onChange={(event) => setShowReferences(event.target.checked)} /><Link2 size={14} /><span>Note links</span></label>
            <label><input type="checkbox" checked={showHierarchy} onChange={(event) => setShowHierarchy(event.target.checked)} /><FolderTree size={14} /><span>Folder structure</span></label>
            <label><input type="checkbox" checked={showOrphans} onChange={(event) => setShowOrphans(event.target.checked)} /><Orbit size={14} /><span>Orphan notes</span></label>
          </section>
          <section>
            <h2>Field</h2>
            <label className="memory-galaxy-select"><span>Labels</span><select value={labelDensity} onChange={(event) => setLabelDensity(event.target.value as LabelDensity)}><option value="focus">Focus only</option><option value="connected">Hubs + focus</option><option value="all">All nodes</option></select></label>
            <label className="memory-galaxy-range"><span>Star size <output>{Math.round(nodeScale * 100)}%</output></span><input type="range" min="0.7" max="1.55" step="0.05" value={nodeScale} onChange={(event) => setNodeScale(Number(event.target.value))} /></label>
            <label><input type="checkbox" checked={autoOrbit} onChange={(event) => setAutoOrbit(event.target.checked)} disabled={reducedMotion} /><Rotate3D size={14} /><span>Auto orbit</span></label>
          </section>
        </aside>}

        {notesOpen && <aside className="memory-galaxy-popover memory-galaxy-notes" aria-label="Memory notes">
          <header><span><ListTree size={14} /> NOTES</span><em>{noteResults.length}</em><button onClick={() => setNotesOpen(false)} aria-label="Close memory notes"><X size={14} /></button></header>
          <div>
            {noteResults.map((node) => <button key={node.id} className={selectedId === node.id ? "active" : ""} onClick={() => { setSelectedId(node.id); setNotesOpen(false); }}><FileText size={13} /><span><strong>{node.label}</strong><small>{node.path}</small></span><em>{node.referenceCount}</em></button>)}
            {!loading && noteResults.length === 0 && <p>No memories match this view.</p>}
          </div>
        </aside>}

        <div className="memory-galaxy-legend" aria-label="Graph legend"><span className="note">Note</span><span className="folder">Folder</span><span className="reference">Reference</span></div>
        <p id="memory-galaxy-instructions" className="memory-galaxy-instructions">Drag to orbit · Shift/right-drag to pan · Scroll to zoom · Arrow keys rotate · 0 recenters</p>

        <div className="galaxy-accessible-nodes sr-only" aria-label="Memory Galaxy nodes">
          {visibleNodes.map((node) => {
            const matches = !needle || `${node.label} ${node.path} ${node.excerpt ?? ""}`.toLowerCase().includes(needle);
            return <button key={node.id} className={`galaxy-node ${needle && !matches ? "muted" : ""}`} onClick={() => setSelectedId(node.id)}>{node.kind} {node.label}, {node.referenceCount} note links</button>;
          })}
        </div>
        <div className="galaxy-edge-contract sr-only" aria-hidden="true">
          {visibleEdges.map((edge) => <span key={edge.id} className={`galaxy-edge ${edge.kind}`} />)}
        </div>
      </div>

      <aside className={`memory-galaxy-inspector ${selected && !settingsOpen && !notesOpen ? "open" : ""}`} aria-label="Selected memory details">
        {selected ? <>
          <header><span>{selected.kind}</span><button onClick={() => setSelectedId(null)} aria-label="Close memory details"><X size={15} /></button></header>
          <div className={`memory-galaxy-selected-icon kind-${selected.kind}`}>{selected.kind === "note" ? <FileText size={19} /> : <FolderTree size={19} />}</div>
          <h2>{selected.label}</h2>
          <code>{selected.path}</code>
          {selected.excerpt && <p>{selected.excerpt}</p>}
          <dl>
            <div><dt>Connections</dt><dd>{selected.referenceCount}</dd></div>
            {selected.kind === "note" && <div><dt>Size</dt><dd>{formatBytes(selected.size)}</dd></div>}
            {selected.updatedAt && <div><dt>Updated</dt><dd>{new Date(selected.updatedAt).toLocaleDateString()}</dd></div>}
          </dl>
          {connected.length > 0 && <section><h3>Connected</h3>{connected.map((node) => <button key={node.id} onClick={() => setSelectedId(node.id)}><span>{node.label}</span><small>{node.kind}</small></button>)}</section>}
          <button className="memory-galaxy-open-vault" onClick={() => onOpenVault(selected.workspaceKey ?? workspaceKey)}><FolderTree size={14} /> Open in Memory Vault</button>
        </> : null}
      </aside>
    </div>
    {payload?.truncated && <footer className="memory-galaxy-budget">Link parsing was bounded to {payload.parsedDocuments} documents for a responsive graph. Every folder and note is still shown.</footer>}
  </section>;
}
