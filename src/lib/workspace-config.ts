import { z } from "zod";
import { workspaceRootSchema } from "@/lib/workspace-root";

export const workspacePreferenceSchema = z.object({
  mode: z.enum(["browser", "server"]),
  label: z.string().trim().min(1).max(80).optional(),
  connectionId: z.string().trim().min(1).max(80).optional(),
  workspaceRoot: workspaceRootSchema.optional(),
});

export type WorkspacePreference = z.infer<typeof workspacePreferenceSchema>;

export const DEFAULT_WORKSPACE_PREFERENCE: WorkspacePreference = { mode: "browser" };
