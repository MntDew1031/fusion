import { createTool } from "@mastra/core/tools";
import { z } from "zod";
import { repositoryContextSchema } from "@/lib/repository-context";
import type { EditorRequestContext } from "@/lib/editor-types";

const repositoryContextRequestSchema = z.object({
  "repository-context": repositoryContextSchema,
});

export const getRepositoryContextTool = createTool({
  id: "get-repository-context",
  description: "Read Fusion's deterministic repository context plan: relevant paths, selection reasons, dependencies, exported symbols, languages, workspace size, and applicable scoped repository guidance. Use this before loading file contents for a code task.",
  inputSchema: z.object({}),
  outputSchema: repositoryContextSchema,
  requestContextSchema: repositoryContextRequestSchema,
  mcp: {
    annotations: {
      title: "Inspect repository context and guidance",
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  },
  execute: async (_input, context) => {
    const plan = context?.requestContext?.get("repository-context") as EditorRequestContext["repository-context"] | undefined;
    if (!plan) throw new Error("The repository context plan was not attached to this request.");
    return structuredClone(plan);
  },
});
