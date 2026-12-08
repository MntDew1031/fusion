export type MemoryGalaxyScope = "shared" | "handoffs" | "workspace";

export type MemoryGalaxyNodeKind = "scope" | "workspace" | "folder" | "note";

export interface MemoryGalaxyNode {
  id: string;
  kind: MemoryGalaxyNodeKind;
  scope: MemoryGalaxyScope;
  label: string;
  path: string;
  parentId?: string;
  workspaceKey?: string;
  size?: number;
  updatedAt?: number;
  excerpt?: string;
  referenceCount: number;
}

export interface MemoryGalaxyEdge {
  id: string;
  source: string;
  target: string;
  kind: "hierarchy" | "reference";
}

export interface MemoryGalaxyPayload {
  nodes: MemoryGalaxyNode[];
  edges: MemoryGalaxyEdge[];
  generatedAt: number;
  parsedDocuments: number;
  truncated: boolean;
}

export interface MemoryNoteReference {
  path: string;
  label: string;
  workspaceKey?: string;
  excerpt?: string;
  size?: number;
  updatedAt?: number;
}

export interface MemoryNoteProvenance {
  path: string;
  incoming: MemoryNoteReference[];
  outgoing: MemoryNoteReference[];
  parsedDocuments: number;
  truncated: boolean;
}

export interface MemoryGalaxySourceDocument {
  path: string;
  content: string;
  size: number;
  updatedAt: number;
}
