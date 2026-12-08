export type ConnectedServerSummary = {
  id: string;
  kind: "local" | "ssh" | "archived";
  label: string;
  renameLabel?: string;
  host?: string;
  status?: "connected" | "unavailable" | "unknown";
  statusReason?: string;
  archived: boolean;
  canDisconnect: boolean;
  deleteState?: string;
  memoryCount: number;
  chatCount?: number;
};

export type ConnectedServersPayload = {
  servers: ConnectedServerSummary[];
  selection: string;
  notAssignedChatCount?: number;
  defaultWorkspaceId: string | null;
  defaultWorkspaceLabel: string;
  defaultFolderOptions: { id: string; label: string }[];
  canAddServer: boolean;
  pairingScope?: string;
  chatSyncEnabled?: boolean;
  connectionsUnavailable: boolean;
};
