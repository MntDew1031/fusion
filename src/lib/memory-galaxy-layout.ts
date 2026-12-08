import type { MemoryGalaxyNode } from "@/lib/memory-galaxy-types";

export interface GalaxyPoint3D {
  x: number;
  y: number;
  z: number;
}

export interface PositionedGalaxyNode extends MemoryGalaxyNode, GalaxyPoint3D {
  cluster: string;
}

export interface GalaxyCamera {
  yaw: number;
  pitch: number;
  zoom: number;
  panX: number;
  panY: number;
}

export interface ProjectedGalaxyPoint {
  x: number;
  y: number;
  depth: number;
  perspective: number;
}

const GOLDEN_ANGLE = Math.PI * (3 - Math.sqrt(5));
const CLUSTER_RADIUS = 320;

export function hashGalaxyValue(value: string) {
  let hash = 2166136261;
  for (let index = 0; index < value.length; index += 1) {
    hash ^= value.charCodeAt(index);
    hash = Math.imul(hash, 16777619);
  }
  return hash >>> 0;
}

export function galaxyClusterKey(node: MemoryGalaxyNode) {
  if (node.scope === "shared") return "shared";
  if (node.scope === "handoffs") return "handoffs";
  return node.workspaceKey ? `workspace:${node.workspaceKey}` : "workspaces";
}

function sphericalPoint(index: number, total: number, radius: number, phase = 0): GalaxyPoint3D {
  if (total <= 1) return { x: 0, y: 0, z: 0 };
  const normalized = (index + 0.5) / total;
  const y = 1 - normalized * 2;
  const radial = Math.sqrt(Math.max(0, 1 - y * y));
  const angle = index * GOLDEN_ANGLE + phase;
  return {
    x: Math.cos(angle) * radial * radius,
    y: y * radius,
    z: Math.sin(angle) * radial * radius,
  };
}

export function buildGalaxyLayout3D(nodes: MemoryGalaxyNode[]): PositionedGalaxyNode[] {
  const clusters = [...new Set(nodes.map(galaxyClusterKey))].sort((left, right) => {
    const rank = (value: string) => value === "shared" ? 0 : value === "workspaces" ? 1 : value.startsWith("workspace:") ? 2 : 3;
    return rank(left) - rank(right) || left.localeCompare(right);
  });
  const centers = new Map(clusters.map((cluster, index) => {
    const phase = (hashGalaxyValue(cluster) % 628) / 100;
    return [cluster, sphericalPoint(index, clusters.length, clusters.length <= 2 ? 230 : CLUSTER_RADIUS, phase)] as const;
  }));

  const groups = new Map<string, MemoryGalaxyNode[]>();
  nodes.forEach((node) => {
    const cluster = galaxyClusterKey(node);
    groups.set(cluster, [...(groups.get(cluster) ?? []), node]);
  });

  const positioned = new Map<string, PositionedGalaxyNode>();
  groups.forEach((group, cluster) => {
    const center = centers.get(cluster) ?? { x: 0, y: 0, z: 0 };
    const sorted = [...group].sort((left, right) => {
      const kindRank = { scope: 0, workspace: 1, folder: 2, note: 3 } as const;
      return kindRank[left.kind] - kindRank[right.kind] || left.path.localeCompare(right.path);
    });
    sorted.forEach((node, index) => {
      if (node.kind === "scope" || node.kind === "workspace") {
        positioned.set(node.id, { ...node, ...center, cluster });
        return;
      }
      const seed = hashGalaxyValue(node.path);
      const shell = sphericalPoint(index, Math.max(2, sorted.length), 42 + Math.sqrt(index + 1) * 24, (seed % 314) / 100);
      const depthJitter = ((seed >>> 11) % 31) - 15;
      positioned.set(node.id, {
        ...node,
        cluster,
        x: center.x + shell.x,
        y: center.y + shell.y,
        z: center.z + shell.z + depthJitter,
      });
    });
  });
  return nodes.map((node) => positioned.get(node.id) ?? { ...node, x: 0, y: 0, z: 0, cluster: galaxyClusterKey(node) });
}

export function projectGalaxyPoint(point: GalaxyPoint3D, camera: GalaxyCamera, width: number, height: number): ProjectedGalaxyPoint {
  const cosYaw = Math.cos(camera.yaw);
  const sinYaw = Math.sin(camera.yaw);
  const x1 = point.x * cosYaw - point.z * sinYaw;
  const z1 = point.x * sinYaw + point.z * cosYaw;
  const cosPitch = Math.cos(camera.pitch);
  const sinPitch = Math.sin(camera.pitch);
  const y2 = point.y * cosPitch - z1 * sinPitch;
  const z2 = point.y * sinPitch + z1 * cosPitch;
  const perspective = Math.max(0.48, Math.min(1.72, 760 / Math.max(420, 760 - z2)));
  return {
    x: width / 2 + camera.panX + x1 * perspective * camera.zoom,
    y: height / 2 + camera.panY + y2 * perspective * camera.zoom,
    depth: z2,
    perspective,
  };
}

export function galaxyNodeRadius(node: MemoryGalaxyNode) {
  if (node.kind === "scope") return 5.4;
  if (node.kind === "workspace") return 4.7;
  if (node.kind === "folder") return 3.7;
  return Math.min(8.4, 3.1 + Math.sqrt(node.referenceCount) * 1.45);
}
