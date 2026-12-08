import assert from "node:assert/strict";
import { buildMemoryGalaxy, memoryNoteProvenance } from "../src/lib/memory-galaxy";
import { buildGalaxyLayout3D, galaxyNodeRadius, projectGalaxyPoint } from "../src/lib/memory-galaxy-layout";

const now = Date.now();
const graph = buildMemoryGalaxy({
  inventory: [
    { path: "shared/preferences/editor.md", size: 52, updatedAt: now, hash: "a".repeat(64) },
    { path: "workspaces/server-example-compute-5/project/architecture.md", size: 90, updatedAt: now, hash: "b".repeat(64) },
    { path: "workspaces/server-example-compute-5/project/roadmap.md", size: 84, updatedAt: now, hash: "c".repeat(64) },
    { path: "handoffs/next-agent.md", size: 48, updatedAt: now, hash: "d".repeat(64) },
  ],
  directories: ["shared/preferences", "workspaces/server-example-compute-5/project", "handoffs/archive"],
  workspaces: [{ key: "server-example-compute-5", label: "example-compute-5", kind: "ssh", connected: true, memoryCount: 2 }],
  documents: [
    { path: "shared/preferences/editor.md", content: "# Editor\nUse strict TypeScript. See [[architecture]].", size: 52, updatedAt: now },
    { path: "workspaces/server-example-compute-5/project/architecture.md", content: "# Architecture\nContinue with the [roadmap](roadmap.md).", size: 90, updatedAt: now },
    { path: "workspaces/server-example-compute-5/project/roadmap.md", content: "# Roadmap\nShip the graph.", size: 84, updatedAt: now },
    { path: "handoffs/next-agent.md", content: "# Handoff\nNo links yet.", size: 48, updatedAt: now },
  ],
});

assert.equal(graph.nodes.find((node) => node.path === "workspaces/server-example-compute-5")?.label, "example-compute-5");
assert(graph.nodes.some((node) => node.path === "workspaces/server-example-compute-5/project" && node.kind === "folder"));
assert(graph.edges.some((edge) => edge.kind === "hierarchy" && edge.target === "note:workspaces/server-example-compute-5/project/architecture.md"));
assert(graph.edges.some((edge) => edge.kind === "reference" && edge.source === "note:shared/preferences/editor.md" && edge.target === "note:workspaces/server-example-compute-5/project/architecture.md"));
assert(graph.edges.some((edge) => edge.kind === "reference" && edge.source === "note:workspaces/server-example-compute-5/project/architecture.md" && edge.target === "note:workspaces/server-example-compute-5/project/roadmap.md"));
assert.equal(graph.nodes.find((node) => node.path === "handoffs/next-agent.md")?.referenceCount, 0);
assert.match(graph.nodes.find((node) => node.path === "shared/preferences/editor.md")?.excerpt ?? "", /strict TypeScript/);
const architectureProvenance = memoryNoteProvenance(graph, "workspaces/server-example-compute-5/project/architecture.md");
assert.deepEqual(architectureProvenance.incoming.map((memory) => memory.path), ["shared/preferences/editor.md"]);
assert.deepEqual(architectureProvenance.outgoing.map((memory) => memory.path), ["workspaces/server-example-compute-5/project/roadmap.md"]);
assert.equal(architectureProvenance.parsedDocuments, 4);
assert.equal(architectureProvenance.truncated, false);
const firstLayout = buildGalaxyLayout3D(graph.nodes);
const secondLayout = buildGalaxyLayout3D([...graph.nodes].reverse());
const stableById = (nodes: typeof firstLayout) => new Map(nodes.map((node) => [node.id, { x: node.x, y: node.y, z: node.z, cluster: node.cluster }]));
assert.deepEqual(stableById(firstLayout), stableById(secondLayout), "Galaxy positions remain stable regardless of API ordering");
assert(new Set(firstLayout.map((node) => node.cluster)).size >= 3, "Memory scopes form distinct spatial clusters");
assert(galaxyNodeRadius({ ...graph.nodes.find((node) => node.kind === "note")!, referenceCount: 9 }) > galaxyNodeRadius({ ...graph.nodes.find((node) => node.kind === "note")!, referenceCount: 0 }), "Connected notes render as larger stars");
const projection = projectGalaxyPoint({ x: 100, y: 20, z: 80 }, { yaw: 0.4, pitch: 0.2, zoom: 1, panX: 0, panY: 0 }, 1200, 800);
assert(Number.isFinite(projection.x) && Number.isFinite(projection.y));
assert(projection.perspective >= 0.48 && projection.perspective <= 1.72);
console.log("Memory Galaxy graph tests passed.");
