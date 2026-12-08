import path from "node:path";
import { existsSync } from "node:fs";
import {
  LocalFilesystem,
  Workspace,
  WORKSPACE_TOOLS,
} from "@mastra/core/workspace";
import { workosConfigured } from "@/lib/workos";
import { HOSTED_CHECKPOINT_DIRECTORY } from "@/lib/hosted-checkpoint-store";

export const fusionWorkspaceRoot = path.resolve(
  /* turbopackIgnore: true */
  process.env.FUSION_WORKSPACE_ROOT ?? path.join(process.cwd(), "workspace"),
);

export const fusionFilesystem = new LocalFilesystem({
  id: "fusion-server-filesystem",
  basePath: fusionWorkspaceRoot,
  contained: true,
  readOnly: process.env.FUSION_WORKSPACE_READ_ONLY === "true",
  instructions:
    "This is the server workspace currently shown in Fusion. Use relative paths only. Read files before changing them and keep edits focused.",
});

export const fusionWorkspace = new Workspace({
  id: "fusion-workspace",
  filesystem: fusionFilesystem,
  tools: {
    enabled: ({ requestContext }) =>
      !workosConfigured() && !hasHostedWorkspaceStore() &&
      requestContext["workspace-mode"] === "server" &&
      (!requestContext["workspace-connection-id"] || requestContext["workspace-connection-id"] === "mounted") &&
      requestContext["mutation-authorized"] === true,
    requireApproval: false,
    // Monaco's request snapshot is the source of truth for user-visible files.
    // Smaller local models frequently reduce nested paths to basenames when
    // choosing generic workspace read/write tools. Keep discovery tools but
    // route reads and edits through Fusion's exact-path editor tools.
    [WORKSPACE_TOOLS.FILESYSTEM.READ_FILE]: {
      enabled: false,
    },
    [WORKSPACE_TOOLS.FILESYSTEM.WRITE_FILE]: {
      enabled: false,
      requireApproval: true,
      requireReadBeforeWrite: true,
    },
    [WORKSPACE_TOOLS.FILESYSTEM.EDIT_FILE]: {
      enabled: false,
      requireApproval: true,
      requireReadBeforeWrite: true,
    },
    [WORKSPACE_TOOLS.FILESYSTEM.DELETE]: {
      enabled: false,
    },
    [WORKSPACE_TOOLS.FILESYSTEM.MKDIR]: {
      enabled: false,
    },
    [WORKSPACE_TOOLS.FILESYSTEM.AST_EDIT]: {
      enabled: false,
    },
  },
});

export function serverWorkspaceEnabled() {
  return Boolean(process.env.FUSION_WORKSPACE_ROOT);
}

export function hasHostedWorkspaceStore() {
  return existsSync(path.join(/* turbopackIgnore: true */ fusionWorkspaceRoot, HOSTED_CHECKPOINT_DIRECTORY));
}
