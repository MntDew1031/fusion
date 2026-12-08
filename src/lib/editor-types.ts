import { z } from "zod";
import type { ProviderConfig } from "@/lib/provider-config";
import type { AgentAccessMode, UserToolPolicy } from "@/lib/agent-access";
import type { RepositoryContext } from "@/lib/repository-context";
import type { ModelCapabilityProfile } from "@/lib/model-capability";
import type { MemoryVaultContext } from "@/lib/memory-vault-types";

export const editorFileSchema = z.object({
  path: z.string().min(1).max(240),
  language: z.string().min(1).max(40),
  content: z.string().max(250_000),
  version: z.number().int().nonnegative(),
});

export const editorSnapshotSchema = z.object({
  // An SSH or mounted workspace can legitimately have no focused file while
  // its directory listing is loading (or after the last file is removed).
  // The empty string is the canonical "no active file" state used by the UI.
  activePath: z.string().max(240),
  selection: z
    .object({
      startLineNumber: z.number().int().positive(),
      startColumn: z.number().int().positive(),
      endLineNumber: z.number().int().positive(),
      endColumn: z.number().int().positive(),
      selectedText: z.string().max(50_000),
    })
    .nullable(),
  files: z.array(editorFileSchema).max(80),
});

export const fileChangeSchema = z.object({
  path: z.string().min(1).max(240),
  language: z.string().min(1).max(40),
  content: z.string().max(250_000),
  mode: z.enum(["create", "overwrite"]),
  explanation: z.string().min(1).max(1_000),
});

export type EditorFile = z.infer<typeof editorFileSchema>;
export type EditorSnapshot = z.infer<typeof editorSnapshotSchema>;
export type FileChange = z.infer<typeof fileChangeSchema>;

export type EditorRequestContext = {
  "editor-state": EditorSnapshot;
  "web-code-workspace-enabled"?: boolean;
  "provider-config"?: ProviderConfig;
  "workspace-mode"?: "browser" | "server";
  "workspace-connection-id"?: string;
  "workspace-root"?: string;
  "interaction-mode"?: "auto" | "plan" | "build" | "review";
  "agent-access-mode"?: AgentAccessMode;
  "user-tool-policy"?: UserToolPolicy;
  "mutation-authorized"?: boolean;
  "workflow-resource-id"?: string;
  "repository-context"?: RepositoryContext;
  "model-capability"?: ModelCapabilityProfile;
  "memory-owner-id"?: string;
  "browser-thread-id"?: string;
  "browser-run-state"?: "ready" | "disabled" | "unavailable";
  "browser-page-context"?: string;
  "direct-response-only"?: boolean;
  "web-input-budget"?: number;
  "web-tools-supported"?: boolean;
  "web-reasoning-supported"?: boolean;
  "memory-vault"?: MemoryVaultContext;
  "citation-owner-id"?: string;
  "citation-evidence-id"?: string;
  "citation-guidance"?: string;
};
